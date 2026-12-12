//! Target-aware COM ABI calling convention and compile-time VTable function signature builders.

const std = @import("std");
const builtin = @import("builtin");

//----------------------------------------------------------------------------------------------------------------------
/// Alias matching `abi.@"callconv"` (`callconv` is a reserved Zig keyword).
pub const @"callconv": std.lang.CallingConvention = calling_convention;

//======================================================================================================================
// COM calling convention
//======================================================================================================================
/// Platform COM ABI calling convention (`STDMETHODCALLTYPE`).
///
/// Uses `.winapi` on Windows targets (`x86_64_win`, `x86_stdcall`, etc.) and `.c` on
/// non-Windows targets so the COM infrastructure and tests work cross-platform.
pub const calling_convention: std.lang.CallingConvention = if (builtin.os.tag == .windows)
    .winapi
else
    .c;

//======================================================================================================================
// ABI function types
//======================================================================================================================
/// Extract the underlying `.@"fn"` type from either `fn (...) Ret` or `*const fn (...) Ret`.
pub fn unwrapFnType(comptime Sig: type) type {
    return switch (@typeInfo(Sig)) {
        .@"fn" => Sig,
        .pointer => |ptr| if (ptr.size == .one and @typeInfo(ptr.child) == .@"fn")
            ptr.child
        else
            @compileError(
                "Expected function signature or single function pointer type, got " ++ @typeName(Sig),
            ),
        else => @compileError("Expected function signature type `fn (...) Ret`, got " ++ @typeName(Sig)),
    };
}

//----------------------------------------------------------------------------------------------------------------------
/// Prepend `this: *anyopaque` and apply `cc` calling convention to a method signature `Sig`.
pub fn makeAbiFnTypeWithCC(
    comptime Sig: type,
    comptime cc: std.lang.CallingConvention,
) type {
    const Fn = unwrapFnType(Sig);
    const info = @typeInfo(Fn).@"fn";

    if (info.is_generic) {
        @compileError("ABI interface method signature cannot be generic: " ++ @typeName(Sig));
    }
    if (info.attrs.varargs) {
        @compileError("ABI interface method signature cannot be variadic: " ++ @typeName(Sig));
    }
    const Ret = info.return_type orelse
        @compileError("Missing return type in signature " ++ @typeName(Sig));

    const user_arity = info.param_types.len;
    var param_types: [user_arity + 1]type = undefined;
    var param_attrs: [user_arity + 1]std.lang.Type.Fn.ParamAttributes = undefined;

    param_types[0] = *anyopaque;
    param_attrs[0] = .{};

    for (0..user_arity) |i| {
        param_types[i + 1] = info.param_types[i] orelse
            @compileError("Interface method parameter cannot be generic/anytype in " ++ @typeName(Sig));
        param_attrs[i + 1] = info.param_attrs[i];
    }

    return @Fn(
        &param_types,
        &param_attrs,
        Ret,
        .{
            .@"callconv" = cc,
            .varargs = false,
        },
    );
}

//----------------------------------------------------------------------------------------------------------------------
/// Construct a raw ABI function type WITHOUT prepending `this: *anyopaque` (for static C exports).
pub fn makeStaticAbiFnTypeWithCC(
    comptime Sig: type,
    comptime cc: std.lang.CallingConvention,
    comptime OverrideRet: ?type,
) type {
    const Fn = unwrapFnType(Sig);
    const info = @typeInfo(Fn).@"fn";

    if (info.is_generic) {
        @compileError("Exported function cannot be generic: " ++ @typeName(Sig));
    }
    if (info.attrs.varargs) {
        @compileError("Exported function cannot be variadic: " ++ @typeName(Sig));
    }
    const Ret = OverrideRet orelse
        (info.return_type orelse @compileError("Missing return type in " ++ @typeName(Sig)));

    const arity = info.param_types.len;
    var param_types: [arity]type = undefined;
    var param_attrs: [arity]std.lang.Type.Fn.ParamAttributes = undefined;

    for (0..arity) |i| {
        param_types[i] = info.param_types[i] orelse
            @compileError("Exported function parameter cannot be generic/anytype in " ++ @typeName(Sig));
        param_attrs[i] = info.param_attrs[i];
    }

    return @Fn(
        &param_types,
        &param_attrs,
        Ret,
        .{
            .@"callconv" = cc,
            .varargs = false,
        },
    );
}

//======================================================================================================================
// VTable function types
//======================================================================================================================
/// Construct the COM VTable function body type (`fn (*anyopaque, ...) callconv(abi.calling_convention) Ret`).
pub fn makeVTableFnType(comptime Sig: type) type {
    return makeAbiFnTypeWithCC(Sig, calling_convention);
}

//----------------------------------------------------------------------------------------------------------------------
/// Construct the COM VTable function pointer type
/// (`*const fn (*anyopaque, ...) callconv(abi.calling_convention) Ret`).
pub fn makeVTableFnPtrType(comptime Sig: type) type {
    return *const makeVTableFnType(Sig);
}

//======================================================================================================================
// Tests
//======================================================================================================================
test "makeVTableFnPtrType prepends *anyopaque and sets COM calling convention" {
    const Ptr = makeVTableFnPtrType(fn (*i32, u64) i32);
    try std.testing.expect(Ptr == *const makeVTableFnType(fn (*i32, u64) i32));
    const ptr_info = @typeInfo(Ptr).pointer;
    try std.testing.expectEqual(.one, ptr_info.size);

    const fn_info = @typeInfo(ptr_info.child).@"fn";
    try std.testing.expectEqual(@as(usize, 3), fn_info.param_types.len);
    try std.testing.expect(fn_info.param_types[0].? == *anyopaque);
    try std.testing.expect(fn_info.param_types[1].? == *i32);
    try std.testing.expect(fn_info.param_types[2].? == u64);
    try std.testing.expect(fn_info.return_type.? == i32);
    try std.testing.expectEqual(calling_convention, fn_info.attrs.@"callconv");
}
