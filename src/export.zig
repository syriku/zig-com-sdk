//! Compile-time batch C-ABI symbol export utilities (`com.exportMethods`, `com.exportSymbol`).

const std = @import("std");
const hresult = @import("hresult.zig");
const abi = @import("abi.zig");
const meta = @import("meta.zig");
const thunk = @import("thunk.zig");

//======================================================================================================================
// C ABI signatures and method thunks
//======================================================================================================================
/// Determine the generated `callconv(.c)` ABI function type for `Impl.<method_name>`.
pub fn ExportAbiFnType(comptime Impl: type, comptime method_name: []const u8) type {
    if (@typeInfo(Impl) != .@"struct") {
        @compileError("Expected a struct type for C-ABI export, got " ++ @typeName(Impl));
    }
    if (!@hasDecl(Impl, method_name)) {
        @compileError(@typeName(Impl) ++ " has no public declaration named '" ++ method_name ++ "'");
    }

    const decl = @field(Impl, method_name);
    const fn_info = switch (@typeInfo(@TypeOf(decl))) {
        .@"fn" => |f| f,
        else => @compileError(@typeName(Impl) ++ "." ++ method_name ++ " is not a function"),
    };

    if (fn_info.is_generic or fn_info.attrs.varargs) {
        @compileError(
            @typeName(Impl) ++ "." ++ method_name ++ " cannot be generic or variadic for C-ABI export",
        );
    }

    const RawRet = fn_info.return_type orelse
        @compileError("Missing return type on " ++ @typeName(Impl) ++ "." ++ method_name);
    const AbiRet = switch (@typeInfo(RawRet)) {
        .error_union => |eu| blk: {
            if (eu.payload == void or eu.payload == hresult.HRESULT) {
                break :blk hresult.HRESULT;
            }
            @compileError(
                "Exported C-ABI method returning an error union must have `void` or `HRESULT` payload, got " ++
                    @typeName(RawRet),
            );
        },
        else => RawRet,
    };

    const is_instance_method = fn_info.param_types.len >= 1 and
        meta.isReceiverPtr(
            Impl,
            fn_info.param_types[0] orelse @compileError("Generic parameter not allowed"),
        );

    if (is_instance_method) {
        const user_arity = fn_info.param_types.len - 1;
        var param_types: [user_arity + 1]type = undefined;
        var param_attrs: [user_arity + 1]std.lang.Type.Fn.ParamAttributes = undefined;

        param_types[0] = *anyopaque;
        param_attrs[0] = .{};

        for (0..user_arity) |i| {
            param_types[i + 1] = fn_info.param_types[i + 1].?;
            param_attrs[i + 1] = fn_info.param_attrs[i + 1];
        }

        return @Fn(
            &param_types,
            &param_attrs,
            AbiRet,
            .{
                .@"callconv" = .c,
                .varargs = false,
            },
        );
    } else {
        return abi.makeStaticAbiFnTypeWithCC(@TypeOf(decl), .c, AbiRet);
    }
}

//----------------------------------------------------------------------------------------------------------------------
/// Generate a C-ABI (`callconv(.c)`) thunk pointer for `Impl.<method_name>`.
///
/// - Instance methods taking `*Impl` or `*const Impl` receive `self: *anyopaque` as parameter 0.
/// - Static functions without a receiver are wrapped with matching parameters and `callconv(.c)`.
/// - Methods returning `ErrorSet!void` or `ErrorSet!HRESULT` automatically return `HRESULT`.
pub fn methodThunk(
    comptime Impl: type,
    comptime method_name: []const u8,
) *const ExportAbiFnType(Impl, method_name) {
    const AbiFn = ExportAbiFnType(Impl, method_name);
    const fn_info = @typeInfo(@TypeOf(@field(Impl, method_name))).@"fn";
    const is_instance_method = fn_info.param_types.len >= 1 and
        meta.isReceiverPtr(Impl, fn_info.param_types[0].?);

    if (is_instance_method) {
        return thunk.makeDirectThunk(Impl, method_name, AbiFn);
    } else {
        return thunk.makeStaticThunk(Impl, method_name, AbiFn);
    }
}

//======================================================================================================================
// Symbol exports
//======================================================================================================================
/// Export a single function or function pointer under `symbol_name` with the given `linkage`.
pub fn exportSymbol(
    comptime fn_or_ptr: anytype,
    comptime symbol_name: []const u8,
    comptime linkage: std.lang.GlobalLinkage,
) void {
    const T = @TypeOf(fn_or_ptr);
    switch (@typeInfo(T)) {
        .pointer => |ptr| {
            if (ptr.size != .one or @typeInfo(ptr.child) != .@"fn") {
                @compileError(
                    "exportSymbol expected a function pointer `*const fn (...) ...`, got " ++ @typeName(T),
                );
            }
            @export(fn_or_ptr, .{
                .name = symbol_name,
                .linkage = linkage,
            });
        },
        .@"fn" => {
            @export(&fn_or_ptr, .{
                .name = symbol_name,
                .linkage = linkage,
            });
        },
        else => @compileError(
            "exportSymbol expected a function or function pointer, got " ++ @typeName(T),
        ),
    }
}

//----------------------------------------------------------------------------------------------------------------------
/// Batch-generate `callconv(.c)` thunks and `@export` linker symbols for selected methods of `Impl`.
///
/// Supported `options` fields:
/// - `.methods`: Required tuple of method name strings, e.g. `.{ "get", "set", "reset" }`.
/// - `.prefix`: Optional symbol prefix string (defaults to `""`).
/// - `.linkage`: Optional `std.lang.GlobalLinkage` (defaults to `.strong`).
///
/// Example:
/// ```zig
/// comptime {
///     com.exportMethods(Value, .{
///         .prefix = "value_",
///         .methods = .{ "get", "set", "reset" },
///     });
/// }
/// ```
pub fn exportMethods(comptime Impl: type, comptime options: anytype) void {
    @setEvalBranchQuota(100_000);
    const Opts = @TypeOf(options);
    if (@typeInfo(Opts) != .@"struct") {
        @compileError("exportMethods expects an options struct literal, got " ++ @typeName(Opts));
    }
    if (!@hasField(Opts, "methods")) {
        @compileError("exportMethods options requires a `.methods` tuple of method names");
    }

    const prefix: []const u8 = if (@hasField(Opts, "prefix")) options.prefix else "";
    const linkage: std.lang.GlobalLinkage = if (@hasField(Opts, "linkage")) options.linkage else .strong;

    const MethodsList = @TypeOf(options.methods);
    const methods_info = switch (@typeInfo(MethodsList)) {
        .@"struct" => |s| s,
        else => @compileError("exportMethods `.methods` must be a tuple of method name strings"),
    };
    if (!methods_info.is_tuple) {
        @compileError(
            "exportMethods `.methods` must be a tuple of method name strings, e.g. `.{ \"get\", \"set\" }`",
        );
    }

    inline for (0..methods_info.field_names.len) |i| {
        const method_name: []const u8 = options.methods[i];
        const thunk_ptr = comptime methodThunk(Impl, method_name);
        const symbol_name = prefix ++ method_name;
        @export(thunk_ptr, .{
            .name = symbol_name,
            .linkage = linkage,
        });
    }
}
