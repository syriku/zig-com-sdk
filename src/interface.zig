//! Compile-time COM / VTable interface type constructor (`com.Interface`).

const std = @import("std");
const guid = @import("guid.zig");
const hresult = @import("hresult.zig");
const abi = @import("abi.zig");
const meta = @import("meta.zig");

//----------------------------------------------------------------------------------------------------------------------
/// Alias for `Interface`.
pub const defInterface = Interface;

//======================================================================================================================
// COM interface definitions
//======================================================================================================================
pub const IUnknown = makeInterface(guid.IUNKNOWN_IID, null, .{
    .QueryInterface = fn (?*const guid.GUID, ?*?*anyopaque) hresult.HRESULT,
    .AddRef = fn () u32,
    .Release = fn () u32,
}, true);

//----------------------------------------------------------------------------------------------------------------------
/// Construct a COM / VTable interface handle type at compile time.
///
/// - `iid_str`: Canonical GUID string (with or without `{...}` braces). The IUnknown IID is reserved.
/// - `ParentOpt`: Base interface type (e.g. `com.IUnknown` or a derived interface), or `null` for a root interface.
/// - `methods_spec`: Struct literal mapping method names to signatures without `this`, e.g.:
///   ```zig
///   pub const IValue = com.Interface(
///       "094d70d6-5202-44b8-abb8-43860da5aca2",
///       com.IUnknown,
///       .{
///           .GetValue = fn (*i32) com.HRESULT,
///           .SetValue = fn (i32) com.HRESULT,
///       },
///   );
///   ```
pub fn Interface(
    comptime iid_str: []const u8,
    comptime ParentOpt: ?type,
    comptime methods_spec: anytype,
) type {
    @setEvalBranchQuota(100_000);
    const parsed_iid = guid.GUID.parse(iid_str);
    if (parsed_iid.eql(guid.IUNKNOWN_IID)) {
        @compileError("IUnknown IID is reserved; use com.IUnknown instead");
    }
    return makeInterface(parsed_iid, ParentOpt, methods_spec, false);
}

//======================================================================================================================
// Interface type construction
//======================================================================================================================
fn makeInterface(
    comptime parsed_iid: guid.GUID,
    comptime ParentOpt: ?type,
    comptime methods_spec: anytype,
    comptime is_unknown_root: bool,
) type {
    @setEvalBranchQuota(100_000);
    if (ParentOpt) |P| {
        if (!meta.isInterface(P)) {
            @compileError(
                "Interface parent must be `null` or an interface constructed by `com.Interface`, got " ++
                    @typeName(P),
            );
        }
    }

    const SpecType = @TypeOf(methods_spec);
    const spec_info = switch (@typeInfo(SpecType)) {
        .@"struct" => |s| s,
        else => @compileError(
            "Interface methods specification must be a struct literal, got " ++ @typeName(SpecType),
        ),
    };
    if (spec_info.is_tuple and spec_info.field_names.len > 0) {
        @compileError(
            "Interface methods specification must use named fields " ++
                "(e.g. `.{ .Foo = fn () HRESULT }`), not an unnamed tuple",
        );
    }

    const parent_count: usize = if (ParentOpt) |P| P.methods.len else 0;
    const own_count: usize = spec_info.field_names.len;
    const total_count: usize = parent_count + own_count;

    const computed = comptime blk: {
        var own_list: [own_count]meta.MethodSpec = undefined;
        var all_list: [total_count]meta.MethodSpec = undefined;
        var vtbl_names: [total_count][]const u8 = undefined;
        var vtbl_types: [total_count]type = undefined;

        if (ParentOpt) |P| {
            for (P.methods, 0..) |pm, i| {
                all_list[i] = pm;
                vtbl_names[i] = pm.name;
                vtbl_types[i] = pm.abi_fn_ptr;
            }
        }

        for (spec_info.field_names, 0..) |name, j| {
            const val = @field(methods_spec, name);
            if (@TypeOf(val) != type) {
                @compileError("Interface method '" ++ name ++ "' must map to a function signature type");
            }
            const SigType: type = val;
            const norm_sig = abi.unwrapFnType(SigType);
            const abi_ptr = abi.makeVTableFnPtrType(norm_sig);

            // Prevent shadowing or duplicate VTable field names
            const idx = parent_count + j;
            for (0..idx) |prev_i| {
                if (std.mem.eql(u8, vtbl_names[prev_i], name)) {
                    @compileError(
                        "Duplicate or shadowed method name '" ++ name ++ "' in COM interface definition",
                    );
                }
            }

            const spec = meta.MethodSpec{
                .name = name,
                .signature = norm_sig,
                .abi_fn_ptr = abi_ptr,
                .origin_iid = parsed_iid,
            };
            own_list[j] = spec;
            all_list[idx] = spec;
            vtbl_names[idx] = name;
            vtbl_types[idx] = abi_ptr;
        }

        const vtbl_attrs: [total_count]std.lang.Type.Struct.FieldAttributes = @splat(.{});
        const GeneratedVTable = @Struct(
            .@"extern",
            null,
            &vtbl_names,
            &vtbl_types,
            &vtbl_attrs,
        );

        const GeneratedMethodEnum = if (total_count == 0)
            enum {}
        else enum_blk: {
            const TagInt = std.math.IntFittingRange(0, total_count - 1);
            var enum_values: [total_count]TagInt = undefined;
            for (0..total_count) |i| {
                enum_values[i] = @intCast(i);
            }
            break :enum_blk @Enum(TagInt, .exhaustive, &vtbl_names, &enum_values);
        };

        break :blk .{
            .own = own_list,
            .all = all_list,
            .VTableType = GeneratedVTable,
            .MethodEnumType = GeneratedMethodEnum,
        };
    };

    const has_unknown = is_unknown_root or (if (ParentOpt) |P| P.is_iunknown_derived else false);

    const RawObject = extern struct {
        lpVtbl: *const computed.VTableType,
    };

    return extern struct {
        const Self = @This();

        /// Non-null pointer to the raw COM interface slot (`*extern struct { lpVtbl: *const VTable }`).
        raw: *RawObject,

        pub const is_com_interface = true;

        pub const is_iunknown_derived = has_unknown;

        pub const IID: guid.GUID = parsed_iid;

        pub const Parent: ?type = ParentOpt;

        pub const VTable = computed.VTableType;

        pub const Raw = RawObject;

        pub const MethodEnum = computed.MethodEnumType;

        pub const own_methods: [own_count]meta.MethodSpec = computed.own;

        pub const methods: [total_count]meta.MethodSpec = computed.all;

        /// Wrap a non-null raw C/COM interface pointer (`*anyopaque`).
        pub inline fn fromRaw(ptr: *anyopaque) Self {
            return .{ .raw = @ptrCast(@alignCast(ptr)) };
        }

        /// Wrap a typed `*Raw` interface slot pointer.
        pub inline fn fromRawTyped(ptr: *RawObject) Self {
            return .{ .raw = ptr };
        }

        /// Wrap an optional raw C/COM interface pointer (`?*anyopaque`).
        pub inline fn fromRawOptional(ptr: ?*anyopaque) ?Self {
            return if (ptr) |p| fromRaw(p) else null;
        }

        /// Return the underlying raw COM interface pointer (`*anyopaque`) for C/C++ FFI calls.
        pub inline fn asRaw(self: Self) *anyopaque {
            return @ptrCast(self.raw);
        }

        /// Access the underlying static VTable pointer.
        pub inline fn vtable(self: Self) *const VTable {
            return self.raw.lpVtbl;
        }

        /// Zero-cost compile-time checked upcast to `Ancestor` (does NOT increment reference count).
        pub inline fn as(self: Self, comptime Ancestor: type) Ancestor {
            comptime {
                if (!meta.isInterface(Ancestor)) {
                    @compileError(
                        "Target of `.as(...)` must be a COM interface type, got " ++ @typeName(Ancestor),
                    );
                }
                if (!meta.inheritsFrom(Self, Ancestor)) {
                    @compileError(
                        @typeName(Self) ++ " does not inherit from " ++ @typeName(Ancestor) ++
                            "; use `queryInterface` instead",
                    );
                }
            }
            return Ancestor.fromRaw(self.asRaw());
        }

        fn findMethodSpec(comptime method: anytype) meta.MethodSpec {
            @setEvalBranchQuota(100_000);
            const M = @TypeOf(method);
            if (M == MethodEnum) {
                if (total_count == 0)
                    @compileError("Interface " ++ @typeName(Self) ++ " declares no methods");
                return methods[@backingInt(method)];
            }
            const name: []const u8 = switch (@typeInfo(M)) {
                .enum_literal => @tagName(method),
                .pointer => method,
                else => @compileError(
                    "Method selector in `iface.call(...)` must be a string literal (\"Method\") " ++
                        "or enum literal (.Method), got " ++ @typeName(M),
                ),
            };
            if (total_count == 0 or !@hasField(VTable, name)) {
                @compileError("Interface " ++ @typeName(Self) ++ " has no method '" ++ name ++ "'");
            }
            const idx: usize = @backingInt(@field(MethodEnum, name));
            return methods[idx];
        }

        fn MethodReturnType(comptime method: anytype) type {
            const spec = findMethodSpec(method);
            const Fn = @typeInfo(spec.abi_fn_ptr).pointer.child;
            return @typeInfo(Fn).@"fn".return_type.?;
        }

        /// Invoke any inherited or own VTable method by string name (`"GetValue"`) or enum tag (`.GetValue`).
        pub inline fn call(
            self: Self,
            comptime method: anytype,
            args: anytype,
        ) MethodReturnType(method) {
            const spec = comptime findMethodSpec(method);
            const Fn = @typeInfo(spec.abi_fn_ptr).pointer.child;
            const fn_info = @typeInfo(Fn).@"fn";
            const expected_arity = fn_info.param_types.len - 1;

            const ArgsType = @TypeOf(args);
            const args_info = switch (@typeInfo(ArgsType)) {
                .@"struct" => |s| s,
                else => @compileError(
                    "`iface.call` expects an argument tuple (e.g. `.{&value}` or `.{}`), got " ++
                        @typeName(ArgsType),
                ),
            };
            if (!args_info.is_tuple) {
                @compileError(
                    "`iface.call` expects an unnamed argument tuple (e.g. `.{arg1, arg2}`), got struct " ++
                        @typeName(ArgsType),
                );
            }
            if (args_info.field_names.len != expected_arity) {
                @compileError(std.fmt.comptimePrint(
                    "Method '{s}' expects {d} argument(s), got {d}",
                    .{ spec.name, expected_arity, args_info.field_names.len },
                ));
            }

            var call_args: std.meta.ArgsTuple(Fn) = undefined;
            call_args[0] = self.asRaw();
            inline for (0..expected_arity) |i| {
                call_args[i + 1] = args[i];
            }
            return @call(.auto, @field(self.raw.lpVtbl, spec.name), call_args);
        }

        inline fn ensureUnknownDerived() void {
            comptime {
                if (!has_unknown) {
                    @compileError(@typeName(Self) ++ " does not inherit from com.IUnknown");
                }
            }
        }

        /// Increment the COM object's reference count via `IUnknown::AddRef` and return the new count.
        pub inline fn addRefCount(self: Self) u32 {
            ensureUnknownDerived();
            return self.raw.lpVtbl.AddRef(self.asRaw());
        }

        /// Increment the COM object's reference count via `IUnknown::AddRef`.
        pub inline fn addRef(self: Self) void {
            _ = self.addRefCount();
        }

        /// Decrement the COM object's reference count via `IUnknown::Release` and return the remaining count.
        pub inline fn releaseCount(self: Self) u32 {
            ensureUnknownDerived();
            return self.raw.lpVtbl.Release(self.asRaw());
        }

        /// Decrement the COM object's reference count via `IUnknown::Release`.
        ///
        /// Returns `void` so `defer iface.release();` compiles cleanly in Zig.
        /// Use `releaseCount()` when the remaining `u32` count is needed.
        pub inline fn release(self: Self) void {
            _ = self.releaseCount();
        }

        /// Raw `IUnknown::QueryInterface` invocation accepting nullable pointers.
        pub inline fn queryInterfaceRaw(
            self: Self,
            riid: ?*const guid.GUID,
            ppv: ?*?*anyopaque,
        ) hresult.HRESULT {
            ensureUnknownDerived();
            return self.raw.lpVtbl.QueryInterface(self.asRaw(), riid, ppv);
        }

        /// Type-safe `IUnknown::QueryInterface` returning a new counted reference to `Target` or a `ComError`.
        pub inline fn queryInterface(self: Self, comptime Target: type) hresult.ComError!Target {
            ensureUnknownDerived();
            comptime {
                if (!meta.isInterface(Target)) {
                    @compileError(
                        "queryInterface target must be a COM interface type, got " ++ @typeName(Target),
                    );
                }
            }
            var out_ptr: ?*anyopaque = null;
            const hr = self.queryInterfaceRaw(&Target.IID, &out_ptr);
            try hresult.check(hr);
            const non_null = out_ptr orelse return error.NullPointer;
            return Target.fromRaw(non_null);
        }
    };
}

//======================================================================================================================
// Tests
//======================================================================================================================
test "custom root Interface without IUnknown works as a standalone VTable handle" {
    const ICalc = Interface(
        "11111111-2222-3333-4444-555555555555",
        null,
        .{
            .Add = fn (i32, i32) i32,
            .Mul = fn (i32, i32) i32,
        },
    );

    try std.testing.expectEqual(@sizeOf(*anyopaque), @sizeOf(ICalc));
    try std.testing.expect(!ICalc.is_iunknown_derived);
    try std.testing.expectEqual(@as(usize, 2), ICalc.methods.len);

    const Impl = struct {
        factor: i32,

        raw: ICalc.Raw,

        fn add(this: *anyopaque, a: i32, b: i32) callconv(abi.calling_convention) i32 {
            _ = this;
            return a + b;
        }

        fn mul(this: *anyopaque, a: i32, b: i32) callconv(abi.calling_convention) i32 {
            const raw_ptr: *ICalc.Raw = @ptrCast(@alignCast(this));
            const self: *@This() = @fieldParentPtr("raw", raw_ptr);
            return (a * b) * self.factor;
        }
    };

    const static_vtbl = ICalc.VTable{
        .Add = &Impl.add,
        .Mul = &Impl.mul,
    };

    var inst = Impl{
        .factor = 2,
        .raw = .{ .lpVtbl = &static_vtbl },
    };

    const calc = ICalc.fromRawTyped(&inst.raw);
    try std.testing.expectEqual(@as(i32, 12), calc.call("Add", .{ 5, 7 }));
    try std.testing.expectEqual(@as(i32, 30), calc.call(.Mul, .{ 3, 5 }));
}
