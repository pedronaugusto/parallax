//! Cancellation: a diff or a merge given the caller's `Io` ends with
//! `error.Canceled` once its task is canceled, at the next work unit or
//! region, on the threaded backend and on the host's evented one; given an
//! `Io` and never canceled, it gives the script it gives without one.

const std = @import("std");
const expect = @import("shakedown").expect;
const shakedown = @import("shakedown");
const parallax = @import("../parallax.zig");
const reactor = @import("reactor");

/// Whether reactor, the evented `Io`, builds for this target: it and shuttle
/// under it build for 64-bit targets only. Elsewhere the threaded backend
/// alone runs.
const evented_builds = @import("builtin").target.ptrBitWidth() == 64;

/// The cancellation checks a call makes, and an event set at the first:
/// the call is under way.
const Checks = struct {
    count: std.atomic.Value(usize) = .init(0),
    started: std.Io.Event = .unset,

    fn checkCancel(userdata: ?*anyopaque) std.Io.Cancelable!void {
        const layer = Counted.of(userdata);
        if (layer.state.count.fetchAdd(1, .monotonic) == 0) layer.state.started.set(layer.base);
        return layer.base.checkCancel();
    }
};
const Counted = shakedown.Layer(Checks, .{ .checkCancel = Checks.checkCancel });

/// `lines` lines of four kinds in a seeded order. No line is unique and
/// every line is common, so patience and histogram fall back to Myers on
/// the whole, and a minimal Myers keeps every line: two of these at 100k
/// lines take seconds, at 2k lines a fraction of one.
fn fourKinds(gpa: std.mem.Allocator, lines: usize, seed: u64) ![]u8 {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    const text = try gpa.alloc(u8, 2 * lines);
    for (0..lines) |i| {
        text[2 * i] = 'a' + random.uintLessThan(u8, 4);
        text[2 * i + 1] = '\n';
    }
    return text;
}

const Inputs = struct {
    old: []u8,
    new: []u8,
    fn init(gpa: std.mem.Allocator, lines: usize) !Inputs {
        const old = try fourKinds(gpa, lines, 1);
        errdefer gpa.free(old);
        return .{ .old = old, .new = try fourKinds(gpa, lines, 2) };
    }
    fn deinit(in: Inputs, gpa: std.mem.Allocator) void {
        gpa.free(in.old);
        gpa.free(in.new);
    }
};

const Call = union(enum) { lines: parallax.Algorithm, merge };

/// The call, under `io`; the number of changes or of regions it gives.
fn run(d: *parallax.Differ, io: std.Io, in: Inputs, call: Call) parallax.Differ.Error!usize {
    switch (call) {
        .lines => |algorithm| {
            const diff = try d.lines(in.old, in.new, .{ .algorithm = algorithm, .minimal = true, .io = io });
            return diff.changes.len;
        },
        .merge => {
            const m = try d.merge(in.old, in.new, in.old[in.old.len / 2 ..], .{ .minimal = true, .io = io });
            return m.regions.len;
        },
    }
}

const calls = [_]Call{ .{ .lines = .myers }, .{ .lines = .patience }, .{ .lines = .histogram }, .merge };

fn cancelEach(io: std.Io) !void {
    const gpa = std.testing.allocator;
    const in: Inputs = try .init(gpa, 100_000);
    defer in.deinit(gpa);
    for (calls) |call| {
        var d: parallax.Differ = .init(gpa);
        defer d.deinit();
        var counted: Counted = .init(io, .{});
        var task = try counted.io().concurrent(run, .{ &d, counted.io(), in, call });
        try counted.state.started.wait(io);
        try expect.failure(error.Canceled, task.cancel(io));
    }
}

fn unchanged(io: std.Io) !void {
    const gpa = std.testing.allocator;
    const in: Inputs = try .init(gpa, 2_000);
    defer in.deinit(gpa);
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    for (calls) |call| {
        const expected = switch (call) {
            .lines => |algorithm| (try d.lines(in.old, in.new, .{ .algorithm = algorithm, .minimal = true })).changes.len,
            .merge => (try d.merge(in.old, in.new, in.old[in.old.len / 2 ..], .{ .minimal = true })).regions.len,
        };
        const expected_work = d.work;
        var counted: Counted = .init(io, .{});
        try expect.equal(expected, try run(&d, counted.io(), in, call));
        try expect.equal(expected_work, d.work);
        try std.testing.expect(counted.state.count.load(.monotonic) > 0);
    }
}

test "a diff or merge canceled while it runs ends with Canceled, on the threaded backend" {
    try cancelEach(std.testing.io);
}

/// reactor's runtime, the evented `Io`: kqueue on macOS and the BSDs,
/// io_uring on Linux. Null where the system has no evented backend.
fn evented(runtime: *reactor.Runtime) !?std.Io {
    runtime.init(std.testing.allocator, .{}) catch |err| switch (err) {
        error.BackendUnavailable => return null,
        else => |e| return e,
    };
    return runtime.io();
}

test "a diff or merge canceled while it runs ends with Canceled, on the evented backend" {
    if (comptime !evented_builds) return error.SkipZigTest;
    var runtime: reactor.Runtime = undefined;
    const io = try evented(&runtime) orelse return error.SkipZigTest;
    defer runtime.deinit();
    try cancelEach(io);
}

test "a diff or merge given an Io and never canceled gives the same script and work" {
    try unchanged(std.testing.io);
    if (comptime !evented_builds) return;
    var runtime: reactor.Runtime = undefined;
    const io = try evented(&runtime) orelse return;
    defer runtime.deinit();
    try unchanged(io);
}

/// Counts the cancellation checks a call makes, and at the `limit`th raises
/// `stop` where there is one, else cancels the call.
const Limit = struct {
    limit: usize = std.math.maxInt(usize),
    count: usize = 0,
    stop: ?*parallax.Stop = null,

    fn checkCancel(userdata: ?*anyopaque) std.Io.Cancelable!void {
        const layer = Limited.of(userdata);
        layer.state.count += 1;
        if (layer.state.count == layer.state.limit) {
            const stop = layer.state.stop orelse return error.Canceled;
            stop.store(.yes, .monotonic);
        }
        return layer.base.checkCancel();
    }
};
const Limited = shakedown.Layer(Limit, .{ .checkCancel = Limit.checkCancel });

test "a cleanup ends when its task is canceled, and at a raised flag leaves the script it was given" {
    const gpa = std.testing.allocator;
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const old = "one$two$three$four$five$six";
    const new = "one#two#three#four#five#six";
    const diff = try d.lines(old, new, .{});
    var plain: Limited = .init(std.testing.io, .{});
    const spans = try gpa.dupe(parallax.Span, (try d.refine(diff, diff.changes[0], .{ .io = plain.io() }, parallax.Tokens.words)).new);
    defer gpa.free(spans);
    for ([_]parallax.Cleanup{ .semantic, .efficiency }) |cleanup| {
        var options: parallax.RefineOptions = .{ .cleanup = cleanup };
        const cleaned = try d.refine(diff, diff.changes[0], options, parallax.Tokens.words);
        try std.testing.expect(cleaned.new.len < spans.len);
        // The token diff makes `plain.state.count` checks: the next are the
        // cleanup's, and there are two at the least.
        for (1..3) |n| {
            var canceled: Limited = .init(std.testing.io, .{ .limit = plain.state.count + n });
            options.io = canceled.io();
            try expect.failure(error.Canceled, d.refine(diff, diff.changes[0], options, parallax.Tokens.words));
            var flag: parallax.Stop = .init(.no);
            var stopped: Limited = .init(std.testing.io, .{ .limit = plain.state.count + n, .stop = &flag });
            options.io = stopped.io();
            options.stop = &flag;
            try expect.equalSlices(parallax.Span, spans, (try d.refine(diff, diff.changes[0], options, parallax.Tokens.words)).new);
            options.stop = null;
        }
    }
}

test "applying a patch asks before each search whether its task is canceled" {
    const gpa = std.testing.allocator;
    var p = try parallax.patch.parse(gpa, "--- a\n+++ b\n@@ -1 +1 @@\n-a\n+A\n@@ -2 +2 @@\n-b\n+B\n", .{});
    defer p.deinit();
    for ([_]usize{ 1, 2, 3 }) |limit| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var layer: Limited = .init(std.testing.io, .{ .limit = limit });
        const applied = parallax.patch.apply(gpa, &out.writer, "a\nb\n", p.files[0], .{ .io = layer.io() }, null);
        if (limit < 3) {
            try expect.failure(error.Canceled, applied);
        } else {
            try applied;
            try std.testing.expectEqualStrings("A\nB\n", out.written());
        }
    }
}

test "moved lines, rows and a word diff end when their task is canceled" {
    const gpa = std.testing.allocator;
    var canceled: Limited = .init(std.testing.io, .{ .limit = 1 });
    var moved: parallax.Moved = .init(gpa);
    defer moved.deinit();
    try moved.addLine(.old, "a\n");
    try moved.addLine(.new, "a\n");
    try expect.failure(error.Canceled, moved.find(.{ .io = canceled.io() }));
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    // Every word on both sides and none alike at an end, so Myers searches.
    const diff = try d.lines("a b c a\n", "b a a c\n", .{});
    canceled = .init(std.testing.io, .{ .limit = 1 });
    var it = d.rows(diff, diff.whole(), .{ .io = canceled.io() }, parallax.Tokens.words);
    try expect.failure(error.Canceled, it.next());
    canceled = .init(std.testing.io, .{ .limit = 1 });
    var discard: std.Io.Writer.Discarding = .init(&.{});
    try expect.failure(error.Canceled, parallax.writeWords(&discard.writer, &d, diff, .{ .io = canceled.io() }, parallax.Tokens.words, .{}));
}

test "a hunk being merged asks whether its task is canceled, in its searches and its merge" {
    const gpa = std.testing.allocator;
    var p = try parallax.patch.parse(gpa, "--- a\n+++ b\n@@ -1,3 +1,3 @@\n a\n-b\n+B\n c\n", .{});
    defer p.deinit();
    var limit: usize = 1;
    while (true) : (limit += 1) {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var layer: Limited = .init(std.testing.io, .{ .limit = limit });
        const merged = parallax.patch.merge(gpa, &out.writer, "a\n2\nc\n", p.files[0], .{ .apply = .{ .io = layer.io() } }, null);
        if (layer.state.count < limit) {
            try expect.equal(@as(u32, 1), try merged);
            break;
        }
        try expect.failure(error.Canceled, merged);
    }
    // One for the hunk as it stands, one for its line, its context before and
    // its context after.
    try std.testing.expect(limit > 4);
}
