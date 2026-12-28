//! Hunks that do not apply, merged. Where a test says so, the text between
//! the hunk's ends is what `git merge-file -p -L ours -L base -L theirs`
//! (git 2.56.1) printed for the three pieces.

const std = @import("std");
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const parallax = @import("../parallax.zig");
const support = @import("support.zig");
const patch = parallax.patch;

const names = "--- a\n+++ b\n";
const three = names ++ "@@ -2,3 +2,3 @@\n two\n-three\n+THREE\n four\n";

fn expectMerged(base: []const u8, text: []const u8, options: patch.MergeOptions, want: []const u8, results: []const patch.MergeResult) !void {
    const gpa = std.testing.allocator;
    var p = try patch.parse(gpa, text, .{});
    defer p.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var slots: [4]patch.MergeResult = undefined;
    const conflicts = try patch.merge(gpa, &out.writer, base, p.files[0], options, slots[0..p.files[0].hunks.len]);
    try std.testing.expectEqualStrings(want, out.written());
    try expect.equal(results.len, p.files[0].hunks.len);
    var sum: u32 = 0;
    for (results, slots[0..results.len]) |w, got| {
        try expect.equal(w, got);
        if (got == .merged) sum += got.merged.conflicts;
    }
    try expect.equal(sum, conflicts);
}

/// `text` with every newline as a carriage return and a newline.
fn crlf(comptime text: []const u8) []const u8 {
    return comptime blk: {
        var out: []const u8 = "";
        for (text) |c| out = out ++ if (c == '\n') "\r\n" else &[_]u8{c};
        break :blk out;
    };
}

const conflicted = "one\ntwo\n<<<<<<< ours\n3\n=======\nTHREE\n>>>>>>> theirs\nfour\nfive\n";

test "a hunk whose line has another text becomes a conflict, as git merge-file writes it" {
    const at: patch.MergeResult = .{ .merged = .{ .at = 2, .len = 1, .conflicts = 1 } };
    try expectMerged("one\ntwo\n3\nfour\nfive\n", three, .{}, conflicted, &.{at});
    // `git merge-file --diff3`.
    try expectMerged(
        "one\ntwo\n3\nfour\nfive\n",
        three,
        .{ .style = .diff3 },
        "one\ntwo\n<<<<<<< ours\n3\n||||||| base\nthree\n=======\nTHREE\n>>>>>>> theirs\nfour\nfive\n",
        &.{at},
    );
    try expectMerged(
        "one\ntwo\n3\nfour\nfive\n",
        three,
        .{ .write = .{ .marker_size = 3, .labels = .{ .ours = "file", .theirs = "" } } },
        "one\ntwo\n<<< file\n3\n===\nTHREE\n>>>\nfour\nfive\n",
        &.{at},
    );
    // A side taken leaves no conflict.
    const taken: patch.MergeResult = .{ .merged = .{ .at = 2, .len = 1, .conflicts = 0 } };
    try expectMerged("one\ntwo\n3\nfour\n", three, .{ .write = .{ .resolve = .ours } }, "one\ntwo\n3\nfour\n", &.{taken});
    try expectMerged("one\ntwo\n3\nfour\n", three, .{ .write = .{ .resolve = .theirs } }, "one\ntwo\nTHREE\nfour\n", &.{taken});
    // Backwards, the patch brings what it took away.
    try expectMerged(
        "one\ntwo\n3\nfour\n",
        three,
        .{ .apply = .{ .reverse = true } },
        "one\ntwo\n<<<<<<< ours\n3\n=======\nthree\n>>>>>>> theirs\nfour\n",
        &.{at},
    );
    // The last line of the base has no newline: git ends it.
    try expectMerged(
        "one\ntwo\n3",
        names ++ "@@ -2,2 +2,2 @@\n two\n-three\n+THREE\n",
        .{},
        "one\ntwo\n<<<<<<< ours\n3\n=======\nTHREE\n>>>>>>> theirs\n",
        &.{at},
    );
}

test "a merge without a conflict takes what the hunk brings, and nothing where the text has it" {
    // Only the context differs, two lines off: `git merge-file` takes both.
    try expectMerged(
        "1\ntwo\nthree\nfour\nfive\n",
        names ++ "@@ -1,5 +1,5 @@\n one\n two\n-three\n+THREE\n four\n five\n",
        .{},
        "1\ntwo\nTHREE\nfour\nfive\n",
        &.{.{ .merged = .{ .at = 2, .len = 1, .conflicts = 0 } }},
    );
    try expectMerged(
        "one\ntwo\nTHREE\nfour\n",
        three,
        .{},
        "one\ntwo\nTHREE\nfour\n",
        &.{.{ .merged = .{ .at = 1, .len = 0, .conflicts = 0 } }},
    );
}

test "the hunks after a merged one apply, from where it was found" {
    try expectMerged(
        "x\nx\none\ntwo\n3\nfour\nfive\nsix\n",
        three ++ "@@ -6 +6 @@\n-six\n+SIX\n",
        .{},
        "x\nx\none\ntwo\n<<<<<<< ours\n3\n=======\nTHREE\n>>>>>>> theirs\nfour\nfive\nSIX\n",
        &.{
            .{ .merged = .{ .at = 4, .len = 1, .conflicts = 1 } },
            .{ .applied = .{ .at = 7, .offset = 2, .fuzz = 0 } },
        },
    );
}

test "a file that is there, one that changed before it is deleted, and lines with no place" {
    // Both printed by git merge-file with an empty base and an empty theirs.
    try expectMerged(
        "a\nb\n",
        "--- /dev/null\n+++ b\n@@ -0,0 +1,2 @@\n+a\n+c\n",
        .{},
        "a\n<<<<<<< ours\nb\n=======\nc\n>>>>>>> theirs\n",
        &.{.{ .merged = .{ .at = 1, .len = 1, .conflicts = 1 } }},
    );
    try expectMerged(
        "a\nB\n",
        "--- a\n+++ /dev/null\n@@ -1,2 +0,0 @@\n-a\n-b\n",
        .{},
        "<<<<<<< ours\na\nB\n=======\n>>>>>>> theirs\n",
        &.{.{ .merged = .{ .at = 0, .len = 2, .conflicts = 1 } }},
    );
    // The second hunk goes before the first, where the lines are written.
    try expectMerged(
        "a\nb\nc\n",
        names ++ "@@ -3,0 +4 @@\n+x\n@@ -1,0 +2 @@\n+y\n",
        .{},
        "a\nb\nc\nx\n<<<<<<< ours\n=======\ny\n>>>>>>> theirs\n",
        &.{
            .{ .applied = .{ .at = 3, .offset = 0, .fuzz = 0 } },
            .{ .merged = .{ .at = 3, .len = 0, .conflicts = 1 } },
        },
    );
}

test "a merge over a base of other line endings leaves the base's, markers too" {
    try expectMerged(
        comptime crlf("one\ntwo\n3\nfour\nfive\n"),
        three,
        .{ .apply = .{ .endings = .base } },
        comptime crlf(conflicted),
        &.{.{ .merged = .{ .at = 2, .len = 1, .conflicts = 1 } }},
    );
}

test "no hunk is looked for further than max_offset, and a wrong number of results is refused" {
    // The line is further on than the hunk may move, so the one where the
    // hunk was stated is what it is merged with.
    try expectMerged(
        "x\nx\nx\none\ntwo\n3\nfour\n",
        names ++ "@@ -2 +2 @@\n-two\n+TWO\n",
        .{ .apply = .{ .max_offset = 1 } },
        "x\n<<<<<<< ours\nx\n=======\nTWO\n>>>>>>> theirs\nx\none\ntwo\n3\nfour\n",
        &.{.{ .merged = .{ .at = 1, .len = 1, .conflicts = 1 } }},
    );
    const gpa = std.testing.allocator;
    var p = try patch.parse(gpa, three, .{});
    defer p.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var slots: [2]patch.MergeResult = undefined;
    try expect.failure(error.InvalidResults, patch.merge(gpa, &out.writer, "x\n", p.files[0], .{}, &slots));
    try expect.equal(@as(usize, 0), out.written().len);
    var small: [8]u8 = undefined;
    var full: std.Io.Writer = .fixed(&small);
    try expect.failure(error.WriteFailed, patch.merge(gpa, &full, "one\ntwo\n3\nfour\n", p.files[0], .{}, null));
}

/// A patch applied to the text it was made from gives the other one; over any
/// other text every hunk is in what is written, applied or merged, in order,
/// and the markers read back are as many as were counted.
fn mergedOne(_: void, case: *shakedown.Case) !void {
    const gen = shakedown.gen;
    const s = case.source;
    const gpa = std.testing.allocator;
    var a_buf: [256]u8 = undefined;
    var b_buf: [320]u8 = undefined;
    var c_buf: [320]u8 = undefined;
    const old = try support.drawText(case, &a_buf);
    const new = support.drawEdit(case, old, &b_buf);
    const same = gen.boolean(s);
    const base = if (same) old else support.drawEdit(case, old, &c_buf);
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try parallax.writeUnified(&text.writer, try d.lines(old, new, .{}), .{
        .hunks = .{ .context = gen.intRange(s, u32, 0, 3) },
        .files = .{ .old = "a", .new = "b" },
    }, .{});
    var p = try patch.parse(gpa, text.written(), .{});
    defer p.deinit();
    if (p.files.len == 0) return;
    const file = p.files[0];
    const results = try gpa.alloc(patch.MergeResult, file.hunks.len);
    defer gpa.free(results);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const conflicts = try patch.merge(gpa, &out.writer, base, file, .{
        .apply = .{
            .fuzz = gen.intRange(s, u8, 0, 2),
            .endings = if (gen.boolean(s) and !same) .base else .patch,
        },
        .style = gen.enumValue(s, parallax.merge.Style),
        .level = gen.enumValue(s, parallax.merge.Level),
    }, results);
    if (same) {
        try std.testing.expectEqualStrings(new, out.written());
        for (results) |r| try std.testing.expect(r == .applied);
    }
    var end: u32 = 0;
    const lines: u32 = @intCast(std.mem.count(u8, base, "\n") + @intFromBool(base.len != 0 and base[base.len - 1] != '\n'));
    for (results) |r| switch (r) {
        .applied => |a| try std.testing.expect(a.at <= lines),
        .merged => |m| {
            try std.testing.expect(m.at >= end and m.at + m.len <= lines);
            end = m.at + m.len;
        },
    };
    var found: u32 = 0;
    var parts = parallax.merge.parseMarkers(out.written(), .{});
    while (try parts.next()) |part| found += @intFromBool(part == .conflict);
    try expect.equal(conflicts, found);
}

test "a patch merges into any text, and its conflicts read back" {
    try shakedown.check(std.testing.allocator, {}, mergedOne, .{ .seed = 0x706d6572, .cases = 3000 });
}

fn mergeOnce(gpa: std.mem.Allocator, file: patch.File) !void {
    var buffer: [128]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try expect.equal(@as(u32, 1), try patch.merge(gpa, &out, "one\ntwo\n3\nfour\nfive\n", file, .{}, null));
    try std.testing.expectEqualStrings(conflicted, out.buffered());
}

test "a merge of a hunk gives back what it took when memory runs out" {
    const gpa = std.testing.allocator;
    var p = try patch.parse(gpa, three, .{});
    defer p.deinit();
    var fixed: shakedown.alloc.NoResize = .init(gpa);
    try std.testing.checkAllAllocationFailures(fixed.allocator(), mergeOnce, .{p.files[0]});
}
