//! Side-by-side rows: which lines stand beside each other, and the spans in
//! both.

const std = @import("std");
const expect = @import("shakedown").expect;
const shakedown = @import("shakedown");
const parallax = @import("../parallax.zig");
const support = @import("support.zig");
const Tokens = parallax.Tokens;

/// The rows of `it`, a line each: both numbers, "=" for a kept line, "|" for
/// two that changed, "<" and ">" for one alone.
fn expectRows(it: anytype, want: []const u8) !void {
    var buffer: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    while (try it.next()) |row| {
        if (row.old) |n| try w.print("{d}", .{n});
        try w.writeByte(if (row.same) '=' else if (row.new == null) '<' else if (row.old == null) '>' else '|');
        if (row.new) |n| try w.print("{d}", .{n});
        try w.writeByte('\n');
    }
    try std.testing.expectEqualStrings(want, w.buffered());
}

test "lines that share words stand beside each other, and the rest in order" {
    const gpa = std.testing.allocator;
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const old = "top\nlet a = first(x);\nlet b = second(y);\nend\n";
    const new = "top\n// a note\nlet a = first(z);\nreturn;\nlet b = second(w);\nend\n";
    const diff = try d.lines(old, new, .{});
    var it = d.rows(diff, diff.whole(), .{}, Tokens.words);
    try expectRows(&it, "0=0\n>1\n1|2\n>3\n2|4\n3=5\n");
    // Nothing shared: beside each other from the top, as GNU diff -y does.
    const apart = try d.lines("a\nb\nc\n", "x\ny\n", .{});
    var rows = d.rows(apart, apart.whole(), .{}, Tokens.words);
    try expectRows(&rows, "0|0\n1|1\n2<\n");
    // Two old lines made one: it stands beside the one it has more of.
    const joined = try d.lines("one\ntwo three four\n", "one two three four\n", .{});
    rows = d.rows(joined, joined.whole(), .{}, Tokens.words);
    try expectRows(&rows, "0<\n1|0\n");
}

test "a changed row has the spans of both its lines" {
    const gpa = std.testing.allocator;
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const old = "keep\nsum(a, b)\n";
    const new = "keep\nnew\nsum(a, c)\n";
    const diff = try d.lines(old, new, .{});
    var it = d.rows(diff, diff.whole(), .{}, Tokens.words);
    try expect.equal(@as(usize, 0), (try it.next()).?.new_spans.len);
    const added = (try it.next()).?;
    try expect.equal(@as(?u32, null), added.old);
    try expect.equal(@as(usize, 0), added.old_spans.len);
    try expect.equalSlices(parallax.Span, &.{.{ .start = 5, .len = 4, .changed = true }}, added.new_spans);
    const edited = (try it.next()).?;
    try expect.equalSlices(parallax.Span, &.{
        .{ .start = 5, .len = 7, .changed = false },
        .{ .start = 12, .len = 1, .changed = true },
        .{ .start = 13, .len = 2, .changed = false },
    }, edited.old_spans);
    try expect.equalSlices(parallax.Span, &.{
        .{ .start = 9, .len = 7, .changed = false },
        .{ .start = 16, .len = 1, .changed = true },
        .{ .start = 17, .len = 2, .changed = false },
    }, edited.new_spans);
    try std.testing.expect(try it.next() == null);
    try std.testing.expect(try it.next() == null);
}

test "a hunk's rows are its own lines, and an empty diff has none" {
    const gpa = std.testing.allocator;
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const diff = try d.lines("0\n1\n2\n3\n4\n5\n", "0\n1\n2\nX\n4\n5\n", .{});
    var hunks = diff.hunks(.{ .context = 1 });
    var it = d.rows(diff, hunks.next(.{}).?, .{}, Tokens.words);
    try expectRows(&it, "2=2\n3|3\n4=4\n");
    const empty = try d.lines("", "", .{});
    it = d.rows(empty, empty.whole(), .{}, Tokens.words);
    try expectRows(&it, "");
    const same = try d.lines("a\nb", "a\nb", .{});
    it = d.rows(same, same.whole(), .{}, Tokens.words);
    try expectRows(&it, "0=0\n1=1\n");
    // The hunk leaves out the blank line that came first, and so do its rows.
    const blank = try d.lines("a\nb\n", "\na\nc\n", .{});
    hunks = blank.hunks(.{ .context = 1, .ignore_blank_lines = true });
    it = d.rows(blank, hunks.next(.{}).?, .{}, Tokens.words);
    try expectRows(&it, "0=1\n1|2\n");
}

/// Every line of both sides is in one row, in order; kept lines read the same,
/// and a changed one is covered by its spans.
fn rowsOne(_: void, case: *shakedown.Case) !void {
    const gen = shakedown.gen;
    const s = case.source;
    var a_buf: [256]u8 = undefined;
    var b_buf: [320]u8 = undefined;
    const old = try support.drawText(case, &a_buf);
    const new = if (gen.weighted(s, &.{ 3, 1 }) == 1) try support.drawText(case, &b_buf) else support.drawEdit(case, old, &b_buf);
    var d: parallax.Differ = .init(std.testing.allocator);
    defer d.deinit();
    const diff = try d.lines(old, new, .{});
    const cut: Tokens = @fromBackingInt(@intCast(gen.intRange(s, usize, 0, 3)));
    const cleanup: parallax.Cleanup = @fromBackingInt(@intCast(gen.intRange(s, usize, 0, 2)));
    var it = d.rows(diff, diff.whole(), .{ .cleanup = cleanup }, cut);
    var at_old: u32 = 0;
    var at_new: u32 = 0;
    while (try it.next()) |row| {
        try std.testing.expect(row.old != null or row.new != null);
        if (row.same) try std.testing.expectEqualStrings(diff.old.get(row.old.?), diff.new.get(row.new.?));
        if (row.old) |n| {
            try expect.equal(at_old, n);
            at_old += 1;
            if (!row.same) try expectCovers(diff.old, n, row.old_spans);
        }
        if (row.new) |n| {
            try expect.equal(at_new, n);
            at_new += 1;
            if (!row.same) try expectCovers(diff.new, n, row.new_spans);
        }
    }
    try expect.equal(diff.old.len(), at_old);
    try expect.equal(diff.new.len(), at_new);
}

fn expectCovers(lines: parallax.Lines, n: u32, spans: []const parallax.Span) !void {
    var at = lines.start(n);
    for (spans) |span| {
        try expect.equal(at, span.start);
        at += span.len;
    }
    try expect.equal(lines.ends[n], at);
}

test "rows hold every line once and in order, and spans cover the changed ones" {
    try shakedown.check(std.testing.allocator, {}, rowsOne, .{ .seed = 0x726f7773, .cases = 3000 });
}

fn walk(d: *parallax.Differ, old: []const u8, new: []const u8) !void {
    const diff = try d.lines(old, new, .{});
    var it = d.rows(diff, diff.whole(), .{}, Tokens.words);
    while (try it.next()) |_| {}
}

fn walkOnce(gpa: std.mem.Allocator, old: []const u8, new: []const u8) !void {
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    try walk(&d, old, new);
}

test "rows give back what they took when memory runs out, and a warm walk takes none" {
    const old: []const u8 = "a b\nc d\ne f\n";
    const new: []const u8 = "a x\nq\nc y\ne z\n";
    try std.testing.checkAllAllocationFailures(std.testing.allocator, walkOnce, .{ old, new });
    var counting: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var d: parallax.Differ = .init(counting.allocator());
    defer d.deinit();
    try walk(&d, old, new);
    const warm = counting.alloc_index;
    try walk(&d, old, new);
    try expect.equal(warm, counting.alloc_index);
}
