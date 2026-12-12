//! Compile-time ABI thunk specialization (0 through 32 user parameters).
//!
//! Bridges C/COM ABI function signatures (`callconv(.winapi)` / `callconv(.c)`) into idiomatic
//! Zig struct methods, supporting both multi-interface COM slot `@fieldParentPtr` offset
//! recovery and direct `*Impl` C-ABI pointer casting, as well as HRESULT and output parameter bridging.

const std = @import("std");
const abi_mod = @import("abi.zig");
const meta = @import("meta.zig");
const parentFromSlot = @import("slot.zig").parentFromSlot;
const hresult = @import("hresult.zig");

//======================================================================================================================
// Thunk parameter limit
//======================================================================================================================
/// Maximum supported user parameter count (excluding the implicit `this: *anyopaque` receiver).
pub const max_arity: usize = 32;

//======================================================================================================================
// Method invocation and return value conversion
//======================================================================================================================
/// Bridge an implementation method's return value into the target ABI return type.
inline fn bridgeReturn(comptime AbiRet: type, result: anytype) AbiRet {
    const ResType = @TypeOf(result);
    if (ResType == AbiRet) {
        return result;
    }
    if (AbiRet == hresult.HRESULT and @typeInfo(ResType) == .error_union) {
        if (result) |payload| {
            if (@TypeOf(payload) == void) return hresult.S_OK;
            if (@TypeOf(payload) == hresult.HRESULT) return payload;
            @compileError(
                "Unsupported error-union payload for HRESULT thunk bridging: " ++ @typeName(ResType),
            );
        } else |err| {
            return hresult.fromError(err);
        }
    }
    @compileError(
        "Cannot bridge return type " ++ @typeName(ResType) ++ " to ABI return type " ++ @typeName(AbiRet),
    );
}

//----------------------------------------------------------------------------------------------------------------------
/// Forward `receiver` and `args_tuple` to `@field(Impl, method_name)` and convert the return value.
inline fn invokeBound(
    comptime Impl: type,
    comptime method_name: []const u8,
    comptime AbiRet: type,
    receiver: anytype,
    args_tuple: anytype,
) AbiRet {
    const impl_fn = @field(Impl, method_name);
    const ImplFn = @TypeOf(impl_fn);
    const arity = @typeInfo(@TypeOf(args_tuple)).@"struct".field_names.len;
    const returns_out = comptime meta.returnsViaOutParam(AbiRet, @TypeOf(args_tuple), ImplFn);
    const input_count = if (returns_out) arity - 1 else arity;

    var call_args: std.meta.ArgsTuple(ImplFn) = undefined;
    call_args[0] = receiver;
    inline for (0..input_count) |i| {
        call_args[i + 1] = args_tuple[i];
    }
    const result = @call(.auto, impl_fn, call_args);
    if (returns_out) {
        args_tuple[input_count].* = result catch |err| return hresult.fromError(err);
        return hresult.S_OK;
    }
    return bridgeReturn(AbiRet, result);
}

//----------------------------------------------------------------------------------------------------------------------
/// Forward `args_tuple` to a static (non-method) function `@field(Impl, method_name)` and convert the return value.
inline fn invokeStatic(
    comptime Impl: type,
    comptime method_name: []const u8,
    comptime AbiRet: type,
    args_tuple: anytype,
) AbiRet {
    const impl_fn = @field(Impl, method_name);
    const ImplFn = @TypeOf(impl_fn);
    const arity = @typeInfo(@TypeOf(args_tuple)).@"struct".field_names.len;

    var call_args: std.meta.ArgsTuple(ImplFn) = undefined;
    inline for (0..arity) |i| {
        call_args[i] = args_tuple[i];
    }
    return bridgeReturn(AbiRet, @call(.auto, impl_fn, call_args));
}

//======================================================================================================================
// Receiver extraction for COM slots and direct pointers
//======================================================================================================================
/// Generate a specialized COM interface slot thunk that recovers `*ComObject` from an arbitrary
/// `slot_field_name` inside `ComObject.slots` via `@fieldParentPtr`, then invokes `Impl.<method_name>`.
pub fn makeComSlotThunk(
    comptime ComObject: type,
    comptime Slots: type,
    comptime slot_field_name: []const u8,
    comptime SlotRaw: type,
    comptime Impl: type,
    comptime method_name: []const u8,
    comptime AbiFn: type,
) *const AbiFn {
    const Extractor = struct {
        pub inline fn extract(self_raw: *anyopaque) *Impl {
            const obj_ptr = parentFromSlot(
                ComObject,
                Slots,
                slot_field_name,
                SlotRaw,
                self_raw,
            );
            return &obj_ptr.impl;
        }
    };
    return makeBoundThunk(Impl, method_name, AbiFn, Extractor);
}

//----------------------------------------------------------------------------------------------------------------------
/// Generate a specialized direct pointer thunk (`self: *anyopaque` -> `*Impl` / `*const Impl`)
/// suitable for C-ABI exports and standalone non-offset VTables.
pub fn makeDirectThunk(
    comptime Impl: type,
    comptime method_name: []const u8,
    comptime AbiFn: type,
) *const AbiFn {
    const impl_fn_info = @typeInfo(@TypeOf(@field(Impl, method_name))).@"fn";
    const ReceiverPtr = impl_fn_info.param_types[0] orelse
        @compileError("Receiver parameter cannot be generic on " ++ @typeName(Impl) ++ "." ++ method_name);

    const Extractor = struct {
        pub inline fn extract(self_raw: *anyopaque) ReceiverPtr {
            return @ptrCast(@alignCast(self_raw));
        }
    };
    return makeBoundThunk(Impl, method_name, AbiFn, Extractor);
}

//======================================================================================================================
// Bound method thunks
//======================================================================================================================
/// Generate an ABI thunk taking `self: *anyopaque` plus 0..32 user arguments, extracting the
/// Zig receiver via `Extractor.extract(self)`.
pub fn makeBoundThunk(
    comptime Impl: type,
    comptime method_name: []const u8,
    comptime AbiFn: type,
    comptime Extractor: type,
) *const AbiFn {
    const fn_info = @typeInfo(AbiFn).@"fn";
    const cc = fn_info.attrs.@"callconv";
    const Ret = fn_info.return_type.?;
    const P = fn_info.param_types;

    if (P.len == 0 or P[0].? != *anyopaque) {
        @compileError(
            "Bound ABI function must begin with `*anyopaque` self parameter, got " ++ @typeName(AbiFn),
        );
    }

    const user_arity = P.len - 1;
    return switch (user_arity) {
        0 => &struct {
            fn thunk(s: *anyopaque) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{});
            }
        }.thunk,
        1 => &struct {
            fn thunk(s: *anyopaque, a0: P[1].?) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{a0});
            }
        }.thunk,
        2 => &struct {
            fn thunk(s: *anyopaque, a0: P[1].?, a1: P[2].?) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{ a0, a1 });
            }
        }.thunk,
        3 => &struct {
            fn thunk(s: *anyopaque, a0: P[1].?, a1: P[2].?, a2: P[3].?) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0, a1, a2,
                });
            }
        }.thunk,
        4 => &struct {
            fn thunk(s: *anyopaque, a0: P[1].?, a1: P[2].?, a2: P[3].?, a3: P[4].?) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0, a1, a2, a3,
                });
            }
        }.thunk,
        5 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0, a1, a2, a3, a4,
                });
            }
        }.thunk,
        6 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0, a1, a2, a3, a4, a5,
                });
            }
        }.thunk,
        7 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0, a1, a2, a3, a4, a5, a6,
                });
            }
        }.thunk,
        8 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0, a1, a2, a3, a4, a5, a6, a7,
                });
            }
        }.thunk,
        9 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0, a1, a2, a3, a4, a5, a6, a7,
                    a8,
                });
            }
        }.thunk,
        10 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0, a1, a2, a3, a4, a5, a6, a7,
                    a8, a9,
                });
            }
        }.thunk,
        11 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0, a1, a2,  a3, a4, a5, a6, a7,
                    a8, a9, a10,
                });
            }
        }.thunk,
        12 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
                a11: P[12].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0, a1, a2,  a3,  a4, a5, a6, a7,
                    a8, a9, a10, a11,
                });
            }
        }.thunk,
        13 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
                a11: P[12].?,
                a12: P[13].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0, a1, a2,  a3,  a4,  a5, a6, a7,
                    a8, a9, a10, a11, a12,
                });
            }
        }.thunk,
        14 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
                a11: P[12].?,
                a12: P[13].?,
                a13: P[14].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0, a1, a2,  a3,  a4,  a5,  a6, a7,
                    a8, a9, a10, a11, a12, a13,
                });
            }
        }.thunk,
        15 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
                a11: P[12].?,
                a12: P[13].?,
                a13: P[14].?,
                a14: P[15].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0, a1, a2,  a3,  a4,  a5,  a6,  a7,
                    a8, a9, a10, a11, a12, a13, a14,
                });
            }
        }.thunk,
        16 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
                a11: P[12].?,
                a12: P[13].?,
                a13: P[14].?,
                a14: P[15].?,
                a15: P[16].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0, a1, a2,  a3,  a4,  a5,  a6,  a7,
                    a8, a9, a10, a11, a12, a13, a14, a15,
                });
            }
        }.thunk,
        17 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
                a11: P[12].?,
                a12: P[13].?,
                a13: P[14].?,
                a14: P[15].?,
                a15: P[16].?,
                a16: P[17].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0,  a1, a2,  a3,  a4,  a5,  a6,  a7,
                    a8,  a9, a10, a11, a12, a13, a14, a15,
                    a16,
                });
            }
        }.thunk,
        18 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
                a11: P[12].?,
                a12: P[13].?,
                a13: P[14].?,
                a14: P[15].?,
                a15: P[16].?,
                a16: P[17].?,
                a17: P[18].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0,  a1,  a2,  a3,  a4,  a5,  a6,  a7,
                    a8,  a9,  a10, a11, a12, a13, a14, a15,
                    a16, a17,
                });
            }
        }.thunk,
        19 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
                a11: P[12].?,
                a12: P[13].?,
                a13: P[14].?,
                a14: P[15].?,
                a15: P[16].?,
                a16: P[17].?,
                a17: P[18].?,
                a18: P[19].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0,  a1,  a2,  a3,  a4,  a5,  a6,  a7,
                    a8,  a9,  a10, a11, a12, a13, a14, a15,
                    a16, a17, a18,
                });
            }
        }.thunk,
        20 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
                a11: P[12].?,
                a12: P[13].?,
                a13: P[14].?,
                a14: P[15].?,
                a15: P[16].?,
                a16: P[17].?,
                a17: P[18].?,
                a18: P[19].?,
                a19: P[20].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0,  a1,  a2,  a3,  a4,  a5,  a6,  a7,
                    a8,  a9,  a10, a11, a12, a13, a14, a15,
                    a16, a17, a18, a19,
                });
            }
        }.thunk,
        21 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
                a11: P[12].?,
                a12: P[13].?,
                a13: P[14].?,
                a14: P[15].?,
                a15: P[16].?,
                a16: P[17].?,
                a17: P[18].?,
                a18: P[19].?,
                a19: P[20].?,
                a20: P[21].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0,  a1,  a2,  a3,  a4,  a5,  a6,  a7,
                    a8,  a9,  a10, a11, a12, a13, a14, a15,
                    a16, a17, a18, a19, a20,
                });
            }
        }.thunk,
        22 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
                a11: P[12].?,
                a12: P[13].?,
                a13: P[14].?,
                a14: P[15].?,
                a15: P[16].?,
                a16: P[17].?,
                a17: P[18].?,
                a18: P[19].?,
                a19: P[20].?,
                a20: P[21].?,
                a21: P[22].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0,  a1,  a2,  a3,  a4,  a5,  a6,  a7,
                    a8,  a9,  a10, a11, a12, a13, a14, a15,
                    a16, a17, a18, a19, a20, a21,
                });
            }
        }.thunk,
        23 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
                a11: P[12].?,
                a12: P[13].?,
                a13: P[14].?,
                a14: P[15].?,
                a15: P[16].?,
                a16: P[17].?,
                a17: P[18].?,
                a18: P[19].?,
                a19: P[20].?,
                a20: P[21].?,
                a21: P[22].?,
                a22: P[23].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0,  a1,  a2,  a3,  a4,  a5,  a6,  a7,
                    a8,  a9,  a10, a11, a12, a13, a14, a15,
                    a16, a17, a18, a19, a20, a21, a22,
                });
            }
        }.thunk,
        24 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
                a11: P[12].?,
                a12: P[13].?,
                a13: P[14].?,
                a14: P[15].?,
                a15: P[16].?,
                a16: P[17].?,
                a17: P[18].?,
                a18: P[19].?,
                a19: P[20].?,
                a20: P[21].?,
                a21: P[22].?,
                a22: P[23].?,
                a23: P[24].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0,  a1,  a2,  a3,  a4,  a5,  a6,  a7,
                    a8,  a9,  a10, a11, a12, a13, a14, a15,
                    a16, a17, a18, a19, a20, a21, a22, a23,
                });
            }
        }.thunk,
        25 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
                a11: P[12].?,
                a12: P[13].?,
                a13: P[14].?,
                a14: P[15].?,
                a15: P[16].?,
                a16: P[17].?,
                a17: P[18].?,
                a18: P[19].?,
                a19: P[20].?,
                a20: P[21].?,
                a21: P[22].?,
                a22: P[23].?,
                a23: P[24].?,
                a24: P[25].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0,  a1,  a2,  a3,  a4,  a5,  a6,  a7,
                    a8,  a9,  a10, a11, a12, a13, a14, a15,
                    a16, a17, a18, a19, a20, a21, a22, a23,
                    a24,
                });
            }
        }.thunk,
        26 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
                a11: P[12].?,
                a12: P[13].?,
                a13: P[14].?,
                a14: P[15].?,
                a15: P[16].?,
                a16: P[17].?,
                a17: P[18].?,
                a18: P[19].?,
                a19: P[20].?,
                a20: P[21].?,
                a21: P[22].?,
                a22: P[23].?,
                a23: P[24].?,
                a24: P[25].?,
                a25: P[26].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0,  a1,  a2,  a3,  a4,  a5,  a6,  a7,
                    a8,  a9,  a10, a11, a12, a13, a14, a15,
                    a16, a17, a18, a19, a20, a21, a22, a23,
                    a24, a25,
                });
            }
        }.thunk,
        27 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
                a11: P[12].?,
                a12: P[13].?,
                a13: P[14].?,
                a14: P[15].?,
                a15: P[16].?,
                a16: P[17].?,
                a17: P[18].?,
                a18: P[19].?,
                a19: P[20].?,
                a20: P[21].?,
                a21: P[22].?,
                a22: P[23].?,
                a23: P[24].?,
                a24: P[25].?,
                a25: P[26].?,
                a26: P[27].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0,  a1,  a2,  a3,  a4,  a5,  a6,  a7,
                    a8,  a9,  a10, a11, a12, a13, a14, a15,
                    a16, a17, a18, a19, a20, a21, a22, a23,
                    a24, a25, a26,
                });
            }
        }.thunk,
        28 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
                a11: P[12].?,
                a12: P[13].?,
                a13: P[14].?,
                a14: P[15].?,
                a15: P[16].?,
                a16: P[17].?,
                a17: P[18].?,
                a18: P[19].?,
                a19: P[20].?,
                a20: P[21].?,
                a21: P[22].?,
                a22: P[23].?,
                a23: P[24].?,
                a24: P[25].?,
                a25: P[26].?,
                a26: P[27].?,
                a27: P[28].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0,  a1,  a2,  a3,  a4,  a5,  a6,  a7,
                    a8,  a9,  a10, a11, a12, a13, a14, a15,
                    a16, a17, a18, a19, a20, a21, a22, a23,
                    a24, a25, a26, a27,
                });
            }
        }.thunk,
        29 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
                a11: P[12].?,
                a12: P[13].?,
                a13: P[14].?,
                a14: P[15].?,
                a15: P[16].?,
                a16: P[17].?,
                a17: P[18].?,
                a18: P[19].?,
                a19: P[20].?,
                a20: P[21].?,
                a21: P[22].?,
                a22: P[23].?,
                a23: P[24].?,
                a24: P[25].?,
                a25: P[26].?,
                a26: P[27].?,
                a27: P[28].?,
                a28: P[29].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0,  a1,  a2,  a3,  a4,  a5,  a6,  a7,
                    a8,  a9,  a10, a11, a12, a13, a14, a15,
                    a16, a17, a18, a19, a20, a21, a22, a23,
                    a24, a25, a26, a27, a28,
                });
            }
        }.thunk,
        30 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
                a11: P[12].?,
                a12: P[13].?,
                a13: P[14].?,
                a14: P[15].?,
                a15: P[16].?,
                a16: P[17].?,
                a17: P[18].?,
                a18: P[19].?,
                a19: P[20].?,
                a20: P[21].?,
                a21: P[22].?,
                a22: P[23].?,
                a23: P[24].?,
                a24: P[25].?,
                a25: P[26].?,
                a26: P[27].?,
                a27: P[28].?,
                a28: P[29].?,
                a29: P[30].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0,  a1,  a2,  a3,  a4,  a5,  a6,  a7,
                    a8,  a9,  a10, a11, a12, a13, a14, a15,
                    a16, a17, a18, a19, a20, a21, a22, a23,
                    a24, a25, a26, a27, a28, a29,
                });
            }
        }.thunk,
        31 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
                a11: P[12].?,
                a12: P[13].?,
                a13: P[14].?,
                a14: P[15].?,
                a15: P[16].?,
                a16: P[17].?,
                a17: P[18].?,
                a18: P[19].?,
                a19: P[20].?,
                a20: P[21].?,
                a21: P[22].?,
                a22: P[23].?,
                a23: P[24].?,
                a24: P[25].?,
                a25: P[26].?,
                a26: P[27].?,
                a27: P[28].?,
                a28: P[29].?,
                a29: P[30].?,
                a30: P[31].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0,  a1,  a2,  a3,  a4,  a5,  a6,  a7,
                    a8,  a9,  a10, a11, a12, a13, a14, a15,
                    a16, a17, a18, a19, a20, a21, a22, a23,
                    a24, a25, a26, a27, a28, a29, a30,
                });
            }
        }.thunk,
        32 => &struct {
            fn thunk(
                s: *anyopaque,
                a0: P[1].?,
                a1: P[2].?,
                a2: P[3].?,
                a3: P[4].?,
                a4: P[5].?,
                a5: P[6].?,
                a6: P[7].?,
                a7: P[8].?,
                a8: P[9].?,
                a9: P[10].?,
                a10: P[11].?,
                a11: P[12].?,
                a12: P[13].?,
                a13: P[14].?,
                a14: P[15].?,
                a15: P[16].?,
                a16: P[17].?,
                a17: P[18].?,
                a18: P[19].?,
                a19: P[20].?,
                a20: P[21].?,
                a21: P[22].?,
                a22: P[23].?,
                a23: P[24].?,
                a24: P[25].?,
                a25: P[26].?,
                a26: P[27].?,
                a27: P[28].?,
                a28: P[29].?,
                a29: P[30].?,
                a30: P[31].?,
                a31: P[32].?,
            ) callconv(cc) Ret {
                return invokeBound(Impl, method_name, Ret, Extractor.extract(s), .{
                    a0,  a1,  a2,  a3,  a4,  a5,  a6,  a7,
                    a8,  a9,  a10, a11, a12, a13, a14, a15,
                    a16, a17, a18, a19, a20, a21, a22, a23,
                    a24, a25, a26, a27, a28, a29, a30, a31,
                });
            }
        }.thunk,
        else => @compileError(std.fmt.comptimePrint(
            "COM/ABI thunk supports up to {d} method parameters, but {s}.{s} has {d}",
            .{ max_arity, @typeName(Impl), method_name, user_arity },
        )),
    };
}

//======================================================================================================================
// Static function thunks
//======================================================================================================================
/// Generate a specialized C-ABI thunk for a static (non-receiver) function on `Impl` (0..8 args).
pub fn makeStaticThunk(
    comptime Impl: type,
    comptime method_name: []const u8,
    comptime AbiFn: type,
) *const AbiFn {
    const fn_info = @typeInfo(AbiFn).@"fn";
    const cc = fn_info.attrs.@"callconv";
    const Ret = fn_info.return_type.?;
    const P = fn_info.param_types;

    return switch (P.len) {
        0 => &struct {
            fn thunk() callconv(cc) Ret {
                return invokeStatic(Impl, method_name, Ret, .{});
            }
        }.thunk,
        1 => &struct {
            fn thunk(a0: P[0].?) callconv(cc) Ret {
                return invokeStatic(Impl, method_name, Ret, .{a0});
            }
        }.thunk,
        2 => &struct {
            fn thunk(a0: P[0].?, a1: P[1].?) callconv(cc) Ret {
                return invokeStatic(Impl, method_name, Ret, .{ a0, a1 });
            }
        }.thunk,
        3 => &struct {
            fn thunk(a0: P[0].?, a1: P[1].?, a2: P[2].?) callconv(cc) Ret {
                return invokeStatic(Impl, method_name, Ret, .{ a0, a1, a2 });
            }
        }.thunk,
        4 => &struct {
            fn thunk(a0: P[0].?, a1: P[1].?, a2: P[2].?, a3: P[3].?) callconv(cc) Ret {
                return invokeStatic(Impl, method_name, Ret, .{ a0, a1, a2, a3 });
            }
        }.thunk,
        5 => &struct {
            fn thunk(a0: P[0].?, a1: P[1].?, a2: P[2].?, a3: P[3].?, a4: P[4].?) callconv(cc) Ret {
                return invokeStatic(Impl, method_name, Ret, .{ a0, a1, a2, a3, a4 });
            }
        }.thunk,
        6 => &struct {
            fn thunk(
                a0: P[0].?,
                a1: P[1].?,
                a2: P[2].?,
                a3: P[3].?,
                a4: P[4].?,
                a5: P[5].?,
            ) callconv(cc) Ret {
                return invokeStatic(Impl, method_name, Ret, .{ a0, a1, a2, a3, a4, a5 });
            }
        }.thunk,
        7 => &struct {
            fn thunk(
                a0: P[0].?,
                a1: P[1].?,
                a2: P[2].?,
                a3: P[3].?,
                a4: P[4].?,
                a5: P[5].?,
                a6: P[6].?,
            ) callconv(cc) Ret {
                return invokeStatic(Impl, method_name, Ret, .{ a0, a1, a2, a3, a4, a5, a6 });
            }
        }.thunk,
        8 => &struct {
            fn thunk(
                a0: P[0].?,
                a1: P[1].?,
                a2: P[2].?,
                a3: P[3].?,
                a4: P[4].?,
                a5: P[5].?,
                a6: P[6].?,
                a7: P[7].?,
            ) callconv(cc) Ret {
                return invokeStatic(Impl, method_name, Ret, .{
                    a0, a1, a2, a3, a4, a5, a6, a7,
                });
            }
        }.thunk,
        else => @compileError(
            "Static C-ABI export supports up to 8 parameters on " ++ @typeName(Impl) ++ "." ++ method_name,
        ),
    };
}

//======================================================================================================================
// Tests
//======================================================================================================================
test "direct thunk forwards arguments and bridges error unions to HRESULT" {
    const Sample = struct {
        acc: i32 = 10,

        pub fn add(self: *@This(), delta: i32) i32 {
            self.acc += delta;
            return self.acc;
        }

        pub fn setNonNegative(self: *@This(), v: i32) hresult.ComError!void {
            if (v < 0) return error.InvalidArg;
            self.acc = v;
        }
    };

    const AddAbi = abi_mod.makeAbiFnTypeWithCC(fn (i32) i32, .c);
    const SetAbi = abi_mod.makeAbiFnTypeWithCC(fn (i32) hresult.HRESULT, .c);

    const add_fn = makeDirectThunk(Sample, "add", AddAbi);
    const set_fn = makeDirectThunk(Sample, "setNonNegative", SetAbi);

    var s = Sample{};
    try std.testing.expectEqual(@as(i32, 25), add_fn(@ptrCast(&s), 15));
    try std.testing.expectEqual(hresult.E_INVALIDARG, set_fn(@ptrCast(&s), -1));
    try std.testing.expectEqual(@as(i32, 25), s.acc);
    try std.testing.expectEqual(hresult.S_OK, set_fn(@ptrCast(&s), 99));
    try std.testing.expectEqual(@as(i32, 99), s.acc);
}
