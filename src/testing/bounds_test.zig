//! Determinism and bounds, with no clock involved: a warm workspace makes no
//! allocation, the adversarial workloads cost the work units recorded here
//! and give the scripts recorded here, every allocation failure is survived,
//! and the deep inputs diff on a 64 KiB stack.

const std = @import("std");
const expect = @import("shakedown").expect;
const shakedown = @import("shakedown");
const parallax = @import("../parallax.zig");
const gen = @import("gen");
const support = @import("support.zig");
const builtin = @import("builtin");

const Counts = struct { allocations: usize, resizes: usize, frees: usize };

fn counts(a: *const std.testing.FailingAllocator) Counts {
    return .{ .allocations = a.allocations, .resizes = a.resize_index, .frees = a.deallocations };
}

test "a warm Differ allocates nothing, for any algorithm or a merge" {
    const gpa = std.testing.allocator;
    const big = try gen.w2(gpa, 3000, 0.1);
    defer big.deinit(gpa);
    const small = try gen.w2(gpa, 500, 0.3);
    defer small.deinit(gpa);
    const triple = try gen.w7b(gpa, 1000);
    defer triple.deinit(gpa);
    var counting: std.testing.FailingAllocator = .init(gpa, .{});
    var d: parallax.Differ = .init(counting.allocator());
    defer d.deinit();
    for ([_]parallax.Algorithm{ .myers, .patience, .histogram }) |algorithm| {
        for ([_]parallax.Compare{ .{}, .{ .whitespace = .{ .change = true } } }) |compare| {
            const options: parallax.Options = .{ .algorithm = algorithm, .compare = compare };
            _ = try d.lines(big.old, big.new, options);
            const warm = counts(&counting);
            _ = try d.lines(big.old, big.new, options);
            _ = try d.lines(small.old, small.new, options);
            try expect.equal(warm, counts(&counting));
        }
    }
    for ([_]parallax.Tokens{ .words, .chars, .bytes, .spaced }) |tokens| {
        for ([_]parallax.Cleanup{ .none, .semantic, .efficiency }) |cleanup| {
            const diff = try d.lines(small.old, small.new, .{});
            for (diff.changes) |c| _ = try d.refine(diff, c, .{ .cleanup = cleanup }, tokens);
            const warm = counts(&counting);
            for (diff.changes) |c| _ = try d.refine(diff, c, .{ .cleanup = cleanup }, tokens);
            try expect.equal(warm, counts(&counting));
        }
    }
    for ([_]parallax.merge.Style{ .merge, .diff3, .zdiff3 }) |style| {
        const options: parallax.merge.Options = .{ .algorithm = .histogram, .style = style };
        _ = try d.merge(triple.base, triple.ours, triple.theirs, options);
        const warm = counts(&counting);
        _ = try d.merge(triple.base, triple.ours, triple.theirs, options);
        try expect.equal(warm, counts(&counting));
    }
    // The same merge over ids.
    var ids: [3][]parallax.ClassId = undefined;
    var classes: u32 = 0;
    for (&ids, [_][]const u8{ triple.base, triple.ours, triple.theirs }) |*side, text| {
        side.* = try lineIds(gpa, text, &classes);
    }
    defer for (ids) |side| gpa.free(side);
    for ([_]parallax.merge.Style{ .merge, .diff3, .zdiff3 }) |style| {
        const options: parallax.merge.SequenceOptions = .{ .algorithm = .histogram, .style = style, .classes = .fromRaw(classes) };
        _ = try d.mergeSequences(ids[0], ids[1], ids[2], options, .{});
        const warm = counts(&counting);
        _ = try d.mergeSequences(ids[0], ids[1], ids[2], options, .{});
        try expect.equal(warm, counts(&counting));
    }
}

/// Each line's id, the same line the same id across every call.
fn lineIds(gpa: std.mem.Allocator, text: []const u8, classes: *u32) ![]parallax.ClassId {
    var ids: std.ArrayList(parallax.ClassId) = .empty;
    errdefer ids.deinit(gpa);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (it.peek() == null and line.len == 0) break;
        const id: u32 = @truncate(std.hash.Wyhash.hash(0, line) % 4096);
        classes.* = @max(classes.*, id + 1);
        try ids.append(gpa, .fromRaw(id));
    }
    return ids.toOwnedSlice(gpa);
}

/// `count` lines, each its own number, with `text` in the place of line
/// `at`; `at == count` replaces none.
fn numbered(gpa: std.mem.Allocator, count: usize, at: usize, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (0..count) |i| {
        if (i == at) try out.appendSlice(gpa, text) else try out.print(gpa, "{d}\n", .{i});
    }
    return out.toOwnedSlice(gpa);
}

test "a merge interns the base's lines and, of each side, those from its first change to its last" {
    const gpa = std.testing.allocator;
    const base = try numbered(gpa, 1000, 1000, "");
    defer gpa.free(base);
    const ours = try numbered(gpa, 1000, 400, "ours\n");
    defer gpa.free(ours);
    const theirs = try numbered(gpa, 1000, 600, "theirs\n");
    defer gpa.free(theirs);
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const m = try d.merge(base, ours, theirs, .{});
    try expect.equal(@as(u64, 1002), d.table.interned);
    try expect.equal(@as(u32, 1002), d.table.classes);
    // Unchanged, ours, unchanged, theirs, unchanged.
    try expect.equal(@as(usize, 5), m.regions.len);
    try expect.equal(@as(u32, 0), m.conflicts);
}

test "a Myers diff of one added or one removed block counts no line and searches nothing" {
    const gpa = std.testing.allocator;
    const short = try numbered(gpa, 1000, 500, "");
    defer gpa.free(short);
    const long = try numbered(gpa, 1000, 500, "a\nb\na\n499\n");
    defer gpa.free(long);
    for ([_][2][]const u8{ .{ short, long }, .{ long, short } }) |pair| {
        var d: parallax.Differ = .init(gpa);
        defer d.deinit();
        const diff = try d.lines(pair[0], pair[1], .{});
        try expect.equal(@as(usize, 1), diff.changes.len);
        try support.expectApplies(diff);
        try expect.equal(@as(usize, 0), d.scratch.myers.counts.capacity);
        try expect.equal(@as(usize, 0), d.scratch.myers.kvd32.capacity);
    }
}

test "a merge where one side is the base interns and diffs nothing" {
    const gpa = std.testing.allocator;
    const base = try numbered(gpa, 1000, 1000, "");
    defer gpa.free(base);
    const edited = try numbered(gpa, 1000, 400, "edited\n");
    defer gpa.free(edited);
    const base_ids: []const parallax.ClassId = &.{ .fromRaw(0), .fromRaw(1), .fromRaw(2) };
    const edited_ids: []const parallax.ClassId = &.{ .fromRaw(0), .fromRaw(3), .fromRaw(2) };
    for ([_]parallax.merge.Region.Kind{ .ours, .theirs }) |kind| {
        var d: parallax.Differ = .init(gpa);
        defer d.deinit();
        const ours = kind == .ours;
        const m = try d.merge(base, if (ours) edited else base, if (ours) base else edited, .{});
        try expect.equal(@as(usize, 1), m.regions.len);
        try expect.equal(kind, m.regions[0].kind);
        try expect.equal(@as(usize, 0), d.table.slots.capacity);
        try expect.equal(@as(usize, 0), d.ids.capacity);
        const s = try d.mergeSequences(base_ids, if (ours) edited_ids else base_ids, if (ours) base_ids else edited_ids, .{ .classes = .fromRaw(4) }, .{});
        try expect.equal(@as(usize, 1), s.regions.len);
        try expect.equal(kind, s.regions[0].kind);
        // What any diff sizes first.
        try expect.equal(@as(usize, 0), d.scratch.flags_a.capacity);
    }
}

test "mergeAlloc allocates its text once, at its length" {
    const gpa = std.testing.allocator;
    var fixed: shakedown.alloc.NoResize = .init(gpa);
    const base = try numbered(gpa, 1000, 1000, "");
    defer gpa.free(base);
    const ours = try numbered(gpa, 1000, 400, "ours\n");
    defer gpa.free(ours);
    // A clean merge, then a conflict and its markers.
    for ([_]usize{ 600, 400 }) |at| {
        const theirs = try numbered(gpa, 1000, at, "theirs\n");
        defer gpa.free(theirs);
        var regions: std.testing.FailingAllocator = .init(fixed.allocator(), .{});
        var d: parallax.Differ = .init(regions.allocator());
        defer d.deinit();
        const m = try d.merge(base, ours, theirs, .{});
        var whole: std.testing.FailingAllocator = .init(fixed.allocator(), .{});
        var merged = try parallax.merge.mergeAlloc(whole.allocator(), base, ours, theirs, .{});
        defer merged.deinit();
        try expect.equal(@as(u32, @intFromBool(at == 400)), merged.conflicts);
        try expect.equal(regions.allocations + 1, whole.allocations);
        try expect.equal(regions.allocated_bytes + merged.bytes.len, whole.allocated_bytes);
        var written: std.Io.Writer.Allocating = .init(gpa);
        defer written.deinit();
        try parallax.merge.write(&written.writer, m, .{});
        try std.testing.expectEqualStrings(written.written(), merged.bytes);
    }
}

test "refining a change whose lines each keep a little reads its tokens a fixed number of times" {
    const gpa = std.testing.allocator;
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    for ([_]usize{ 2000, 4000 }) |rows| {
        var old: std.ArrayList(u8) = .empty;
        defer old.deinit(gpa);
        var new: std.ArrayList(u8) = .empty;
        defer new.deinit(gpa);
        // Every row keeps its key and changes its value.
        for (0..rows) |i| {
            try old.print(gpa, "k{d},a{d}\n", .{ i, i });
            try new.print(gpa, "k{d},b{d}\n", .{ i, i });
        }
        const diff = try d.lines(old.items, new.items, .{});
        try expect.equal(@as(usize, 1), diff.changes.len);
        const r = try d.refine(diff, diff.changes[0], .{}, parallax.Tokens.words);
        // A key and its comma, the value, the newline.
        for ([_][]const parallax.Span{ r.old, r.new }) |spans| {
            try expect.equal(3 * rows, spans.len);
            for (spans, 0..) |span, i| try expect.equal(i % 3 == 1, span.changed);
        }
        const tokens = 2 * 4 * rows;
        try std.testing.expect(d.scratch.histogram.reads < 128 * tokens);
    }
}

/// Finds no heading, counting the lines it is asked about.
const NoHeading = struct {
    asked: *usize,
    pub fn heading(c: NoHeading, _: []const u8) ?[]const u8 {
        c.asked.* += 1;
        return null;
    }
};

test "a whole-function hunk asks about each line once, however many changes it holds" {
    const gpa = std.testing.allocator;
    const old = try numbered(gpa, 1000, 1000, "");
    defer gpa.free(old);
    var new: std.ArrayList(u8) = .empty;
    defer new.deinit(gpa);
    // Every twentieth line edited.
    for (0..1000) |i| try new.print(gpa, "{s}{d}\n", .{ if (i % 20 == 10) "edited " else "", i });
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const diff = try d.lines(old, new.items, .{});
    try expect.equal(@as(usize, 50), diff.changes.len);
    var asked: usize = 0;
    const context: NoHeading = .{ .asked = &asked };
    var it = diff.hunks(.{ .function_context = true });
    const hunk = it.next(context).?;
    try expect.equal(@as(u32, 1000), hunk.old_len);
    try expect.equal(@as(usize, 50), hunk.changes.len);
    try std.testing.expect(it.next(context) == null);
    // Up from the first change, down from its end.
    try expect.equal(@as(usize, 1000), asked);
}

/// A patch of one hunk, with no context, on line 500 of `numbered`.
const one_line_patch = "--- a\n+++ b\n@@ -500 +500 @@\n-499\n+new\n";

test "apply writes the lines between two edits in one piece" {
    const gpa = std.testing.allocator;
    const base = try numbered(gpa, 1000, 1000, "");
    defer gpa.free(base);
    const patched = try numbered(gpa, 1000, 499, "new\n");
    defer gpa.free(patched);
    var p = try parallax.patch.parse(gpa, one_line_patch, .{});
    defer p.deinit();
    var counting: shakedown.CountingWriter = .init(&.{}, .{ .keep = gpa });
    defer counting.deinit();
    try parallax.patch.apply(gpa, &counting.writer, base, p.files[0], .{}, null);
    try std.testing.expectEqualStrings(patched, counting.written());
    // The lines before the edit, the added line, the lines after it.
    try expect.equal(@as(u64, 3), counting.drains);
}

test "apply holds no hash of the base's lines while every hunk is where it says" {
    var fixed: shakedown.alloc.NoResize = .init(std.testing.allocator);
    const gpa = std.testing.allocator;
    const base = try numbered(gpa, 10_000, 10_000, "");
    defer gpa.free(base);
    var p = try parallax.patch.parse(gpa, one_line_patch, .{});
    defer p.deinit();
    var splitting: std.testing.FailingAllocator = .init(fixed.allocator(), .{});
    var ends: std.ArrayList(u32) = .empty;
    defer ends.deinit(splitting.allocator());
    try parallax.lines.split(splitting.allocator(), &ends, base);
    var applying: std.testing.FailingAllocator = .init(fixed.allocator(), .{});
    var out: std.Io.Writer.Discarding = .init(&.{});
    try parallax.patch.apply(applying.allocator(), &out.writer, base, p.files[0], .{}, null);
    // Beyond the line ends, the hunk's own line: less than a byte per line
    // of the base.
    try std.testing.expect(applying.allocated_bytes - splitting.allocated_bytes < 10_000);
}

/// The script's numbers, little-endian, hashed: the same on every target.
fn scriptHash(changes: []const parallax.Change) u64 {
    var h: std.hash.Wyhash = .init(0);
    for (changes) |c| {
        for ([_]u32{ c.old_start, c.old_len, c.new_start, c.new_len }) |n| {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, n, .little);
            h.update(&b);
        }
    }
    return h.final();
}

const Guard = struct {
    name: []const u8,
    algorithm: parallax.Algorithm = .myers,
    minimal: bool = false,
    work: u64,
    changes: usize,
    hash: u64,
};

fn workload(gpa: std.mem.Allocator, name: []const u8) !gen.Pair {
    if (std.mem.eql(u8, name, "W1")) return gen.w1(gpa, 10_000);
    if (std.mem.eql(u8, name, "W2 10%")) return gen.w2(gpa, 10_000, 0.1);
    if (std.mem.eql(u8, name, "W2 50%")) return gen.w2(gpa, 10_000, 0.5);
    if (std.mem.eql(u8, name, "W3a")) return gen.w3a(gpa, 10_000);
    if (std.mem.eql(u8, name, "W3b")) return gen.w3b(gpa, 2_000);
    if (std.mem.eql(u8, name, "W3c")) return gen.w3c(gpa, 1_000);
    if (std.mem.eql(u8, name, "W3d")) return gen.w3d(gpa, 10_000);
    if (std.mem.eql(u8, name, "W3e")) return gen.w3e(gpa, 640 * 1024);
    if (std.mem.eql(u8, name, "W3f")) return gen.w3f(gpa, 100_000);
    unreachable;
}

/// The workloads at 1/100 scale. A change to an algorithm that moves one of
/// these numbers changes output or cost, and has to say why.
const guards = [_]Guard{
    .{ .name = "W1", .work = 0, .changes = 13, .hash = 0x9e8a3c98bee1b6d4 },
    .{ .name = "W2 10%", .work = 0, .changes = 956, .hash = 0x6ed0afab64039df9 },
    .{ .name = "W2 50%", .work = 0, .changes = 3334, .hash = 0xf604d66d7111afd0 },
    .{ .name = "W3a", .work = 0, .changes = 1, .hash = 0xd8ef771d08ba36be },
    .{ .name = "W3b", .work = 3477, .changes = 434, .hash = 0x7b101a1681a4ead8 },
    .{ .name = "W3b", .minimal = true, .work = 3722, .changes = 438, .hash = 0x9e082b1338b391d0 },
    .{ .name = "W3c", .work = 1279, .changes = 2, .hash = 0x9233d77aca153216 },
    .{ .name = "W3d", .work = 311, .changes = 111, .hash = 0xbe624f7249bfa74e },
    .{ .name = "W3d", .algorithm = .histogram, .work = 14, .changes = 111, .hash = 0xbe624f7249bfa74e },
    .{ .name = "W3d", .algorithm = .patience, .work = 46, .changes = 111, .hash = 0xbe624f7249bfa74e },
    .{ .name = "W3e", .work = 0, .changes = 1, .hash = 0x53739d1851fce549 },
    .{ .name = "W3f", .work = 0, .changes = 1, .hash = 0x239ac3de28561a3f },
};

test "the workloads cost the work units and give the scripts recorded for them" {
    const gpa = std.testing.allocator;
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    var failed = false;
    for (guards) |g| {
        const pair = try workload(gpa, g.name);
        defer pair.deinit(gpa);
        const diff = try d.lines(pair.old, pair.new, .{ .algorithm = g.algorithm, .minimal = g.minimal });
        const hash = scriptHash(diff.changes);
        if (d.work != g.work or diff.changes.len != g.changes or hash != g.hash) {
            std.debug.print(".{{ .name = \"{s}\", .algorithm = .{t}, .minimal = {}, .work = {d}, .changes = {d}, .hash = 0x{x} }},\n", .{ g.name, g.algorithm, g.minimal, d.work, diff.changes.len, hash });
            failed = true;
        }
    }
    try std.testing.expect(!failed);
}

fn deepDiffs(pairs: []const gen.Pair) !void {
    var d: parallax.Differ = .init(std.heap.page_allocator);
    defer d.deinit();
    for (pairs) |pair| {
        for ([_]parallax.Algorithm{ .myers, .patience, .histogram }) |algorithm| {
            for ([_]bool{ false, true }) |minimal| {
                _ = try d.lines(pair.old, pair.new, .{ .algorithm = algorithm, .minimal = minimal });
            }
        }
    }
}

test "the deep inputs diff on a 64 KiB stack" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var pairs: [3]gen.Pair = undefined;
    for (&pairs, [_][]const u8{ "W3b", "W3c", "W3d" }) |*p, name| p.* = try workload(gpa, name);
    defer for (pairs) |p| p.deinit(gpa);
    var result: anyerror!void = {};
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, struct {
        fn run(r: *anyerror!void, p: []const gen.Pair) void {
            r.* = deepDiffs(p);
        }
    }.run, .{ &result, &pairs });
    thread.join();
    try result;
}

fn diffAll(gpa: std.mem.Allocator, old: []const u8, new: []const u8) !void {
    var d = try parallax.diffLines(gpa, old, new, .{ .algorithm = .histogram });
    defer d.deinit();
    var e: parallax.Differ = .init(gpa);
    defer e.deinit();
    _ = try e.lines(old, new, .{ .algorithm = .patience, .compare = .{ .whitespace = .{ .all = true } } });
    _ = try e.lines(old, new, .{ .minimal = true });
}

fn refineAll(gpa: std.mem.Allocator, old: []const u8, new: []const u8) !void {
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const diff = try d.lines(old, new, .{});
    for (diff.changes) |c| _ = try d.refine(diff, c, .{}, parallax.Tokens.chars);
    for (diff.changes) |c| _ = try d.refine(diff, c, .{ .cleanup = .semantic }, parallax.Tokens.chars);
    for (diff.changes) |c| _ = try d.refine(diff, c, .{ .cleanup = .efficiency }, parallax.Tokens.words);
    _ = try d.tokens(old, new, .{}, parallax.Tokens.spaced);
}

fn mergeIds(gpa: std.mem.Allocator, base: []const parallax.ClassId, ours: []const parallax.ClassId, theirs: []const parallax.ClassId, classes: u32) !void {
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    _ = try d.mergeSequences(base, ours, theirs, .{ .classes = .fromRaw(classes), .style = .zdiff3 }, .{});
    _ = try d.mergeSequences(base, ours, theirs, .{ .classes = .fromRaw(classes), .algorithm = .histogram }, .{});
}

fn mergeAll(gpa: std.mem.Allocator, base: []const u8, ours: []const u8, theirs: []const u8) !void {
    var m = try parallax.merge.mergeAlloc(gpa, base, ours, theirs, .{ .merge = .{ .style = .zdiff3 } });
    defer m.deinit();
    var n = try parallax.merge.mergeAlloc(gpa, base, ours, theirs, .{ .merge = .{ .algorithm = .histogram } });
    defer n.deinit();
}

test "every allocation failure is survived without a leak" {
    var fixed: shakedown.alloc.NoResize = .init(std.testing.allocator);
    const gpa = fixed.allocator();
    const pair = try gen.w2(gpa, 120, 0.2);
    defer pair.deinit(gpa);
    try std.testing.checkAllAllocationFailures(gpa, diffAll, .{ pair.old, pair.new });
    try std.testing.checkAllAllocationFailures(gpa, refineAll, .{ pair.old, pair.new });
    const triple = try gen.w7b(gpa, 60);
    defer triple.deinit(gpa);
    try std.testing.checkAllAllocationFailures(gpa, mergeAll, .{ triple.base, triple.ours, triple.theirs });
    var ids: [3][]parallax.ClassId = undefined;
    var classes: u32 = 0;
    for (&ids, [_][]const u8{ triple.base, triple.ours, triple.theirs }) |*side, text| side.* = try lineIds(gpa, text, &classes);
    defer for (ids) |side| gpa.free(side);
    try std.testing.checkAllAllocationFailures(gpa, mergeIds, .{ ids[0], ids[1], ids[2], classes });
}

test "a Differ that ran out of memory gives the same script once it has some" {
    const gpa = std.testing.allocator;
    const pair = try gen.w2(gpa, 120, 0.2);
    defer pair.deinit(gpa);
    for ([_]parallax.Algorithm{ .myers, .patience, .histogram }) |algorithm| {
        var fresh = try parallax.diffLines(gpa, pair.old, pair.new, .{ .algorithm = algorithm });
        defer fresh.deinit();
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var fixed: shakedown.alloc.NoResize = .init(gpa);
            var failing: std.testing.FailingAllocator = .init(fixed.allocator(), .{ .fail_index = fail_index });
            var d: parallax.Differ = .init(failing.allocator());
            defer d.deinit();
            if (d.lines(pair.old, pair.new, .{ .algorithm = algorithm })) |_| {
                break;
            } else |err| if (err != error.OutOfMemory) return err;
            failing.fail_index = std.math.maxInt(usize);
            const again = try d.lines(pair.old, pair.new, .{ .algorithm = algorithm });
            try expect.equalSlices(parallax.Change, fresh.diff.changes, again.changes);
        }
        try std.testing.expect(fail_index > 3);
    }
}

test "a stop flag raised before a diff leaves no work and a script that applies" {
    const gpa = std.testing.allocator;
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const raised: parallax.Stop = .init(.yes);
    for ([_][]const u8{ "W3b", "W3c", "W3d" }) |name| {
        const pair = try workload(gpa, name);
        defer pair.deinit(gpa);
        for ([_]parallax.Algorithm{ .myers, .patience, .histogram }) |algorithm| {
            const diff = try d.lines(pair.old, pair.new, .{ .algorithm = algorithm, .stop = &raised });
            try expect.equal(@as(u64, 0), d.work);
            try support.expectApplies(diff);
        }
    }
    const triple = try gen.w7b(gpa, 1000);
    defer triple.deinit(gpa);
    const m = try d.merge(triple.base, triple.ours, triple.theirs, .{ .stop = &raised });
    var at: u32 = 0;
    for (m.regions) |r| {
        try expect.equal(at, r.ours.start);
        at += r.ours.len;
    }
    try expect.equal(m.ours.len(), at);
}

/// Raises its flag the first time patience asks about an anchor: a caller
/// stopping the diff while it runs.
const RaiseOnFirstAnchor = struct {
    flag: *parallax.Stop,
    pub fn anchor(r: RaiseOnFirstAnchor, _: u32) bool {
        r.flag.store(.yes, .monotonic);
        return false;
    }
};

test "a stop flag raised while a diff runs ends it early with a script that applies" {
    const gpa = std.testing.allocator;
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const pair = try gen.w2(gpa, 2000, 0.3);
    defer pair.deinit(gpa);
    // Lines interned once, so the sequence diff and its anchor callback see
    // the same ids.
    var classes: u32 = 0;
    const old = try lineIds(gpa, pair.old, &classes);
    defer gpa.free(old);
    const new = try lineIds(gpa, pair.new, &classes);
    defer gpa.free(new);
    const whole = try gpa.dupe(parallax.Change, try d.sequences(old, new, .{ .classes = .fromRaw(classes), .algorithm = .patience }, .{}));
    defer gpa.free(whole);
    var flag: parallax.Stop = .init(.no);
    const stopped = try d.sequences(old, new, .{
        .classes = .fromRaw(classes),
        .algorithm = .patience,
        .stop = &flag,
    }, RaiseOnFirstAnchor{ .flag = &flag });
    try std.testing.expect(flag.load(.monotonic) == .yes);
    // Coarser: fewer, larger changes, still a script from old to new.
    try std.testing.expect(stopped.len < whole.len);
    var at_old: u32 = 0;
    var at_new: u32 = 0;
    for (stopped) |c| {
        try expect.equalSlices(parallax.ClassId, old[at_old..c.old_start], new[at_new..c.new_start]);
        at_old = c.old_start + c.old_len;
        at_new = c.new_start + c.new_len;
    }
    try expect.equalSlices(parallax.ClassId, old[at_old..], new[at_new..]);
}

test "an input a u32 cannot index is refused" {
    if (@sizeOf(usize) < 8) return error.SkipZigTest;
    // A slice that claims 4 GiB is never read: the length alone is refused.
    const len: usize = if (@sizeOf(usize) >= 8) @as(usize, std.math.maxInt(u32)) + 1 else 0;
    const huge: []const u8 = @as([*]const u8, @ptrFromInt(0x1000))[0..len];
    var d: parallax.Differ = .init(std.testing.allocator);
    defer d.deinit();
    try expect.failure(error.InputTooLarge, d.lines(huge, "", .{}));
    try expect.failure(error.InputTooLarge, d.tokens("", huge, .{}, parallax.Tokens.words));
    // Each is one a u32 indexes, and the two together are not.
    try expect.failure(error.InputTooLarge, d.tokens(huge[0 .. len / 2], huge[0 .. len / 2], .{}, parallax.Tokens.words));
}

test "typed scratch retention keeps warm memory and releases it below the byte cap" {
    var fixed: shakedown.alloc.NoResize = .init(std.testing.allocator);
    var counting: std.testing.FailingAllocator = .init(fixed.allocator(), .{});
    var d: parallax.Differ = .init(counting.allocator());
    defer d.deinit();
    const pair = try gen.w2(std.testing.allocator, 150, 0.3);
    defer pair.deinit(std.testing.allocator);
    const diff = try d.lines(pair.old, pair.new, .{});
    for (diff.changes) |c| _ = try d.refine(diff, c, .{ .cleanup = .semantic }, parallax.Tokens.words);
    const warm = counts(&counting);
    d.shrink(.fromRaw(std.math.maxInt(usize)));
    try expect.equal(warm, counts(&counting));
    d.shrink(.fromRaw(0));
    try std.testing.expect(counting.deallocations > warm.frees);
    const released = counts(&counting);
    _ = try d.lines(pair.old, pair.new, .{});
    try std.testing.expect(counting.allocations > released.allocations);
}
