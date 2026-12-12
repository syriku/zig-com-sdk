//! Standard root COM interface `IUnknown` (`00000000-0000-0000-c000-000000000046`).

const std = @import("std");
const guid = @import("guid.zig");
const interface = @import("interface.zig");
const meta = @import("meta.zig");

//----------------------------------------------------------------------------------------------------------------------
/// Fundamental COM root interface providing object identity, dynamic interface discovery,
/// and intrusive reference-counted lifetime management.
///
/// Uses nullable pointer types at the raw ABI boundary for `QueryInterface` so null arguments
/// passed from external C/C++ callers cleanly return `E_POINTER` instead of triggering
/// undefined behavior or safety checks.
pub const IUnknown = interface.IUnknown;

//======================================================================================================================
// Tests
//======================================================================================================================
test "matching IID and VTable alone do not establish IUnknown inheritance" {
    const Lookalike = struct {
        pub const is_com_interface = true;

        pub const is_iunknown_derived = true;

        pub const IID = IUnknown.IID;

        pub const Parent = null;

        pub const VTable = IUnknown.VTable;

        pub const Raw = IUnknown.Raw;

        pub const methods = IUnknown.methods;
    };
    try std.testing.expect(!comptime meta.inheritsFrom(Lookalike, IUnknown));
}

//----------------------------------------------------------------------------------------------------------------------
test "IUnknown layout and metadata" {
    try std.testing.expect(IUnknown.IID.eql(guid.IUNKNOWN_IID));
    try std.testing.expect(IUnknown.is_iunknown_derived);
    try std.testing.expectEqual(@sizeOf(*anyopaque), @sizeOf(IUnknown));
    try std.testing.expectEqual(3 * @sizeOf(*const anyopaque), @sizeOf(IUnknown.VTable));
    try std.testing.expectEqual(0, @offsetOf(IUnknown.VTable, "QueryInterface"));
    try std.testing.expectEqual(
        @sizeOf(*const anyopaque),
        @offsetOf(IUnknown.VTable, "AddRef"),
    );
    try std.testing.expectEqual(
        2 * @sizeOf(*const anyopaque),
        @offsetOf(IUnknown.VTable, "Release"),
    );
    try std.testing.expectEqual(@as(usize, 3), IUnknown.methods.len);
    try std.testing.expectEqualStrings("QueryInterface", IUnknown.methods[0].name);
    try std.testing.expectEqualStrings("AddRef", IUnknown.methods[1].name);
    try std.testing.expectEqualStrings("Release", IUnknown.methods[2].name);
}
