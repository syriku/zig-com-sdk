//! Compile-time reflection, VTable construction, and COM interface conformance checking.

const std = @import("std");
const guid = @import("guid.zig");
const hresult = @import("hresult.zig");
const abi = @import("abi.zig");

//----------------------------------------------------------------------------------------------------------------------
/// Alias for `validateImplementation` matching `com.assertImplements(Value, IValue)`.
pub const assertImplements = validateImplementation;

//======================================================================================================================
// Method metadata and VTable construction
//======================================================================================================================
/// Metadata describing a single COM / ABI interface method entry.
pub const MethodSpec = struct {
    /// Method identifier in the VTable and on implementing Zig structs.
    name: []const u8,

    /// User-facing function signature WITHOUT `this` (e.g. `fn (*i32) HRESULT`).
    signature: type,

    /// Raw ABI function pointer type WITH `this: *anyopaque` and COM calling convention.
    abi_fn_ptr: type,

    /// IID of the interface that originally declared this method.
    origin_iid: guid.GUID,
};

//----------------------------------------------------------------------------------------------------------------------
/// Dynamically construct a C/COM-compatible `extern struct` VTable type from a struct literal
/// mapping method names to function pointer types (or bare ABI function types).
///
/// Example:
/// ```zig
/// const IValueVTable = com.VTable(.{
///     .GetValue = *const fn (*anyopaque, *i32) callconv(.c) i32,
///     .SetValue = *const fn (*anyopaque, i32) callconv(.c) i32,
/// });
/// ```
pub fn VTable(comptime methods: anytype) type {
    const MethodsType = @TypeOf(methods);
    const info = switch (@typeInfo(MethodsType)) {
        .@"struct" => |s| s,
        else => @compileError(
            "com.VTable expects a struct literal of method types, got " ++ @typeName(MethodsType),
        ),
    };
    if (info.is_tuple and info.field_names.len > 0) {
        @compileError("com.VTable expects named method fields (e.g. `.{ .Get = ... }`), not an unnamed tuple");
    }

    const count = info.field_names.len;
    var names: [count][]const u8 = undefined;
    var types: [count]type = undefined;
    const attrs: [count]std.lang.Type.Struct.FieldAttributes = @splat(.{});

    for (info.field_names, 0..) |name, i| {
        const val = @field(methods, name);
        if (@TypeOf(val) != type) {
            @compileError("com.VTable field '" ++ name ++ "' must be a function or function-pointer type");
        }
        const FieldType: type = val;
        names[i] = name;
        types[i] = switch (@typeInfo(FieldType)) {
            .pointer => |ptr| blk: {
                if (ptr.size != .one or @typeInfo(ptr.child) != .@"fn") {
                    @compileError(
                        "com.VTable field '" ++ name ++ "' pointer must point to a function type, got " ++
                            @typeName(FieldType),
                    );
                }
                break :blk FieldType;
            },
            .@"fn" => *const FieldType,
            else => @compileError(
                "com.VTable field '" ++ name ++ "' must be a function or function-pointer type, got " ++
                    @typeName(FieldType),
            ),
        };
    }

    return @Struct(
        .@"extern",
        null,
        &names,
        &types,
        &attrs,
    );
}

//======================================================================================================================
// Interface identity and inheritance
//======================================================================================================================
/// Return true if `T` is a COM/ABI interface type constructed by `com.Interface`.
pub fn isInterface(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => @hasDecl(T, "is_com_interface") and
            @TypeOf(T.is_com_interface) == bool and
            T.is_com_interface and
            @hasDecl(T, "is_iunknown_derived") and
            @hasDecl(T, "IID") and
            @hasDecl(T, "Parent") and
            @hasDecl(T, "VTable") and
            @hasDecl(T, "Raw") and
            @hasDecl(T, "methods"),
        else => false,
    };
}

//----------------------------------------------------------------------------------------------------------------------
/// Return true if `Child` is `Ancestor` or derives from `Ancestor` anywhere in its single-inheritance chain.
pub fn inheritsFrom(comptime Child: type, comptime Ancestor: type) bool {
    if (!isInterface(Child) or !isInterface(Ancestor)) return false;
    var cur: ?type = Child;
    while (cur) |Iface| {
        if (Iface == Ancestor) return true;
        if (Iface.IID.eql(Ancestor.IID) and !Ancestor.IID.eql(guid.IUNKNOWN_IID) and
            Iface.VTable == Ancestor.VTable) return true;
        cur = Iface.Parent;
    }
    return false;
}

//======================================================================================================================
// Method signature compatibility
//======================================================================================================================
/// Return true if `Param` is a valid receiver pointer (`*Impl` or `*const Impl`) for `Impl`.
pub fn isReceiverPtr(comptime Impl: type, comptime Param: type) bool {
    return Param == *Impl or Param == *const Impl;
}

//----------------------------------------------------------------------------------------------------------------------
/// Check return types when the implementation accepts every ABI argument.
///
/// Besides exact type equality, methods whose ABI return type is `HRESULT` may idiomatically
/// return `ErrorSet!void` (`void` -> `S_OK`, `err` -> `hresult.fromError(err)`) or `ErrorSet!HRESULT`.
pub fn isCompatibleReturnType(comptime ExpectedRet: type, comptime ActualRet: type) bool {
    if (ActualRet == ExpectedRet) return true;
    if (ExpectedRet == hresult.HRESULT) {
        switch (@typeInfo(ActualRet)) {
            .error_union => |eu| {
                if (eu.payload == void or eu.payload == hresult.HRESULT) return true;
            },
            else => {},
        }
    }
    return false;
}

//----------------------------------------------------------------------------------------------------------------------
/// A bound method may omit the final writable `*T` of an HRESULT signature by returning `ErrorSet!T`.
/// `AbiArgs` excludes the receiver, while `ImplFn` includes it. The arity distinguishes `!i32` data from `!HRESULT`.
pub fn returnsViaOutParam(comptime AbiRet: type, comptime AbiArgs: type, comptime ImplFn: type) bool {
    const args = @typeInfo(AbiArgs).@"struct".field_types;
    const impl_fn = @typeInfo(ImplFn).@"fn";
    if (AbiRet != hresult.HRESULT or args.len == 0 or impl_fn.param_types.len != args.len) return false;

    const Ret = impl_fn.return_type orelse return false;
    if (@typeInfo(Ret) != .error_union) return false;
    const Payload = @typeInfo(Ret).error_union.payload;
    return Payload != void and args[args.len - 1] == *Payload;
}

//======================================================================================================================
// Implementation checks
//======================================================================================================================
/// Check whether `Impl` implements every required method of `Iface`.
///
/// Returns `null` if valid, or a descriptive compile-time diagnostic message explaining the first mismatch.
pub fn checkImplementation(comptime Impl: type, comptime Iface: type) ?[]const u8 {
    @setEvalBranchQuota(100_000);
    if (!isInterface(Iface)) {
        @compileError("Expected a COM interface type created by com.Interface, got " ++ @typeName(Iface));
    }

    if (@typeInfo(Impl) != .@"struct") {
        return @typeName(Impl) ++ " must be a struct type to implement " ++ @typeName(Iface);
    }

    for (Iface.methods) |method| {
        // `IUnknown` lifecycle methods (`QueryInterface`, `AddRef`, `Release`) are synthesized automatically
        // by `com.Implement` for all `IUnknown`-derived COM interfaces.
        if (Iface.is_iunknown_derived and method.origin_iid.eql(guid.IUNKNOWN_IID)) {
            continue;
        }

        if (!@hasDecl(Impl, method.name)) {
            return @typeName(Impl) ++ " does not implement method '" ++ method.name ++
                "' required by " ++ @typeName(Iface);
        }

        const impl_decl = @field(Impl, method.name);
        const ImplDeclType = @TypeOf(impl_decl);
        const impl_fn = switch (@typeInfo(ImplDeclType)) {
            .@"fn" => |f| f,
            else => return @typeName(Impl) ++ "." ++ method.name ++
                " must be a function, got " ++ @typeName(ImplDeclType),
        };

        if (impl_fn.is_generic) {
            return @typeName(Impl) ++ "." ++ method.name ++ " cannot be a generic (`anytype`) function";
        }
        if (impl_fn.attrs.varargs) {
            return @typeName(Impl) ++ "." ++ method.name ++ " cannot be a variadic function";
        }

        const Sig = abi.unwrapFnType(method.signature);
        const sig_fn = @typeInfo(Sig).@"fn";
        const expected_ret = sig_fn.return_type.?;
        const actual_ret = impl_fn.return_type orelse
            return @typeName(Impl) ++ "." ++ method.name ++ " must have a concrete return type";
        const expected_total_params = sig_fn.param_types.len + 1;
        const full_arity = impl_fn.param_types.len == expected_total_params;
        if (!full_arity and !returnsViaOutParam(expected_ret, std.meta.ArgsTuple(Sig), ImplDeclType)) {
            if (expected_ret == hresult.HRESULT and sig_fn.param_types.len > 0 and
                impl_fn.param_types.len == sig_fn.param_types.len)
            {
                const Last = sig_fn.param_types[sig_fn.param_types.len - 1].?;
                return @typeName(Impl) ++ "." ++ method.name ++ " can omit a final *T only by returning ErrorSet!T" ++
                    ", got final parameter " ++ @typeName(Last) ++ " and return type " ++ @typeName(actual_ret);
            }
            return std.fmt.comptimePrint(
                "{s}.{s} has wrong parameter count: expected {d} (self + {d} arg(s)), got {d}",
                .{
                    @typeName(Impl),
                    method.name,
                    expected_total_params,
                    sig_fn.param_types.len,
                    impl_fn.param_types.len,
                },
            );
        }

        const recv_type = impl_fn.param_types[0] orelse
            return @typeName(Impl) ++ "." ++ method.name ++ " receiver parameter cannot be generic";
        if (!isReceiverPtr(Impl, recv_type)) {
            return std.fmt.comptimePrint(
                "{s}.{s} first parameter must be *{s} or *const {s}, got {s}",
                .{
                    @typeName(Impl),
                    method.name,
                    @typeName(Impl),
                    @typeName(Impl),
                    @typeName(recv_type),
                },
            );
        }

        for (0..impl_fn.param_types.len - 1) |i| {
            const expected_param = sig_fn.param_types[i].?;
            const actual_param = impl_fn.param_types[i + 1] orelse
                return @typeName(Impl) ++ "." ++ method.name ++ " parameter cannot be generic";
            if (actual_param != expected_param) {
                return std.fmt.comptimePrint(
                    "{s}.{s} parameter {d} mismatch: expected {s}, got {s}",
                    .{
                        @typeName(Impl),
                        method.name,
                        i + 1,
                        @typeName(expected_param),
                        @typeName(actual_param),
                    },
                );
            }
        }

        if (full_arity and !isCompatibleReturnType(expected_ret, actual_ret)) {
            return std.fmt.comptimePrint(
                "{s}.{s} return type mismatch: interface expects {s}, implementation returns {s}",
                .{
                    @typeName(Impl),
                    method.name,
                    @typeName(expected_ret),
                    @typeName(actual_ret),
                },
            );
        }
    }

    return null;
}

//----------------------------------------------------------------------------------------------------------------------
/// Compile-time predicate returning `true` if `Impl` satisfies all method constraints of `Iface`.
pub fn implements(comptime Impl: type, comptime Iface: type) bool {
    return comptime (checkImplementation(Impl, Iface) == null);
}

//----------------------------------------------------------------------------------------------------------------------
/// Compile-time assertion emitting `@compileError` if `Impl` does not satisfy `Iface`.
pub fn validateImplementation(comptime Impl: type, comptime Iface: type) void {
    if (comptime checkImplementation(Impl, Iface)) |err_msg| {
        @compileError(err_msg);
    }
}

//======================================================================================================================
// Tests
//======================================================================================================================
test "standalone VTable constructs extern struct with exact function pointer layout" {
    const CalcVTable = VTable(.{
        .Add = *const fn (*anyopaque, i32, i32) callconv(.c) i32,
        .Reset = fn (*anyopaque) callconv(.c) void,
    });

    const info = @typeInfo(CalcVTable).@"struct";
    try std.testing.expectEqual(.@"extern", info.layout);
    try std.testing.expectEqual(@as(usize, 2), info.field_names.len);
    try std.testing.expectEqualStrings("Add", info.field_names[0]);
    try std.testing.expectEqualStrings("Reset", info.field_names[1]);
    try std.testing.expectEqual(2 * @sizeOf(*const anyopaque), @sizeOf(CalcVTable));
}
