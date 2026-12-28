//! File names as git writes them in a patch: bare, or between double quotes
//! when a byte of the name could be misread there (`quote_c_style` and
//! `unquote_c_style` in git's quote.c).

const std = @import("std");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const NameOptions = struct {
    /// Write a byte above 0x7f in octal, which makes the name a quoted one:
    /// git's `core.quotePath`, on there unless it is turned off.
    quote_high: bool = true,
};

/// The name on a name line, whose marker and newline are off `value`: what
/// comes before a tab, without a carriage return at the end.
pub fn onLine(value: []const u8) []const u8 {
    const name = value[0 .. std.mem.findScalar(u8, value, '\t') orelse value.len];
    return if (name.len != 0 and name[name.len - 1] == '\r') name[0 .. name.len - 1] else name;
}

/// How a byte stands between quotes: itself, a letter after a backslash, or
/// three octal digits after one.
const Form = union(enum) { itself, letter: u8, octal };

fn formOf(c: u8, options: NameOptions) Form {
    return switch (c) {
        0x07 => .{ .letter = 'a' },
        0x08 => .{ .letter = 'b' },
        '\t' => .{ .letter = 't' },
        '\n' => .{ .letter = 'n' },
        0x0b => .{ .letter = 'v' },
        0x0c => .{ .letter = 'f' },
        '\r' => .{ .letter = 'r' },
        '"', '\\' => .{ .letter = c },
        0x00...0x06, 0x0e...0x1f, 0x7f => .octal,
        0x80...0xff => if (options.quote_high) .octal else .itself,
        else => .itself,
    };
}

/// Write `name` as git writes one: as it is when nothing in it needs quoting,
/// between double quotes otherwise.
pub fn write(w: *Io.Writer, name: []const u8, options: NameOptions) Io.Writer.Error!void {
    for (name) |c| {
        if (formOf(c, options) != .itself) break;
    } else return w.writeAll(name);
    try w.writeByte('"');
    for (name) |c| switch (formOf(c, options)) {
        .itself => try w.writeByte(c),
        .letter => |letter| try w.writeAll(&.{ '\\', letter }),
        .octal => try w.writeAll(&.{ '\\', '0' + (c >> 6), '0' + ((c >> 3) & 7), '0' + (c & 7) }),
    };
    try w.writeByte('"');
}

/// What `read` read.
pub const Quoted = struct {
    /// The name without its quoting, the caller's to free.
    name: []u8,
    /// Bytes of the text the quoted name took, both quotes included.
    consumed: usize,
};

/// The quoted name at the start of `text`, or null when there is none: no
/// quote at the start or none at the end of the name, or an escape git
/// does not write.
pub fn read(gpa: Allocator, text: []const u8) Allocator.Error!?Quoted {
    const extent = measure(text) orelse return null;
    const name = try gpa.alloc(u8, extent.len);
    var at: usize = 1;
    for (name) |*c| c.* = decode(text, &at).?;
    return .{ .name = name, .consumed = extent.consumed };
}

/// Bytes the quoted name at the start of `text` takes, or null as `read`.
pub fn length(text: []const u8) ?usize {
    return (measure(text) orelse return null).consumed;
}

fn measure(text: []const u8) ?struct { len: usize, consumed: usize } {
    if (text.len == 0 or text[0] != '"') return null;
    var at: usize = 1;
    var len: usize = 0;
    while (at < text.len and text[at] != '"') : (len += 1) _ = decode(text, &at) orelse return null;
    if (at == text.len) return null;
    return .{ .len = len, .consumed = at + 1 };
}

/// The byte written at `at`, which moves past it.
fn decode(text: []const u8, at: *usize) ?u8 {
    const c = text[at.*];
    at.* += 1;
    if (c == '\n' or c == 0) return null;
    if (c != '\\') return c;
    if (at.* == text.len) return null;
    const escape = text[at.*];
    at.* += 1;
    switch (escape) {
        'a' => return 0x07,
        'b' => return 0x08,
        't' => return '\t',
        'n' => return '\n',
        'v' => return 0x0b,
        'f' => return 0x0c,
        'r' => return '\r',
        '"', '\\' => return escape,
        '0'...'3' => {
            if (text.len - at.* < 2) return null;
            const middle = text[at.*];
            const last = text[at.* + 1];
            if (middle < '0' or middle > '7' or last < '0' or last > '7') return null;
            at.* += 2;
            return ((escape - '0') << 6) | ((middle - '0') << 3) | (last - '0');
        },
        else => return null,
    }
}

fn expectWritten(name: []const u8, options: NameOptions, want: []const u8) !void {
    const gpa = std.testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try write(&out.writer, name, options);
    try std.testing.expectEqualStrings(want, out.written());
    const quoted = try read(gpa, want) orelse return std.testing.expectEqualStrings(name, want);
    defer gpa.free(quoted.name);
    try std.testing.expectEqualStrings(name, quoted.name);
    try expect.equal(want.len, quoted.consumed);
}

test "a name is quoted where git quotes it, and reads back" {
    try expectWritten("src/a b.zig", .{}, "src/a b.zig");
    try expectWritten("", .{}, "");
    // `git ls-files` in a repository with the file "caf\xc3\xa9" prints
    // "caf\303\251", and under core.quotePath=false the bytes themselves.
    try expectWritten("caf\xc3\xa9", .{}, "\"caf\\303\\251\"");
    try expectWritten("caf\xc3\xa9", .{ .quote_high = false }, "caf\xc3\xa9");
    try expectWritten("a\tb\"c\\d\x01\x7f\r\n", .{}, "\"a\\tb\\\"c\\\\d\\001\\177\\r\\n\"");
    for (0..256) |c| {
        const byte = [_]u8{@intCast(c)};
        var out: Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try write(&out.writer, &byte, .{});
        const quoted = try read(std.testing.allocator, out.written()) orelse {
            try std.testing.expectEqualStrings(&byte, out.written());
            continue;
        };
        defer std.testing.allocator.free(quoted.name);
        try std.testing.expectEqualStrings(&byte, quoted.name);
    }
}

test "a quoted name ends at its quote, and a malformed one is none" {
    const gpa = std.testing.allocator;
    const quoted = (try read(gpa, "\"a\\tb\" \"c\"")).?;
    defer gpa.free(quoted.name);
    try std.testing.expectEqualStrings("a\tb", quoted.name);
    try expect.equal(@as(usize, 6), quoted.consumed);
    for ([_][]const u8{ "", "a", "\"", "\"a", "\"\\", "\"\\q\"", "\"\\400\"", "\"\\38\"", "\"\\1", "\"\\12\"", "\"a\nb\"", "\"a\x00b\"" }) |text| {
        try std.testing.expect(try read(gpa, text) == null);
        try std.testing.expect(length(text) == null);
    }
}
