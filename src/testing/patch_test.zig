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

test "hunks out of order, or over one another, are refused one by one, and those that fit apply" {
    const gpa = std.testing.allocator;
    const base = "a\nb\nc\nd\ne\nf\ng\nh\n";
    const last = "@@ -8 +8 @@\n-h\n+H\n";
    inline for (.{
        // Changes a line above the hunk before it.
        .{ "@@ -6 +6 @@\n-f\n+F\n", "@@ -2 +2 @@\n-b\n+B\n", "a\nb\nc\nd\ne\nF\ng\nH\n" },
        // Adds lines there, which are not looked for.
        .{ "@@ -6 +6 @@\n-f\n+F\n", "@@ -2,0 +3 @@\n+x\n", "a\nb\nc\nd\ne\nF\ng\nH\n" },
        // Changes the same line.
        .{ "@@ -3 +3 @@\n-c\n+C\n", "@@ -3 +3 @@\n-c\n+X\n", "a\nb\nC\nd\ne\nf\ng\nH\n" },
        // Starts on the last line the hunk before it changed.
        .{ "@@ -2,2 +2,2 @@\n-b\n-c\n+B\n+C\n", "@@ -3,2 +3,2 @@\n-c\n-d\n+X\n+D\n", "a\nB\nC\nd\ne\nf\ng\nH\n" },
        // Held to the start of the file, where the first line has been changed and counts as its context.
        .{ "@@ -1 +1 @@\n-a\n+A\n", "@@ -1,4 +1,4 @@\n a\n-b\n+B\n c\n d\n", "A\nb\nc\nd\ne\nf\ng\nH\n" },
    }) |c| {
        var results: [3]parallax.patch.HunkResult = undefined;
        const out = try applyText(gpa, base, c[0] ++ c[1] ++ last, .{ .rejects = .skip }, &results);
        defer gpa.free(out);
        try std.testing.expectEqualStrings(c[2], out);
        try std.testing.expect(results[0] == .applied);
        try expect.equal(parallax.patch.HunkResult.rejected, results[1]);
        try expect.equal(parallax.patch.HunkResult{ .applied = .{ .at = 7, .offset = 0, .fuzz = 0 } }, results[2]);
        try expect.failure(error.HunkFailed, applyText(gpa, base, c[0] ++ c[1] ++ last, .{}, &results));
        try expect.equal(parallax.patch.HunkResult.rejected, results[1]);
    }
    // One that is found again further on is applied there, and one that only shares context with the hunk before it fits.
    inline for (.{
        .{ "a\nb\nc\na\n", "@@ -3 +3 @@\n-c\n+C\n@@ -1 +1 @@\n-a\n+A\n", "a\nb\nC\nA\n", 3 },
        .{ "a\nb\nc\nd\n", "@@ -1,3 +1,3 @@\n a\n-b\n+B\n c\n@@ -3,2 +3,2 @@\n c\n-d\n+D\n", "a\nB\nc\nD\n", 0 },
    }) |c| {
        var results: [2]parallax.patch.HunkResult = undefined;
        const out = try applyText(gpa, c[0], c[1], .{}, &results);
        defer gpa.free(out);
        try std.testing.expectEqualStrings(c[2], out);
        try expect.equal(@as(i64, c[3]), results[1].applied.offset);
    }
}

test "whatever the order of the hunks, what is written is the base with those that applied" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x6f72646572);
    const random = prng.random();
    const names = [_][]const u8{ "a\n", "b\n", "c\n" };
    var refused: usize = 0;
    var fitted: usize = 0;
    for (0..4000) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        var base_lines: [12][]const u8 = undefined;
        const n = random.intRangeAtMost(usize, 0, base_lines.len);
        for (base_lines[0..n]) |*line| line.* = names[random.uintLessThan(usize, names.len)];
        const base = try std.mem.concat(gpa, u8, base_lines[0..n]);
        defer gpa.free(base);

        // Hunks at any lines, in any order: most of what they look for is what the base has there.
        const reverse = random.boolean();
        var lines: [4][6]parallax.patch.Line = undefined;
        var hunks: [4]parallax.patch.Hunk = undefined;
        for (&hunks, &lines) |*h, *held| {
            const start = random.intRangeAtMost(u32, 0, 14);
            const count = random.intRangeAtMost(usize, 1, held.len);
            var old: u32 = 0;
            var new: u32 = 0;
            for (held[0..count]) |*line| {
                const kind = random.enumValue(parallax.patch.Line.Kind);
                const at = @max(start, 1) - 1 + if (reverse) new else old;
                const there = if (at < n and random.uintLessThan(u8, 10) != 0) base_lines[at] else names[random.uintLessThan(usize, names.len)];
                line.* = .{ .kind = kind, .text = there, .no_newline = false };
                if (kind != .added) old += 1;
                if (kind != .removed) new += 1;
            }
            h.* = .{ .old_start = start, .old_len = old, .new_start = start, .new_len = new, .heading = "", .lines = held[0..count] };
        }
        var results: [4]parallax.patch.HunkResult = undefined;
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        const file: parallax.patch.File = .{ .header = &.{}, .old_name = "a", .new_name = "a", .hunks = &hunks };
        try parallax.patch.apply(gpa, &out.writer, base, file, .{ .fuzz = random.uintLessThan(u8, 3), .reverse = reverse, .rejects = .skip }, &results);

        // Each hunk that applied, laid over the base where it says it went: never before a line another wrote.
        var want: std.ArrayList(u8) = .empty;
        defer want.deinit(gpa);
        var written: usize = 0;
        for (hunks, results) |h, result| {
            if (result == .rejected) {
                refused += 1;
                continue;
            }
            fitted += 1;
            var at: usize = result.applied.at;
            for (h.lines) |line| {
                const removed = line.kind == if (reverse) parallax.patch.Line.Kind.added else .removed;
                if (line.kind == .context) {
                    at += 1;
                    continue;
                }
                try std.testing.expect(at >= written);
                for (base_lines[written..at]) |kept| try want.appendSlice(gpa, kept);
                written = at;
                if (removed) {
                    at += 1;
                    written = at;
                } else try want.appendSlice(gpa, line.text);
            }
        }
        for (base_lines[@min(written, n)..n]) |kept| try want.appendSlice(gpa, kept);
        try std.testing.expectEqualStrings(want.items, out.written());
    }
    // Both happen often.
    try std.testing.expect(refused > 1000 and fitted > 1000);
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

fn expectApplied(base: []const u8, text: []const u8, options: parallax.patch.ApplyOptions, want: []const u8) !void {
    const gpa = std.testing.allocator;
    var p = try parallax.patch.parse(gpa, text, .{});
    defer p.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try parallax.patch.apply(gpa, &out.writer, base, p.files[0], options, null);
    try std.testing.expectEqualStrings(want, out.written());
}

/// `text` with every newline as a carriage return and a newline.
fn crlf(comptime text: []const u8) []const u8 {
    return comptime blk: {
        var out: []const u8 = "";
        for (text) |c| out = out ++ if (c == '\n') "\r\n" else &[_]u8{c};
        break :blk out;
    };
}

test "a patch applies over a base of other line endings, and leaves the base's" {
    const base = "one\ntwo\nthree\nfour";
    const names = "--- a/f\n+++ b/f\n@@ -1,4 +1,6 @@\n";
    const end = "\n\\ No newline at end of file\n";
    // What `git apply` leaves of the base with "\r\n" in it under a
    // .gitattributes of "* text eol=crlf", with git 2.56.1.
    const want = "zero\none\nTWO\n2\nthree\n4\n";
    const plain = names ++ "+zero\n one\n-two\n+TWO\n+2\n three\n-four" ++ end ++ "+4\n";
    const returned = names ++ "+zero\r\n one\r\n-two\r\n+TWO\r\n+2\r\n three\r\n-four" ++ end ++ "+4\r\n";
    try expectApplied(base, plain, .{}, want);
    try expectApplied(comptime crlf(base), returned, .{}, comptime crlf(want));
    for ([_][]const u8{ plain, returned }) |text| {
        try expectApplied(base, text, .{ .endings = .base }, want);
        try expectApplied(comptime crlf(base), text, .{ .endings = .base }, comptime crlf(want));
        // And back.
        try expectApplied(want, text, .{ .endings = .base, .reverse = true }, base);
        try expectApplied(comptime crlf(want), text, .{ .endings = .base, .reverse = true }, comptime crlf(base));
    }
    var out: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    var p = try parallax.patch.parse(std.testing.allocator, plain, .{});
    defer p.deinit();
    try expect.failure(error.HunkFailed, parallax.patch.apply(std.testing.allocator, &w, comptime crlf(base), p.files[0], .{}, null));
}

test "an added line ends as the base's line before it, and only its ending gives way" {
    const names = "--- a\n+++ b\n";
    // Each line of a base of both endings has its own.
    try expectApplied("a\r\nb\nc\r\n", names ++ "@@ -1,3 +1,6 @@\n a\n+x\n b\n+y\n+\n c\n", .{ .endings = .base }, "a\r\nx\r\nb\ny\n\nc\r\n");
    try expectApplied("a\r\n", names ++ "@@ -1 +1,3 @@\n+\n a\n+\n", .{ .endings = .base }, "\r\na\r\n\r\n");
    // Nothing to tell by: the patch's.
    try expectApplied("", names ++ "@@ -0,0 +1,2 @@\n+x\r\n+y\n", .{ .endings = .base }, "x\r\ny\n");
    // A line looked for further on, through the hashes.
    try expectApplied("0\r\n1\r\n2\r\na\r\n", names ++ "@@ -1 +1 @@\n-a\n+b\n", .{ .endings = .base }, "0\r\n1\r\n2\r\nb\r\n");
    // A carriage return elsewhere is text, and a last line without a newline
    // is not one with it.
    var out: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    for ([_][2][]const u8{ .{ "a", "@@ -1 +1 @@\n-a\n+b\n" }, .{ "a\r\r\n", "@@ -1 +1 @@\n-a\n+b\n" }, .{ "a\n", "@@ -1 +1 @@\n-a\n\\ No newline at end of file\n+b\n" } }) |case| {
        var text: [128]u8 = undefined;
        var p = try parallax.patch.parse(std.testing.allocator, try std.mem.print(&text, "{s}{s}", .{ names, case[1] }), .{});
        defer p.deinit();
        try expect.failure(error.HunkFailed, parallax.patch.apply(std.testing.allocator, &w, case[0], p.files[0], .{ .endings = .base }, null));
    }
}
