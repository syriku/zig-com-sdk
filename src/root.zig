//! `zig-com-sdk`: Pure-Zig `comptime` COM & C-ABI metaprogramming infrastructure modeled after `windows-core`.
//!
//! Core capabilities:
//! - `com.Interface` / `com.VTable`: Compile-time IID parsing, single-inheritance VTable synthesis,
//!   and ABI-transparent interface handles with `iface.call("Method", args)` & `iface.call(.Method, args)`.
//! - `com.IUnknown`: Base COM interface with thread-safe reference counting and `QueryInterface`.
//! - `com.Implement`: Automatic multi-interface COM object wrapper with `@fieldParentPtr` slot thunks
//!   (0..32 args), strict COM identity (`IUnknown` -> slot 0), hierarchy `QueryInterface`,
//!   and HRESULT bridging for `ErrorSet!void`, `ErrorSet!HRESULT`, and `ErrorSet!T` with a trailing `*T` output.
//! - `com.assertImplements` / `com.implements`: Compile-time structural interface verification.
//! - `com.exportMethods` / `com.exportSymbol`: Batch C-ABI symbol generation via `@export`.

const std = @import("std");
pub const guid = @import("guid.zig");
pub const hresult = @import("hresult.zig");
pub const abi = @import("abi.zig");
pub const meta = @import("meta.zig");
pub const thunk = @import("thunk.zig");
pub const interface = @import("interface.zig");
pub const unknown = @import("unknown.zig");
pub const implement = @import("implement.zig");
pub const @"export" = @import("export.zig");

//----------------------------------------------------------------------------------------------------------------------
pub const GUID = guid.GUID;
pub const IUNKNOWN_IID = guid.IUNKNOWN_IID;

pub const HRESULT = hresult.HRESULT;
pub const ComError = hresult.ComError;
pub const fromCode = hresult.fromCode;
pub const toCode = hresult.toCode;
pub const succeeded = hresult.succeeded;
pub const failed = hresult.failed;
pub const check = hresult.check;
pub const fromError = hresult.fromError;

//======================================================================================================================
// Standard HRESULT constants
//======================================================================================================================
pub const S_OK = hresult.S_OK;
pub const S_FALSE = hresult.S_FALSE;
pub const E_UNEXPECTED = hresult.E_UNEXPECTED;
pub const E_NOTIMPL = hresult.E_NOTIMPL;
pub const E_OUTOFMEMORY = hresult.E_OUTOFMEMORY;
pub const E_INVALIDARG = hresult.E_INVALIDARG;
pub const E_NOINTERFACE = hresult.E_NOINTERFACE;
pub const E_POINTER = hresult.E_POINTER;
pub const E_HANDLE = hresult.E_HANDLE;
pub const E_ABORT = hresult.E_ABORT;
pub const E_FAIL = hresult.E_FAIL;
pub const E_ACCESSDENIED = hresult.E_ACCESSDENIED;
pub const CLASS_E_NOAGGREGATION = hresult.CLASS_E_NOAGGREGATION;
pub const CLASS_E_CLASSNOTAVAILABLE = hresult.CLASS_E_CLASSNOTAVAILABLE;

//======================================================================================================================
// Interface metadata and conformance checks
//======================================================================================================================
pub const MethodSpec = meta.MethodSpec;
pub const VTable = meta.VTable;
pub const isInterface = meta.isInterface;
pub const inheritsFrom = meta.inheritsFrom;
pub const implements = meta.implements;
pub const validateImplementation = meta.validateImplementation;
pub const assertImplements = meta.assertImplements;

//======================================================================================================================
// COM interfaces and object construction
//======================================================================================================================
pub const Interface = interface.Interface;
pub const defInterface = interface.defInterface;
pub const IUnknown = unknown.IUnknown;
pub const Implement = implement.Implement;

//======================================================================================================================
// C ABI symbol exports
//======================================================================================================================
pub const exportMethods = @"export".exportMethods;
pub const exportSymbol = @"export".exportSymbol;
pub const methodThunk = @"export".methodThunk;
pub const ExportAbiFnType = @"export".ExportAbiFnType;

//======================================================================================================================
// Tests
//======================================================================================================================
test {
    std.testing.refAllDecls(@This());
}
