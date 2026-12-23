//! Patches: parse and apply against GNU patch's own results, captured once
//! as data (`testdata/gnu-patch-2.8/`), and the round trip through the
//! unified writer.

const std = @import("std");
const expect = @import("shakedown").expect;
const shakedown = @import("shakedown");
const parallax = @import("../parallax.zig");
const corpus = @import("corpus.zig");
const support = @import("support.zig");

const patch_corpus = @embedFile("patch.corpus");
const reversed_corpus = @embedFile("reversed.corpus");

/// The flags of a GNU patch run as apply options.
fn applyOptions(field: []const u8) !parallax.patch.ApplyOptions {
    var options: parallax.patch.ApplyOptions = .{ .rejects = .skip };
    var flags = corpus.flags(field);
    while (flags.next()) |flag| {
        if (std.mem.startsWith(u8, flag, "-F")) {
            options.fuzz = try std.fmt.parseInt(u8, flag[2..], 10);
        } else if (std.mem.eql(u8, flag, "-R")) {
            options.reverse = true;
        } else return error.UnknownFlag;
    }
    return options;
}

/// Each hunk's fate as GNU patch reported it, against `results`. True when
/// every hunk applied.
fn expectFates(fates: []const u8, results: []const parallax.patch.HunkResult) !bool {
    var all_applied = true;
    var lines = std.mem.splitScalar(u8, fates, '\n');
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        if (line.len == 0) break;
        var words = std.mem.splitScalar(u8, line, ' ');
        const number = try std.fmt.parseInt(usize, words.next().?, 10);
        try expect.equal(n + 1, number);
        const fate = words.next().?;
        if (std.mem.eql(u8, fate, "rejected")) {
            try expect.equal(parallax.patch.HunkResult.rejected, results[n]);
            all_applied = false;
            continue;
        }
        const fuzz = try std.fmt.parseInt(u8, words.next().?, 10);
        const offset = try std.fmt.parseInt(i64, words.next().?, 10);
        try expect.equal(fuzz, results[n].applied.fuzz);
        try expect.equal(offset, results[n].applied.offset);
    }
    try expect.equal(results.len, n);
    return all_applied;
}

test "apply does what GNU patch does: offsets, fuzz, reverse and rejects" {
    const gpa = std.testing.allocator;
    const c = try corpus.Corpus.parse(patch_corpus);
    try std.testing.expectEqualStrings("GNU patch 2.8", c.git_version);
    var it = c.records();
    var count: usize = 0;
    var fuzzed: usize = 0;
    var shifted: usize = 0;
    var rejected: usize = 0;
    while (it.next()) |r| : (count += 1) {
        errdefer std.debug.print("patch.corpus record {d}, flags {s}\n", .{ r.index, r.fields[0] });
        var p = try parallax.patch.parse(gpa, r.fields[2], .{});
        defer p.deinit();
        try expect.equal(@as(usize, 1), p.files.len);
        const file = p.files[0];
        const results = try gpa.alloc(parallax.patch.HunkResult, file.hunks.len);
        defer gpa.free(results);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try parallax.patch.apply(gpa, &out.writer, r.fields[1], file, try applyOptions(r.fields[0]), results);
        try std.testing.expectEqualStrings(r.fields[3], out.written());
        const all_applied = try expectFates(r.fields[5], results);
        try expect.equal(@as(u32, if (all_applied) 0 else 1), try std.fmt.parseInt(u32, r.fields[4], 10));
        for (results) |h| switch (h) {
            .rejected => rejected += 1,
            .applied => |a| {
                fuzzed += @intFromBool(a.fuzz != 0);
                shifted += @intFromBool(a.offset != 0);
            },
        };
    }
    try expect.equal(@as(usize, 488), count);
    // The corpus exercises what it is for.
    try std.testing.expect(fuzzed > 20 and shifted > 50 and rejected > 20);
}

test "a written patch parses and applies back, forwards and in reverse" {
    try shakedown.check(std.testing.allocator, {}, support.patchOne, .{ .seed = 0x726f756e, .cases = 1500 });
}

test "fuzz: parse takes any bytes, failing only with its own errors" {
    try shakedown.check(std.testing.allocator, {}, support.parseOne, .{ .seed = 0x70617273, .cases = 1 });
}

test "fuzz: a written patch round-trips" {
    try shakedown.check(std.testing.allocator, {}, support.patchOne, .{ .seed = 0x726f756e, .cases = 1 });
}

test "parse takes any bytes, on seeded inputs" {
    try shakedown.check(std.testing.allocator, {}, support.parseOne, .{ .seed = 0x70617273, .cases = 3000 });
}

/// Hunk-shaped bytes, and any bytes among them: a text scans or is refused
/// by name, and what scans reads back with the counts its header holds.
fn hunkOne(_: void, case: *shakedown.Case) !void {
    const gen = shakedown.gen;
    const s = case.source;
    const syntax = [_][]const u8{
        "@@ -1,2 +1,2 @@\n", "@@ -1 +1 @@\n", "@@ -0,0 +1 @@ h\n", "@@ -1,3 +1 @@\n", " a\n", "-b\n", "+c\n", " a\r\n", "\\ No newline at end of file\n", "\\ No\n", "\n", "@@", "*b\n",
    };
    const fragments = try gen.slice(s, []const u8, struct {
        fn draw(source: *shakedown.Source) []const u8 {
            return gen.oneOf(source, []const u8, &syntax);
        }
    }.draw, case.gpa, .{ .average = 12, .max_len = 64 });
    var buffer: [512]u8 = undefined;
    var len: usize = 0;
    for (fragments) |piece| {
        if (len + piece.len > buffer.len) break;
        @memcpy(buffer[len..][0..piece.len], piece);
        len += piece.len;
    }
    // And bytes of any kind after them.
    const tail = gen.intRange(s, usize, 0, @min(32, buffer.len - len));
    s.bytes(buffer[len..][0..tail]);
    len += tail;
    const text = buffer[0..len];
    const header_end = if (std.mem.findScalar(u8, text, '\n')) |nl| nl + 1 else text.len;
    inline for (.{ parallax.patch.Dialect.gnu, parallax.patch.Dialect.git }) |dialect| {
        for ([_]bool{ false, true }) |recounted| {
            const scanned = parallax.patch.scanHunk(text, .{ .dialect = dialect, .recount = recounted }) catch continue;
            try std.testing.expect(scanned.consumed <= text.len);
            var it: parallax.patch.HunkLines = .init(text[header_end..scanned.consumed], dialect);
            var old: u64 = 0;
            var new: u64 = 0;
            while (it.next()) |line| {
                if (line.kind != .added) old += 1;
                if (line.kind != .removed) new += 1;
            }
            try expect.equal(scanned.header.old_len, old);
            try expect.equal(scanned.header.new_len, new);
        }
    }
}

test "any text scans as a hunk or is refused by name, and what scans reads back" {
    try shakedown.check(std.testing.allocator, {}, hunkOne, .{});
}

test "a base shifted by inserted lines applies with that offset" {
    const gpa = std.testing.allocator;
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const old = "a\nb\nc\nd\ne\nf\ng\n";
    const new = "a\nb\nc\nD\ne\nf\ng\n";
    const diff = try d.lines(old, new, .{});
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try parallax.writeUnified(&text.writer, diff, .{ .files = .{ .old = "a/f", .new = "b/f" } }, .{});
    var p = try parallax.patch.parse(gpa, text.written(), .{});
    defer p.deinit();
    var results: [1]parallax.patch.HunkResult = undefined;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try parallax.patch.apply(gpa, &out.writer, "x\ny\nz\n" ++ old, p.files[0], .{}, &results);
    try std.testing.expectEqualStrings("x\ny\nz\n" ++ new, out.written());
    try expect.equal(@as(i64, 3), results[0].applied.offset);
    // Too far for a cap of two.
    out.clearRetainingCapacity();
    try expect.failure(error.HunkFailed, parallax.patch.apply(gpa, &out.writer, "x\ny\nz\n" ++ old, p.files[0], .{ .max_offset = 2 }, &results));
    try expect.equal(parallax.patch.HunkResult.rejected, results[0]);
}

fn applyMoved(gpa: std.mem.Allocator, file: parallax.patch.File) !void {
    var results: [2]parallax.patch.HunkResult = undefined;
    var buffer: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    const base = "x\na \nb \nc\nd\ne \nf\n";
    try parallax.patch.apply(gpa, &out, base, file, .{ .compare = .{ .whitespace = .{ .at_eol = true } } }, &results);
    try std.testing.expectEqualStrings("x\na \nB\nc\nd\nE\nf\n", out.buffered());
    for (results) |r| try expect.equal(@as(i64, 1), r.applied.offset);
}

test "a hunk after one that had to be looked for applies where it moved to, under a comparison too" {
    const gpa = std.testing.allocator;
    var p = try parallax.patch.parse(gpa, "--- a\n+++ b\n@@ -2 +2 @@\n-b\n+B\n@@ -5 +5 @@\n-e\n+E\n", .{});
    defer p.deinit();
    var fixed: shakedown.alloc.NoResize = .init(gpa);
    try std.testing.checkAllAllocationFailures(fixed.allocator(), applyMoved, .{p.files[0]});
}

/// `base` with the hunks of `text` applied, `text` a patch's lines after
/// its file names; `results` takes each hunk's fate.
fn applyText(gpa: std.mem.Allocator, base: []const u8, comptime text: []const u8, options: parallax.patch.ApplyOptions, results: []parallax.patch.HunkResult) ![]u8 {
    var p = try parallax.patch.parse(gpa, "--- a\n+++ b\n" ++ text, .{});
    defer p.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try parallax.patch.apply(gpa, &out.writer, base, p.files[0], options, results);
    return out.toOwnedSlice();
}

test "a hunk stated at any line a header can name reports where it went in the base" {
    const gpa = std.testing.allocator;
    var results: [2]parallax.patch.HunkResult = undefined;
    const Case = struct { base: []const u8, want: []const u8, at: u32, offset: i64 };
    // Found far before its stated line.
    {
        const out = try applyText(gpa, "a\n", "@@ -4294967295 +1 @@\n-a\n+b\n", .{}, results[0..1]);
        defer gpa.free(out);
        try std.testing.expectEqualStrings("b\n", out);
        try expect.equal(parallax.patch.HunkResult{ .applied = .{ .at = 0, .offset = -4294967294, .fuzz = 0 } }, results[0]);
    }
    // Lines added past the end are added at the end.
    inline for (.{ "@@ -100,0 +101 @@\n+x\n", "@@ -4294967295,0 +1 @@\n+x\n" }) |text| {
        for ([_]Case{
            .{ .base = "a\nb\nc\n", .want = "a\nb\nc\nx\n", .at = 3, .offset = 0 },
            .{ .base = "", .want = "x\n", .at = 0, .offset = 0 },
        }) |c| {
            const out = try applyText(gpa, c.base, text, .{}, results[0..1]);
            defer gpa.free(out);
            try std.testing.expectEqualStrings(c.want, out);
            try expect.equal(parallax.patch.HunkResult{ .applied = .{ .at = c.at, .offset = c.offset, .fuzz = 0 } }, results[0]);
        }
    }
    // The offset of the hunk before counts, past the end too.
    const out = try applyText(gpa, "x\ny\na\n", "@@ -1 +1 @@\n-a\n+b\n@@ -4294967295,0 +1 @@\n+z\n", .{}, &results);
    defer gpa.free(out);
    try std.testing.expectEqualStrings("x\ny\nb\nz\n", out);
    try expect.equal(parallax.patch.HunkResult{ .applied = .{ .at = 2, .offset = 2, .fuzz = 0 } }, results[0]);
    try expect.equal(parallax.patch.HunkResult{ .applied = .{ .at = 3, .offset = 2, .fuzz = 0 } }, results[1]);
}

test "max_offset holds for a hunk stated before the end of the one before it" {
    const gpa = std.testing.allocator;
    const text = "@@ -3 +3 @@\n-c\n+C\n@@ -1 +1 @@\n-d\n+D\n";
    var results: [2]parallax.patch.HunkResult = undefined;
    for ([_]u32{ 0, 2 }) |max_offset| {
        try expect.failure(error.HunkFailed, applyText(gpa, "a\nb\nc\nd\n", text, .{ .max_offset = max_offset }, &results));
        try expect.equal(parallax.patch.HunkResult.rejected, results[1]);
    }
    const out = try applyText(gpa, "a\nb\nc\nd\n", text, .{ .max_offset = 3 }, &results);
    defer gpa.free(out);
    try std.testing.expectEqualStrings("a\nb\nC\nD\n", out);
    try expect.equal(@as(i64, 3), results[1].applied.offset);
}

test "a reversed or already applied patch is noticed where GNU patch notices it" {
    const gpa = std.testing.allocator;
    const c = try corpus.Corpus.parse(reversed_corpus);
    try std.testing.expectEqualStrings("GNU patch 2.8", c.git_version);
    var it = c.records();
    var count: usize = 0;
    var detected: usize = 0;
    while (it.next()) |r| : (count += 1) {
        errdefer std.debug.print("reversed.corpus record {d}, flags {s}\n", .{ r.index, r.fields[0] });
        var options = try applyOptions(r.fields[0]);
        var p = try parallax.patch.parse(gpa, r.fields[2], .{});
        defer p.deinit();
        const file = p.files[0];
        const results = try gpa.alloc(parallax.patch.HunkResult, file.hunks.len);
        defer gpa.free(results);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var hint = false;
        options.reversed_hint = &hint;
        try parallax.patch.apply(gpa, &out.writer, r.fields[1], file, options, results);
        try expect.equal(std.mem.eql(u8, r.fields[6], "1"), hint);
        if (hint) {
            // GNU patch's -t: the other way round.
            detected += 1;
            options.reverse = !options.reverse;
            options.reversed_hint = null;
            out.clearRetainingCapacity();
            try parallax.patch.apply(gpa, &out.writer, r.fields[1], file, options, results);
        }
        try std.testing.expectEqualStrings(r.fields[3], out.written());
        const all = try expectFates(r.fields[5], results);
        try expect.equal(@as(u32, if (all) 0 else 1), try std.fmt.parseInt(u32, r.fields[4], 10));
    }
    try expect.equal(@as(usize, 400), count);
    try std.testing.expect(detected > 100);
}

test "a results slice that is not one slot per hunk is refused, not trusted" {
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const file: parallax.patch.File = .{ .header = &.{}, .old_name = "a", .new_name = "a", .hunks = &.{} };
    var slots: [1]parallax.patch.HunkResult = undefined;
    try expect.failure(error.InvalidResults, parallax.patch.apply(gpa, &out.writer, "x\n", file, .{}, &slots));
    try expect.equal(@as(usize, 0), out.written().len);
}
