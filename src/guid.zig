//! 128-bit COM GUID / IID / CLSID primitive matching the Windows ABI binary layout.

const std = @import("std");
const builtin = @import("builtin");

//======================================================================================================================
// GUID layout and IUnknown identifier
//======================================================================================================================
/// Canonical `IUnknown` Interface Identifier (`00000000-0000-0000-c000-000000000046`).
pub const IUNKNOWN_IID_STR = "00000000-0000-0000-c000-000000000046";

//----------------------------------------------------------------------------------------------------------------------
pub const GUID = extern struct {
    Data1: u32,

    Data2: u16,

    Data3: u16,

    Data4: [8]u8,

    pub const ParseError = error{
        InvalidLength,
        InvalidFormat,
        InvalidHexDigit,
    };

    /// All-zero GUID (`00000000-0000-0000-0000-000000000000`).
    pub const zero: GUID = .{
        .Data1 = 0,
        .Data2 = 0,
        .Data3 = 0,
        .Data4 = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
    };

    /// Construct a `GUID` directly from its four Windows SDK components.
    pub fn fromParts(d1: u32, d2: u16, d3: u16, d4: [8]u8) GUID {
        return .{
            .Data1 = d1,
            .Data2 = d2,
            .Data3 = d3,
            .Data4 = d4,
        };
    }

    /// Parse a GUID string at compile time, emitting a `@compileError` on malformed input.
    ///
    /// Accepts both `"xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"` and
    /// `"{xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx}"` (case-insensitive hex).
    pub fn parse(comptime str: []const u8) GUID {
        return comptime (tryParse(str) catch @compileError("Invalid GUID string literal: '" ++ str ++ "'"));
    }

    /// Parse a GUID string at compile time or runtime.
    ///
    /// Accepts `"xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"` (36 bytes) or
    /// `"{xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx}"` (38 bytes).
    pub fn tryParse(str: []const u8) ParseError!GUID {
        const core: []const u8 = if (str.len == 38) blk: {
            if (str[0] != '{' or str[37] != '}') return error.InvalidFormat;
            break :blk str[1..37];
        } else if (str.len == 36)
            str
        else
            return error.InvalidLength;

        if (core[8] != '-' or core[13] != '-' or core[18] != '-' or core[23] != '-') {
            return error.InvalidFormat;
        }

        const d1 = try parseHexInt(u32, core[0..8]);
        const d2 = try parseHexInt(u16, core[9..13]);
        const d3 = try parseHexInt(u16, core[14..18]);

        var d4: [8]u8 = undefined;
        d4[0] = try parseHexByte(core[19], core[20]);
        d4[1] = try parseHexByte(core[21], core[22]);
        d4[2] = try parseHexByte(core[24], core[25]);
        d4[3] = try parseHexByte(core[26], core[27]);
        d4[4] = try parseHexByte(core[28], core[29]);
        d4[5] = try parseHexByte(core[30], core[31]);
        d4[6] = try parseHexByte(core[32], core[33]);
        d4[7] = try parseHexByte(core[34], core[35]);

        return .{
            .Data1 = d1,
            .Data2 = d2,
            .Data3 = d3,
            .Data4 = d4,
        };
    }

    /// Return true when two GUIDs are identical across all 128 bits.
    pub fn eql(self: GUID, other: GUID) bool {
        return self.Data1 == other.Data1 and
            self.Data2 == other.Data2 and
            self.Data3 == other.Data3 and
            std.mem.eql(u8, &self.Data4, &other.Data4);
    }

    /// Format as canonical lowercase 36-character dashed string `"xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"`.
    pub fn formatBuf(self: GUID) [36]u8 {
        var out: [36]u8 = undefined;
        writeHexInt(u32, self.Data1, out[0..8]);
        out[8] = '-';
        writeHexInt(u16, self.Data2, out[9..13]);
        out[13] = '-';
        writeHexInt(u16, self.Data3, out[14..18]);
        out[18] = '-';
        writeHexByte(self.Data4[0], out[19..21]);
        writeHexByte(self.Data4[1], out[21..23]);
        out[23] = '-';
        writeHexByte(self.Data4[2], out[24..26]);
        writeHexByte(self.Data4[3], out[26..28]);
        writeHexByte(self.Data4[4], out[28..30]);
        writeHexByte(self.Data4[5], out[30..32]);
        writeHexByte(self.Data4[6], out[32..34]);
        writeHexByte(self.Data4[7], out[34..36]);
        return out;
    }

    /// Zig 0.17 `std.Io.Writer` formatter (`{f}`).
    pub fn format(self: GUID, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const buf = self.formatBuf();
        try writer.writeAll(&buf);
    }
};

//----------------------------------------------------------------------------------------------------------------------
pub const IUNKNOWN_IID: GUID = GUID.parse(IUNKNOWN_IID_STR);

//----------------------------------------------------------------------------------------------------------------------
comptime {
    std.debug.assert(@sizeOf(GUID) == 16);
    std.debug.assert(@alignOf(GUID) == 4);
}

//======================================================================================================================
// Hexadecimal parsing
//======================================================================================================================
fn hexNibble(c: u8) GUID.ParseError!u4 {
    return switch (c) {
        '0'...'9' => @intCast(c - '0'),
        'a'...'f' => @intCast(c - 'a' + 10),
        'A'...'F' => @intCast(c - 'A' + 10),
        else => error.InvalidHexDigit,
    };
}

//----------------------------------------------------------------------------------------------------------------------
fn parseHexByte(hi: u8, lo: u8) GUID.ParseError!u8 {
    const h: u8 = try hexNibble(hi);
    const l: u8 = try hexNibble(lo);
    return (h << 4) | l;
}

//----------------------------------------------------------------------------------------------------------------------
fn parseHexInt(comptime T: type, slice: []const u8) GUID.ParseError!T {
    var acc: T = 0;
    for (slice) |c| {
        const nib: T = try hexNibble(c);
        acc = (acc << 4) | nib;
    }
    return acc;
}

//======================================================================================================================
// Hexadecimal formatting
//======================================================================================================================
const hex_digits = "0123456789abcdef";

//----------------------------------------------------------------------------------------------------------------------
fn writeHexByte(byte: u8, out: *[2]u8) void {
    out[0] = hex_digits[byte >> 4];
    out[1] = hex_digits[byte & 0x0f];
}

//----------------------------------------------------------------------------------------------------------------------
fn writeHexInt(comptime T: type, value: T, out: []u8) void {
    var v = value;
    var i: usize = out.len;
    while (i > 0) {
        i -= 1;
        out[i] = hex_digits[@as(usize, @intCast(v & 0x0f))];
        v >>= 4;
    }
}

//======================================================================================================================
// Tests
//======================================================================================================================
test "GUID binary layout, parsing, equality, and formatting" {
    const g1 = GUID.parse("094d70d6-5202-44b8-abb8-43860da5aca2");
    const g2 = GUID.parse("{094D70D6-5202-44B8-ABB8-43860DA5ACA2}");
    try std.testing.expect(g1.eql(g2));
    try std.testing.expect(!g1.eql(GUID.zero));

    try std.testing.expectEqual(@as(u32, 0x094d70d6), g1.Data1);
    try std.testing.expectEqual(@as(u16, 0x5202), g1.Data2);
    try std.testing.expectEqual(@as(u16, 0x44b8), g1.Data3);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0xab, 0xb8, 0x43, 0x86, 0x0d, 0xa5, 0xac, 0xa2 },
        &g1.Data4,
    );

    // Verify exact Windows little-endian memory layout on little-endian targets
    if (builtin.cpu.arch.endian() == .little) {
        const expected_bytes = [_]u8{
            0xd6, 0x70, 0x4d, 0x09, // Data1 (LE)
            0x02, 0x52, // Data2 (LE)
            0xb8, 0x44, // Data3 (LE)
            0xab, 0xb8, 0x43, 0x86, 0x0d, 0xa5, 0xac, 0xa2, // Data4 (BE)
        };
        try std.testing.expectEqualSlices(u8, &expected_bytes, std.mem.asBytes(&g1));
    }

    // Formatting round-trip via `{f}`
    var formatted_buf: [64]u8 = undefined;
    const formatted = try std.fmt.bufPrint(&formatted_buf, "{f}", .{g2});
    try std.testing.expectEqualStrings("094d70d6-5202-44b8-abb8-43860da5aca2", formatted);

    // Invalid inputs
    try std.testing.expectError(
        error.InvalidLength,
        GUID.tryParse("094d70d6-5202-44b8-abb8"),
    );
    try std.testing.expectError(
        error.InvalidFormat,
        GUID.tryParse("{094d70d6-5202-44b8-abb8-43860da5aca2]"),
    );
    try std.testing.expectError(
        error.InvalidFormat,
        GUID.tryParse("094d70d6_5202-44b8-abb8-43860da5aca2"),
    );
    try std.testing.expectError(
        error.InvalidHexDigit,
        GUID.tryParse("094d70dg-5202-44b8-abb8-43860da5aca2"),
    );
}
