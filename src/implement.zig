//! Compile-time COM object wrapper (`com.Implement`) synthesizing multi-interface VTable slots,
//! atomic reference counting, strict COM identity, `QueryInterface` hierarchy dispatch,
//! and heap/stack lifecycle management.

const std = @import("std");
const guid = @import("guid.zig");
const hresult = @import("hresult.zig");
const abi = @import("abi.zig");
const meta = @import("meta.zig");
const thunk = @import("thunk.zig");
const parentFromSlot = @import("slot.zig").parentFromSlot;
const IUnknown = @import("unknown.zig").IUnknown;

//======================================================================================================================
// COM object construction
//======================================================================================================================
/// Wrap a plain Zig struct `Impl` into a full COM object implementing `interfaces_input`.
/// On final release, both stack and heap objects call the optional `pub fn deinit(self: *@This()) void`.
/// `Impl` must retain any allocator it needs for cleanup. The wrapper allocator only manages the wrapper itself.
///
/// `interfaces_input` may be:
/// - A tuple of COM interface types: `.{IValue}`, `.{ IValue, IPersist }`
/// - An empty tuple `.{}` (defaults to `.{com.IUnknown}`)
/// - A single COM interface type directly: `IValue`
///
/// For an ABI method `fn (args..., *T) HRESULT`, the implementation may omit the final `*T`
/// and return `ErrorSet!T`. For example, `.GetWidth = fn (*u32) com.HRESULT` accepts
/// `pub fn GetWidth(self: *const Device) com.ComError!u32`. On success the thunk writes the
/// value and returns `S_OK`. On error it returns `com.fromError(err)` and leaves the output untouched.
/// Keep the explicit output parameter to return a custom success code such as `S_FALSE`.
///
/// Example:
/// ```zig
/// const ValueObject = com.Implement(Value, .{IValue});
/// const object = try ValueObject.create(allocator, .{ .value = 123 });
/// const iface = object.asInterface(IValue);
/// defer iface.release();
/// ```
pub fn Implement(comptime Impl: type, comptime interfaces_input: anytype) type {
    @setEvalBranchQuota(100_000);
    if (@typeInfo(Impl) != .@"struct") {
        @compileError("com.Implement requires a Zig struct type as `Impl`, got " ++ @typeName(Impl));
    }

    const has_deinit = @hasDecl(Impl, "deinit");
    if (has_deinit and @TypeOf(Impl.deinit) != fn (*Impl) void) {
        @compileError(@typeName(Impl) ++ ".deinit must be `fn (*@This()) void`; store any allocator in Impl");
    }

    const raw_interfaces = comptime extractRawInterfaces(interfaces_input);
    const slot_interfaces = comptime pruneRedundantAncestors(&raw_interfaces);
    const slot_count = slot_interfaces.len;

    comptime {
        for (slot_interfaces) |LeafIface| {
            meta.validateImplementation(Impl, LeafIface);
        }
    }

    const slots_meta = comptime blk: {
        var names: [slot_count][]const u8 = undefined;
        var types: [slot_count]type = undefined;
        const attrs: [slot_count]std.lang.Type.Struct.FieldAttributes = @splat(.{});

        for (0..slot_count) |s| {
            names[s] = std.fmt.comptimePrint("slot_{d}", .{s});
            types[s] = slot_interfaces[s].Raw;
        }

        const SlotsStruct = @Struct(
            .@"extern",
            null,
            &names,
            &types,
            &attrs,
        );

        break :blk .{
            .names = names,
            .Slots = SlotsStruct,
        };
    };

    const Slots = slots_meta.Slots;
    const slot_names = slots_meta.names;

    return struct {
        const Self = @This();

        /// Embedded COM VTable pointer slots (`slot_0` is canonical `IUnknown` identity).
        slots: Slots,

        /// Intrusive thread-safe COM reference count (starts at `1` on creation).
        ref_count: std.atomic.Value(u32),

        /// Optional allocator used to heap-allocate this object (`null` for stack/static instances).
        allocator: ?std.mem.Allocator,

        /// User business payload and method implementations.
        impl: Impl,

        pub const ImplType = Impl;

        pub const implemented_interfaces = slot_interfaces;

        inline fn fromSlotPtr(comptime s: usize, this: *anyopaque) *Self {
            return parentFromSlot(
                Self,
                Slots,
                slot_names[s],
                slot_interfaces[s].Raw,
                this,
            );
        }

        fn SlotBridge(comptime s: usize) type {
            const SlotIface = slot_interfaces[s];
            const SlotVTable = SlotIface.VTable;

            return struct {
                fn abiQueryInterface(
                    this: *anyopaque,
                    riid: ?*const guid.GUID,
                    ppvObject: ?*?*anyopaque,
                ) callconv(abi.calling_convention) hresult.HRESULT {
                    const ppv = ppvObject orelse return hresult.E_POINTER;
                    const target_iid_ptr = riid orelse {
                        ppv.* = null;
                        return hresult.E_POINTER;
                    };
                    const target_iid = target_iid_ptr.*;
                    const self = fromSlotPtr(s, this);

                    // Strict COM Identity Rule: `IUnknown` queries from ANY interface slot
                    // MUST always return the canonical slot 0 pointer.
                    if (target_iid.eql(IUnknown.IID)) {
                        _ = self.addRefCount();
                        ppv.* = @ptrCast(&@field(self.slots, slot_names[0]));
                        return hresult.S_OK;
                    }

                    // Search every slot and its entire COM single-inheritance chain.
                    inline for (0..slot_count) |k| {
                        comptime var cur: ?type = slot_interfaces[k];
                        inline while (cur) |Anc| : (cur = Anc.Parent) {
                            if (comptime !Anc.IID.eql(IUnknown.IID)) {
                                if (target_iid.eql(Anc.IID)) {
                                    _ = self.addRefCount();
                                    ppv.* = @ptrCast(&@field(self.slots, slot_names[k]));
                                    return hresult.S_OK;
                                }
                            }
                        }
                    }

                    ppv.* = null;
                    return hresult.E_NOINTERFACE;
                }

                fn abiAddRef(this: *anyopaque) callconv(abi.calling_convention) u32 {
                    const self = fromSlotPtr(s, this);
                    return self.addRefCount();
                }

                fn abiRelease(this: *anyopaque) callconv(abi.calling_convention) u32 {
                    const self = fromSlotPtr(s, this);
                    return self.releaseCount();
                }

                const vtable: SlotVTable = blk: {
                    var vt: SlotVTable = undefined;
                    for (SlotIface.methods) |m| {
                        if (m.origin_iid.eql(IUnknown.IID)) {
                            if (std.mem.eql(u8, m.name, "QueryInterface")) {
                                vt.QueryInterface = &abiQueryInterface;
                            } else if (std.mem.eql(u8, m.name, "AddRef")) {
                                vt.AddRef = &abiAddRef;
                            } else if (std.mem.eql(u8, m.name, "Release")) {
                                vt.Release = &abiRelease;
                            } else {
                                @compileError("Unexpected method on IUnknown: " ++ m.name);
                            }
                        } else {
                            const AbiFn = @typeInfo(m.abi_fn_ptr).pointer.child;
                            @field(vt, m.name) = thunk.makeComSlotThunk(
                                Self,
                                Slots,
                                slot_names[s],
                                SlotIface.Raw,
                                Impl,
                                m.name,
                                AbiFn,
                            );
                        }
                    }
                    break :blk vt;
                };
            };
        }

        fn makeDefaultSlots() Slots {
            var s: Slots = undefined;
            inline for (0..slot_count) |k| {
                @field(s, slot_names[k]) = .{ .lpVtbl = &SlotBridge(k).vtable };
            }
            return s;
        }

        /// Initialize a stack- or static-allocated COM object (`allocator = null`, `ref_count = 1`).
        ///
        /// Contains no self-referential pointers; safe to move by value prior to taking interface pointers.
        pub fn init(impl_value: Impl) Self {
            return .{
                .slots = makeDefaultSlots(),
                .ref_count = std.atomic.Value(u32).init(1),
                .allocator = null,
                .impl = impl_value,
            };
        }

        /// Heap-allocate a COM object with `ref_count = 1`.
        ///
        /// Automatically runs optional `Impl.deinit` and frees itself via `allocator.destroy`
        /// when the reference count drops to `0`.
        pub fn create(allocator: std.mem.Allocator, impl_value: Impl) std.mem.Allocator.Error!*Self {
            const obj = try allocator.create(Self);
            obj.* = .{
                .slots = makeDefaultSlots(),
                .ref_count = std.atomic.Value(u32).init(1),
                .allocator = allocator,
                .impl = impl_value,
            };
            return obj;
        }

        /// Convenience constructor that heap-allocates the COM object (`ref_count = 1`) and
        /// immediately returns the projected `Target` interface handle without an extra `AddRef`.
        pub fn createInterface(
            allocator: std.mem.Allocator,
            comptime Target: type,
            impl_value: Impl,
        ) std.mem.Allocator.Error!Target {
            const obj = try create(allocator, impl_value);
            return obj.asInterface(Target);
        }

        fn resolveSlotIndex(comptime Target: type) usize {
            if (!meta.isInterface(Target)) {
                @compileError(
                    "Target of `asInterface` must be a COM interface type, got " ++ @typeName(Target),
                );
            }
            if (Target == IUnknown) {
                return 0;
            }
            for (slot_interfaces, 0..) |SlotIface, k| {
                if (meta.inheritsFrom(SlotIface, Target)) {
                    return k;
                }
            }
            @compileError(@typeName(Self) ++ " does not implement interface " ++ @typeName(Target));
        }

        /// Borrow/project a typed `Target` interface view from this COM object at compile time
        /// **without** incrementing `ref_count`.
        ///
        /// Ideal right after `create(...)` (`ref_count == 1`) so a single `defer iface.release();`
        /// releases the initial ownership reference cleanly.
        pub inline fn asInterface(self: *Self, comptime Target: type) Target {
            const k = comptime resolveSlotIndex(Target);
            return Target.fromRaw(@ptrCast(&@field(self.slots, slot_names[k])));
        }

        /// Perform a dynamic COM `QueryInterface` for `Target`, incrementing `ref_count` on success.
        pub fn queryInterface(self: *Self, comptime Target: type) hresult.ComError!Target {
            return self.asInterface(IUnknown).queryInterface(Target);
        }

        /// Borrow the outer object when the caller knows that `iface` belongs to `Self`.
        pub fn fromInterface(comptime Target: type, iface: Target) *Self {
            return tryFromInterface(Target, iface) orelse unreachable;
        }

        /// Borrow the outer object from a live interface without changing its reference count.
        /// Returns null if the VTable does not match any compatible slot of this implementation.
        pub fn tryFromInterface(comptime Target: type, iface: Target) ?*Self {
            comptime {
                _ = resolveSlotIndex(Target);
            }
            const actual_vtbl_addr = @intFromPtr(iface.raw.lpVtbl);
            inline for (0..slot_count) |k| {
                if (comptime meta.inheritsFrom(slot_interfaces[k], Target)) {
                    if (actual_vtbl_addr == @intFromPtr(&SlotBridge(k).vtable)) {
                        return fromSlotPtr(k, iface.asRaw());
                    }
                }
            }
            return null;
        }

        /// Atomically increment reference count and return the new count.
        pub fn addRefCount(self: *Self) u32 {
            return self.ref_count.fetchAdd(1, .monotonic) + 1;
        }

        /// Atomically increment reference count.
        pub inline fn addRef(self: *Self) void {
            _ = self.addRefCount();
        }

        /// Atomically decrement reference count, destroying the object if it reaches `0`,
        /// and return the remaining reference count.
        pub fn releaseCount(self: *Self) u32 {
            const prev = self.ref_count.fetchSub(1, .acq_rel);
            std.debug.assert(prev > 0);
            const remaining = prev - 1;
            if (remaining == 0) {
                self.destroySelf();
            }
            return remaining;
        }

        /// Atomically decrement reference count, destroying the object if it reaches `0`.
        pub inline fn release(self: *Self) void {
            _ = self.releaseCount();
        }

        /// Read the current reference count (primarily for diagnostics and testing).
        pub fn getRefCount(self: *const Self) u32 {
            return self.ref_count.load(.monotonic);
        }

        fn destroySelf(self: *Self) void {
            const maybe_alloc = self.allocator;
            if (has_deinit) {
                self.impl.deinit();
            }
            if (maybe_alloc) |alloc| {
                alloc.destroy(self);
            }
        }
    };
}

//======================================================================================================================
// Interface list normalization and validation
//======================================================================================================================
fn countRawInterfaces(comptime interfaces_input: anytype) usize {
    if (@TypeOf(interfaces_input) == type) {
        return 1;
    }
    const T = @TypeOf(interfaces_input);
    const info = switch (@typeInfo(T)) {
        .@"struct" => |s| s,
        else => @compileError(
            "com.Implement `interfaces` must be a tuple of COM interface types " ++
                "(e.g. `.{IValue}`) or a single interface type",
        ),
    };
    if (!info.is_tuple) {
        @compileError(
            "com.Implement `interfaces` must be an unnamed tuple of COM interface types " ++
                "(e.g. `.{ IValue, IPersist }`)",
        );
    }
    return if (info.field_names.len == 0) 1 else info.field_names.len;
}

//----------------------------------------------------------------------------------------------------------------------
fn extractRawInterfaces(
    comptime interfaces_input: anytype,
) [countRawInterfaces(interfaces_input)]type {
    const n = countRawInterfaces(interfaces_input);
    var out: [n]type = undefined;

    if (@TypeOf(interfaces_input) == type) {
        const Single: type = interfaces_input;
        validateComInterface(Single);
        out[0] = Single;
        return out;
    }

    const info = @typeInfo(@TypeOf(interfaces_input)).@"struct";
    if (info.field_names.len == 0) {
        out[0] = IUnknown;
        return out;
    }

    for (0..info.field_names.len) |i| {
        const elem = interfaces_input[i];
        if (@TypeOf(elem) != type) {
            @compileError("Each element in com.Implement `interfaces` tuple must be a COM interface type");
        }
        const Iface: type = elem;
        validateComInterface(Iface);
        for (0..i) |prev| {
            if (out[prev] == Iface or out[prev].IID.eql(Iface.IID)) {
                @compileError(
                    "Duplicate COM interface " ++ @typeName(Iface) ++ " in com.Implement interface list",
                );
            }
        }
        out[i] = Iface;
    }
    return out;
}

//----------------------------------------------------------------------------------------------------------------------
fn validateComInterface(comptime Iface: type) void {
    if (!meta.isInterface(Iface)) {
        @compileError("Expected a COM interface constructed by `com.Interface`, got " ++ @typeName(Iface));
    }
    if (!Iface.is_iunknown_derived or !meta.inheritsFrom(Iface, IUnknown)) {
        @compileError(
            "COM objects in `com.Implement` require interfaces derived from `com.IUnknown`, " ++
                "got standalone interface " ++ @typeName(Iface),
        );
    }
}

//======================================================================================================================
// VTable slot selection
//======================================================================================================================
fn countPrunedInterfaces(comptime raw_list: []const type) usize {
    var keep_count: usize = 0;
    for (raw_list, 0..) |Candidate, i| {
        var covered_by_descendant = false;
        for (raw_list, 0..) |Other, j| {
            if (i != j and meta.inheritsFrom(Other, Candidate)) {
                covered_by_descendant = true;
                break;
            }
        }
        if (!covered_by_descendant) {
            keep_count += 1;
        }
    }
    return keep_count;
}

//----------------------------------------------------------------------------------------------------------------------
fn pruneRedundantAncestors(comptime raw_list: []const type) [countPrunedInterfaces(raw_list)]type {
    const keep_count = countPrunedInterfaces(raw_list);
    var out: [keep_count]type = undefined;
    var write_idx: usize = 0;

    for (raw_list, 0..) |Candidate, i| {
        var covered_by_descendant = false;
        for (raw_list, 0..) |Other, j| {
            if (i != j and meta.inheritsFrom(Other, Candidate)) {
                covered_by_descendant = true;
                break;
            }
        }
        if (!covered_by_descendant) {
            out[write_idx] = Candidate;
            write_idx += 1;
        }
    }
    return out;
}
