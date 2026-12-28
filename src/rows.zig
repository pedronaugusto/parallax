//! Side by side: which old line stands beside which new one, and what differs
//! in the two. In a change the refinement decides: lines that share text are
//! paired, in order, so that the pairs share the most bytes of words; what
//! lies between two pairs is put beside each other in order, as GNU diff -y
//! puts the lines of any change.

const std = @import("std");
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const fit = @import("fit.zig");
const Change = @import("change.zig").Change;
const Diff = @import("script.zig").Diff;
const Hunk = @import("hunks.zig").Hunk;
const core = @import("core.zig");
const refine = @import("refine.zig");
const Span = refine.Span;
const isWord = @import("tokens.zig").isWord;

/// One row of a side-by-side view.
pub const Row = struct {
    /// The old line, from zero, and null where the new one stands alone.
    old: ?u32,
    /// The new line, and null where the old one stands alone.
    new: ?u32,
    /// The two lines are one the diff kept. Under a comparison that ignores
    /// something they may still read differently.
    same: bool,
    /// The spans of a changed line, in order, which cover it; empty for a
    /// line that was kept and for a side with no line. Text that went to a
    /// line this one does not stand beside is unchanged here too.
    old_spans: []const Span,
    new_spans: []const Span,
};

/// Two lines that share text: how much the best chain of pairs that ends in
/// this one shares.
const Cell = struct {
    old: u32,
    new: u32,
    /// Bytes of words, no more than the shorter side has bytes.
    shared: u32,
    /// The pair before this one in that chain, null for the first.
    before: ?u32,
    /// The pair up to this one whose chain shares the most.
    best: u32,
};

/// The iterator's scratch, kept by the `Differ`.
pub const Buffers = struct {
    cells: std.ArrayList(Cell) = .empty,
    pairs: std.ArrayList([2]u32) = .empty,

    pub fn deinit(b: *Buffers, gpa: Allocator) void {
        b.cells.deinit(gpa);
        b.pairs.deinit(gpa);
        b.* = undefined;
    }

    pub fn capacity(b: *const Buffers) fit.Bytes {
        return fit.add(fit.bytes(b.cells), fit.bytes(b.pairs));
    }
};

/// The rows of one hunk, for a cut of type `Cut`.
pub fn RowIterator(comptime Cut: type) type {
    return struct {
        /// Private: everything here.
        gpa: Allocator,
        core: *core.Buffers,
        refine_buffers: *refine.Buffers,
        buffers: *Buffers,
        diff: Diff,
        hunk: Hunk,
        options: refine.RefineOptions,
        cut: Cut,
        /// The next line of each side.
        old: u32,
        new: u32,
        /// The change the walk is in, or comes to next.
        index: usize = 0,
        inside: bool = false,
        /// The next of the change's pairs.
        pair: usize = 0,
        old_spans: []const Span = &.{},
        new_spans: []const Span = &.{},

        /// The next row, null after the last. Its spans are valid until the
        /// next call on the `Differ`, this one included. A change is refined
        /// when its first row is asked for.
        pub fn next(it: *@This()) refine.Error!?Row {
            const changes = it.hunk.changes;
            if (!it.inside) {
                const last = it.index == changes.len;
                const to_old = if (last) it.hunk.old_start + it.hunk.old_len else changes[it.index].old_start;
                const to_new = if (last) it.hunk.new_start + it.hunk.new_len else changes[it.index].new_start;
                if (it.old < to_old and it.new < to_new) {
                    defer {
                        it.old += 1;
                        it.new += 1;
                    }
                    return .{ .old = it.old, .new = it.new, .same = true, .old_spans = &.{}, .new_spans = &.{} };
                }
                if (last) return null;
                try it.enter(changes[it.index]);
            }
            const c = changes[it.index];
            const pairs = it.buffers.pairs.items;
            const to: [2]u32 = if (it.pair < pairs.len) pairs[it.pair] else .{ c.old_start + c.old_len, c.new_start + c.new_len };
            const paired = it.old == to[0] and it.new == to[1];
            if (paired) it.pair += 1;
            const old: ?u32 = if (paired or it.old < to[0]) it.old else null;
            const new: ?u32 = if (paired or it.new < to[1]) it.new else null;
            var row: Row = .{ .old = old, .new = new, .same = false, .old_spans = &.{}, .new_spans = &.{} };
            if (old != null) {
                row.old_spans = take(&it.old_spans, it.diff.old.ends[it.old]);
                it.old += 1;
            }
            if (new != null) {
                row.new_spans = take(&it.new_spans, it.diff.new.ends[it.new]);
                it.new += 1;
            }
            if (it.old == c.old_start + c.old_len and it.new == c.new_start + c.new_len) {
                it.inside = false;
                it.index += 1;
            }
            return row;
        }

        fn enter(it: *@This(), c: Change) refine.Error!void {
            const in: refine.Input = .{
                .gpa = it.gpa,
                .core = it.core,
                .buffers = it.refine_buffers,
                .old = .ofLines(it.diff.old, c.old_start, c.old_len),
                .new = .ofLines(it.diff.new, c.new_start, c.new_len),
                .options = it.options,
            };
            it.buffers.pairs.clearRetainingCapacity();
            const refined = if (c.old_len == 0 or c.new_len == 0) try refine.refine(in, it.cut) else both: {
                try refine.tokenDiff(in, it.cut);
                try pairLines(it.gpa, it.buffers, in, it.diff, c);
                break :both try refine.finish(in);
            };
            it.old = c.old_start;
            it.new = c.new_start;
            it.old_spans = refined.old;
            it.new_spans = refined.new;
            it.pair = 0;
            it.inside = true;
        }
    };
}

/// Where the rows of `hunk` start on each side. The lines before its first
/// change are counted back from it, so where a hunk holds more of them on one
/// side, above a change it leaves out, the rows start where both have a line.
pub fn begin(hunk: Hunk) [2]u32 {
    if (hunk.changes.len == 0) return .{ hunk.old_start, hunk.new_start };
    const first = hunk.changes[0];
    aegis.assert.invariant(first.old_start >= hunk.old_start, "a hunk holds its changes' old lines");
    aegis.assert.invariant(first.new_start >= hunk.new_start, "a hunk holds its changes' new lines");
    const lead = @min(first.old_start - hunk.old_start, first.new_start - hunk.new_start);
    return .{ first.old_start - lead, first.new_start - lead };
}

/// The spans at the start of `rest` that begin before `end`, taken off it.
fn take(rest: *[]const Span, end: u32) []const Span {
    const spans = rest.*;
    var n: usize = 0;
    while (n < spans.len and spans[n].start < end) n += 1;
    rest.* = spans[n..];
    return spans[0..n];
}

/// Pair the lines of `c` by the tokens the refinement kept. The kept tokens
/// come in order on both sides, so the pairs of lines they lie in do too, and
/// the pairs that may stand before one in a chain, those of earlier lines on
/// both sides, are the ones up to a place that only moves on.
fn pairLines(gpa: Allocator, b: *Buffers, in: refine.Input, diff: Diff, c: Change) Allocator.Error!void {
    try shareLines(gpa, b, in, diff, c);
    const cells = b.cells.items;
    if (cells.len == 0) return;
    var ahead: usize = 0;
    for (cells, 0..) |*cell, i| {
        while (ahead < i and cells[ahead].old < cell.old and cells[ahead].new < cell.new) ahead += 1;
        if (ahead != 0) {
            const best = cells[ahead - 1].best;
            cell.shared += cells[best].shared;
            cell.before = best;
        }
        cell.best = if (i != 0 and cells[cells[i - 1].best].shared >= cell.shared) cells[i - 1].best else @intCast(i); // safe: fewer cells than bytes of a text a u32 indexes
    }
    var at: ?u32 = cells[cells.len - 1].best;
    while (at) |i| : (at = cells[i].before) try b.pairs.append(gpa, .{ cells[i].old, cells[i].new });
    std.mem.reverse([2]u32, b.pairs.items);
}

/// A cell for every two lines of `c` that share a word, with how many bytes
/// of words they share.
fn shareLines(gpa: Allocator, b: *Buffers, in: refine.Input, diff: Diff, c: Change) Allocator.Error!void {
    b.cells.clearRetainingCapacity();
    const old = in.side(.old);
    const new = in.side(.new);
    const changes = in.buffers.changes.items;
    var line_old = c.old_start;
    var line_new = c.new_start;
    var i: usize = 0;
    var j: usize = 0;
    for (0..changes.len + 1) |k| {
        const stop = if (k < changes.len) changes[k].old_start else old.ids.len;
        while (i < stop) : ({
            i += 1;
            j += 1;
        }) {
            var shared: u32 = 0;
            for (old.text[old.start(i)..old.ends[i]]) |byte| shared += @intFromBool(isWord(byte));
            if (shared == 0) continue;
            while (diff.old.ends[line_old] < old.ends[i]) line_old += 1;
            while (diff.new.ends[line_new] < new.ends[j]) line_new += 1;
            const cells = b.cells.items;
            if (cells.len != 0 and cells[cells.len - 1].old == line_old and cells[cells.len - 1].new == line_new) {
                cells[cells.len - 1].shared += shared;
            } else {
                try b.cells.append(gpa, .{ .old = line_old, .new = line_new, .shared = shared, .before = null, .best = 0 });
            }
        }
        if (k < changes.len) {
            i = changes[k].old_start + changes[k].old_len;
            j = changes[k].new_start + changes[k].new_len;
        }
    }
}
