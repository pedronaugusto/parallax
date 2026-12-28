//! Moved lines, against how git coloured them (`testdata/git-2.56/`).

const std = @import("std");
const expect = @import("shakedown").expect;
const shakedown = @import("shakedown");
const parallax = @import("../parallax.zig");
const corpus = @import("corpus.zig");
const support = @import("support.zig");
const Moved = parallax.Moved;

const moved_corpus = @embedFile("moved.corpus");

/// `--color-moved-ws` as what counts as one line.
fn sameOf(name: []const u8) !Moved.Same {
    if (std.mem.eql(u8, name, "none")) return .{ .compare = .{} };
    if (std.mem.eql(u8, name, "at-eol")) return .{ .compare = .{ .whitespace = .{ .at_eol = true } } };
    if (std.mem.eql(u8, name, "change")) return .{ .compare = .{ .whitespace = .{ .change = true } } };
    if (std.mem.eql(u8, name, "all")) return .{ .compare = .{ .whitespace = .{ .all = true } } };
    if (std.mem.eql(u8, name, "indent")) return .{ .indentation = .{} };
    return error.UnknownFlag;
}

test "the lines git colours as moved are marked, over one file and two, in its modes" {
    const gpa = std.testing.allocator;
    const c = try corpus.Corpus.parse(moved_corpus);
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    var moved: Moved = .init(gpa);
    defer moved.deinit();
    var it = c.records();
    var count: usize = 0;
    while (it.next()) |r| : (count += 1) {
        errdefer std.debug.print("moved.corpus record {d}, flags {s}\n", .{ r.index, r.fields[0] });
        var flags = corpus.flags(r.fields[0]);
        const mode = flags.next().?;
        const same = try sameOf(flags.next().?);
        const context = try std.fmt.parseInt(u32, flags.next().?["-U".len..], 10);
        moved.clear();
        // The first diff is gone from `d` when the second is added.
        for ([_][2][]const u8{ .{ r.fields[1], r.fields[2] }, .{ r.fields[3], r.fields[4] } }) |pair| {
            try moved.addDiff(try d.lines(pair[0], pair[1], .{}), .{ .context = context }, .{});
        }
        const marks = try moved.find(.{ .same = same, .every_line = std.mem.eql(u8, mode, "plain") });
        const dims = std.mem.eql(u8, mode, "dimmed-zebra");
        try expect.equal(r.fields[5].len, marks.len);
        for (r.fields[5], marks) |want, mark| {
            const got: u8 = if (mark.counterpart == null)
                '.'
            else if (mark.dimmed and dims)
                (if (mark.alternative) 'D' else 'd')
            else if (mark.alternative) 'a' else 'm';
            try expect.equal(want, got);
        }
    }
    try expect.equal(@as(usize, 400), count);
}

const long = "abcdefghij klmnopqrst\n";

test "a mark says where the line went, and a block below twenty letters did not move" {
    const gpa = std.testing.allocator;
    var moved: Moved = .init(gpa);
    defer moved.deinit();
    try moved.addLine(.old, long);
    try moved.addLine(.old, "x\n");
    try moved.addBreak();
    try moved.addLine(.new, "x\n");
    try moved.addBreak();
    try moved.addLine(.new, long);
    // The last line of a text has no newline, and is the same line.
    try moved.addLine(.new, "x");
    const marks = try moved.find(.{});
    const want = [_]?u32{ 3, 4, null, 0, 1 };
    for (want, marks) |w, m| try expect.equal(w, m.counterpart);
    const every = try moved.find(.{ .every_line = true });
    for ([_]?u32{ 3, 4, 1, 0, 1 }, every) |w, m| try expect.equal(w, m.counterpart);
    moved.clear();
    try expect.equal(@as(usize, 0), (try moved.find(.{})).len);
}

test "lines are the same under a comparison, and a carriage return ends one" {
    const gpa = std.testing.allocator;
    var moved: Moved = .init(gpa);
    defer moved.deinit();
    try moved.addLine(.old, "ABCDEFGHIJ klmnopqrst\r\n");
    try moved.addLine(.new, "abcdefghij klmnopqrst");
    try expect.equal(@as(?u32, null), (try moved.find(.{}))[0].counterpart);
    const loose: parallax.Compare = .{ .ignore_case = true, .whitespace = .{ .cr_at_eol = true } };
    try expect.equal(@as(?u32, 1), (try moved.find(.{ .same = .{ .compare = loose } }))[0].counterpart);
}

test "a block indented by one tab moved, however wide the tab is" {
    const gpa = std.testing.allocator;
    var moved: Moved = .init(gpa);
    defer moved.deinit();
    try moved.addLine(.old, "a bcdefghijklmnopqrst\n");
    try moved.addLine(.old, "  uvwxyzabcdefghijklmno\n");
    try moved.addBreak();
    try moved.addLine(.new, "\ta bcdefghijklmnopqrst\n");
    try moved.addLine(.new, "\t  uvwxyzabcdefghijklmno\n");
    for ([_]u32{ 0, 1, 8, std.math.maxInt(u32) }) |width| {
        const marks = try moved.find(.{ .same = .{ .indentation = .{ .tab_width = width } } });
        for ([_]?u32{ 2, 3, 0, 1 }, marks) |w, m| try expect.equal(w, m.counterpart);
        for (marks) |m| try std.testing.expect(!m.alternative and m.dimmed);
    }
}

test "a cap and a stop flag end a search" {
    const gpa = std.testing.allocator;
    var moved: Moved = .init(gpa);
    defer moved.deinit();
    for (0..200) |_| try moved.addLine(.old, long);
    for (0..200) |_| try moved.addLine(.new, long);
    const all = try moved.find(.{});
    for (all) |m| try std.testing.expect(m.counterpart != null);
    // Few enough units that the first block is not done, and it holds what
    // was seen of it.
    const some = try moved.find(.{ .max_work = .fromRaw(1000) });
    try std.testing.expect(some[0].counterpart != null);
    try expect.equal(@as(?u32, null), some[399].counterpart);
    var stop: parallax.Stop = .init(.yes);
    for (try moved.find(.{ .stop = &stop })) |m| try expect.equal(@as(?u32, null), m.counterpart);
}

/// Every mark points at a line of the other kind that has one form with it,
/// whichever way it is looked at.
fn movedOne(_: void, case: *shakedown.Case) !void {
    const gen = shakedown.gen;
    const s = case.source;
    var a_buf: [256]u8 = undefined;
    var b_buf: [256]u8 = undefined;
    const old = try support.drawText(case, &a_buf);
    const new = try support.drawText(case, &b_buf);
    const gpa = std.testing.allocator;
    var moved: Moved = .init(gpa);
    defer moved.deinit();
    var texts: std.ArrayList([]const u8) = .empty;
    defer texts.deinit(gpa);
    var kinds: std.ArrayList(Moved.Kind) = .empty;
    defer kinds.deinit(gpa);
    for ([_][]const u8{ old, new }, [_]Moved.Kind{ .old, .new }) |text, kind| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            // Long enough that a line alone is a block, now and then.
            const body = if (gen.boolean(s)) line else long[0 .. long.len - 1];
            if (gen.weighted(s, &.{ 6, 1 }) == 1) try moved.addBreak();
            try moved.addLine(kind, body);
            try texts.append(gpa, body);
            try kinds.append(gpa, kind);
        }
    }
    const every = gen.boolean(s);
    const marks = try moved.find(.{ .every_line = every });
    try expect.equal(texts.items.len, marks.len);
    for (marks, 0..) |mark, i| {
        const at = mark.counterpart orelse {
            try std.testing.expect(!mark.alternative and !mark.dimmed);
            continue;
        };
        try std.testing.expect(kinds.items[at] != kinds.items[i]);
        try std.testing.expectEqualStrings(texts.items[i], texts.items[at]);
    }
}

test "every moved line has its counterpart" {
    try shakedown.check(std.testing.allocator, {}, movedOne, .{ .seed = 0x6d6f7665, .cases = 3000 });
}

fn findOnce(gpa: std.mem.Allocator, old: []const u8, new: []const u8) !void {
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    var moved: Moved = .init(gpa);
    defer moved.deinit();
    try moved.addDiff(try d.lines(old, new, .{}), .{}, .{});
    _ = try moved.find(.{ .same = .{ .indentation = .{} } });
}

test "a diff that memory ran out for is added whole the next time" {
    const gpa = std.testing.allocator;
    // More lines than the block, or they would be what moved.
    const kept = shakedown.corpus.repeat("kept\n", 150);
    const block = shakedown.corpus.repeat(long, 100);
    const old: []const u8 = block ++ kept;
    const new: []const u8 = kept ++ block;
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const diff = try d.lines(old, new, .{});
    var whole: Moved = .init(gpa);
    defer whole.deinit();
    try whole.addLine(.old, "before\n");
    try whole.addDiff(diff, .{}, .{});
    const want = try whole.find(.{});
    var failures: usize = 0;
    while (true) : (failures += 1) {
        // Every growth is an allocation, so one fails in the middle too.
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .resize_fail_index = 0 });
        var moved: Moved = .init(failing.allocator());
        defer moved.deinit();
        try moved.addLine(.old, "before\n");
        failing.fail_index = failing.alloc_index + failures;
        const added = moved.addDiff(diff, .{}, .{});
        failing.fail_index = std.math.maxInt(usize);
        if (added) |_| break else |_| try expect.failure(error.OutOfMemory, added);
        try moved.addDiff(diff, .{}, .{});
        const marks = try moved.find(.{});
        try expect.equal(want.len, marks.len);
        for (want, marks) |w, m| try expect.equal(w.counterpart, m.counterpart);
    }
    try std.testing.expect(failures > 3);
}

test "moved lines give back what they took when memory runs out" {
    const old: []const u8 = long ++ "kept\n";
    const new: []const u8 = "kept\n  " ++ long;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, findOnce, .{ old, new });
}
