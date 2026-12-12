//! COM `HRESULT` status codes, predicates, and idiomatic Zig error-union bridging.

const std = @import("std");

//----------------------------------------------------------------------------------------------------------------------
/// Standard 32-bit signed COM result code.
pub const HRESULT = i32;

//======================================================================================================================
// HRESULT conversions
//======================================================================================================================
/// Convert a 32-bit unsigned hex `HRESULT` constant into signed `HRESULT` (`i32`).
pub inline fn fromCode(code: u32) HRESULT {
    return @bitCast(code);
}

//----------------------------------------------------------------------------------------------------------------------
/// Convert a signed `HRESULT` into its raw 32-bit unsigned bit pattern.
pub inline fn toCode(hr: HRESULT) u32 {
    return @bitCast(hr);
}

//======================================================================================================================
// Standard COM success codes
//======================================================================================================================
pub const S_OK: HRESULT = 0;

//----------------------------------------------------------------------------------------------------------------------
pub const S_FALSE: HRESULT = 1;

//======================================================================================================================
// Standard COM error codes
//======================================================================================================================
pub const E_UNEXPECTED: HRESULT = fromCode(0x8000FFFF);

//----------------------------------------------------------------------------------------------------------------------
pub const E_NOTIMPL: HRESULT = fromCode(0x80004001);

//----------------------------------------------------------------------------------------------------------------------
pub const E_OUTOFMEMORY: HRESULT = fromCode(0x8007000E);

//----------------------------------------------------------------------------------------------------------------------
pub const E_INVALIDARG: HRESULT = fromCode(0x80070057);

//----------------------------------------------------------------------------------------------------------------------
pub const E_NOINTERFACE: HRESULT = fromCode(0x80004002);

//----------------------------------------------------------------------------------------------------------------------
pub const E_POINTER: HRESULT = fromCode(0x80004003);

//----------------------------------------------------------------------------------------------------------------------
pub const E_HANDLE: HRESULT = fromCode(0x80070006);

//----------------------------------------------------------------------------------------------------------------------
pub const E_ABORT: HRESULT = fromCode(0x80004004);

//----------------------------------------------------------------------------------------------------------------------
pub const E_FAIL: HRESULT = fromCode(0x80004005);

//----------------------------------------------------------------------------------------------------------------------
pub const E_ACCESSDENIED: HRESULT = fromCode(0x80070005);

//----------------------------------------------------------------------------------------------------------------------
pub const CLASS_E_NOAGGREGATION: HRESULT = fromCode(0x80040110);

//----------------------------------------------------------------------------------------------------------------------
pub const CLASS_E_CLASSNOTAVAILABLE: HRESULT = fromCode(0x80040111);

//======================================================================================================================
// Status predicates
//======================================================================================================================
/// Equivalent to the Windows `SUCCEEDED(hr)` macro (`hr >= 0`).
pub inline fn succeeded(hr: HRESULT) bool {
    return hr >= 0;
}

//----------------------------------------------------------------------------------------------------------------------
/// Equivalent to the Windows `FAILED(hr)` macro (`hr < 0`).
pub inline fn failed(hr: HRESULT) bool {
    return hr < 0;
}

//======================================================================================================================
// Zig error mapping
//======================================================================================================================
/// Zig error set corresponding to standard COM failure `HRESULT` values.
pub const ComError = error{
    NoInterface,
    NullPointer,
    InvalidArg,
    OutOfMemory,
    NotImplemented,
    Fail,
    Unexpected,
    Abort,
    AccessDenied,
    InvalidHandle,
    ClassNoAggregation,
    ClassNotAvailable,
    ComFailure,
};

//----------------------------------------------------------------------------------------------------------------------
/// Convert a failing `HRESULT` into a `ComError`, or succeed on any non-negative `HRESULT` (`S_OK`, `S_FALSE`, etc.).
pub fn check(hr: HRESULT) ComError!void {
    if (succeeded(hr)) return;
    return switch (hr) {
        E_NOINTERFACE => error.NoInterface,
        E_POINTER => error.NullPointer,
        E_INVALIDARG => error.InvalidArg,
        E_OUTOFMEMORY => error.OutOfMemory,
        E_NOTIMPL => error.NotImplemented,
        E_FAIL => error.Fail,
        E_UNEXPECTED => error.Unexpected,
        E_ABORT => error.Abort,
        E_ACCESSDENIED => error.AccessDenied,
        E_HANDLE => error.InvalidHandle,
        CLASS_E_NOAGGREGATION => error.ClassNoAggregation,
        CLASS_E_CLASSNOTAVAILABLE => error.ClassNotAvailable,
        else => error.ComFailure,
    };
}

//----------------------------------------------------------------------------------------------------------------------
/// Map a Zig error back into a COM `HRESULT` for ABI boundary bridging.
///
/// Unrecognized custom Zig errors cleanly map to `E_FAIL`.
pub fn fromError(err: anyerror) HRESULT {
    return switch (err) {
        error.NoInterface => E_NOINTERFACE,
        error.NullPointer => E_POINTER,
        error.InvalidArg => E_INVALIDARG,
        error.OutOfMemory => E_OUTOFMEMORY,
        error.NotImplemented => E_NOTIMPL,
        error.Fail => E_FAIL,
        error.Unexpected => E_UNEXPECTED,
        error.Abort => E_ABORT,
        error.AccessDenied => E_ACCESSDENIED,
        error.InvalidHandle => E_HANDLE,
        error.ClassNoAggregation => CLASS_E_NOAGGREGATION,
        error.ClassNotAvailable => CLASS_E_CLASSNOTAVAILABLE,
        else => E_FAIL,
    };
}

//======================================================================================================================
// Tests
//======================================================================================================================
test "HRESULT predicates and ComError round-trip mapping" {
    try std.testing.expect(succeeded(S_OK));
    try std.testing.expect(succeeded(S_FALSE));
    try std.testing.expect(!failed(S_OK));
    try std.testing.expect(failed(E_NOINTERFACE));
    try std.testing.expect(failed(E_FAIL));

    try check(S_OK);
    try check(S_FALSE);

    try std.testing.expectError(error.NoInterface, check(E_NOINTERFACE));
    try std.testing.expectError(error.NullPointer, check(E_POINTER));
    try std.testing.expectError(error.InvalidArg, check(E_INVALIDARG));
    try std.testing.expectError(error.OutOfMemory, check(E_OUTOFMEMORY));
    try std.testing.expectError(error.NotImplemented, check(E_NOTIMPL));
    try std.testing.expectError(error.Fail, check(E_FAIL));
    try std.testing.expectError(error.Unexpected, check(E_UNEXPECTED));
    try std.testing.expectError(error.Abort, check(E_ABORT));
    try std.testing.expectError(error.AccessDenied, check(E_ACCESSDENIED));
    try std.testing.expectError(error.InvalidHandle, check(E_HANDLE));
    try std.testing.expectError(error.ComFailure, check(fromCode(0x80049999)));

    try std.testing.expectEqual(E_NOINTERFACE, fromError(error.NoInterface));
    try std.testing.expectEqual(E_INVALIDARG, fromError(error.InvalidArg));
    try std.testing.expectEqual(E_OUTOFMEMORY, fromError(error.OutOfMemory));
    try std.testing.expectEqual(E_FAIL, fromError(error.SomeCustomAppError));
}
