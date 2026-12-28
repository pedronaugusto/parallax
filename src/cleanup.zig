//! The cleanups of a token diff's script, decision for decision those of the
//! implementation whose output `testdata/cleanup-20241021/` holds, called the
//! reference here. The semantic cleanup drops an equality no longer than the
//! edits on both sides of it, slides each edit that sits between two
//! equalities to the best word or line boundary, and turns the tokens a
//! deletion ends with and the insertion after it starts with into an
//! equality between them. The efficiency cleanup drops an equality shorter
//! than the cost of the edits it keeps apart. Both measure in tokens, as
//! the reference's word and line modes do.
//!
//! The script is a list of runs, equal, deleted or inserted, each with its
//! length and where it starts on each side; the reference's text
//! operations become moves of those bounds, and its text comparisons
//! comparisons of token ids. Every pass is linear in the script: it rewrites
//! the runs in place, one index reading and one writing, and where the
//! reference goes back over what it has read, the sums it would find again
//! are kept beside each equality instead.

const std = @import("std");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const fit = @import("fit.zig");
const Stop = @import("stop.zig").Stop;
const Change = @import("change.zig").Change;

/// What `Differ.refine` does to the token script before it becomes spans.
pub const Cleanup = enum {
    /// The script as the diff gives it.
    none,
    /// Fewer, longer edits on word and line boundaries, for a reader.
    semantic,
    /// Fewer edits where an equality between them is shorter than
    /// `edit_cost`, for a machine.
    efficiency,
};

/// What a cleanup can fail with: memory, or the caller's task canceled.
pub const Error = Allocator.Error || std.Io.Cancelable;

/// `dropped` is an equality a pass has decided against, until `split` makes
/// it a deletion and an insertion.
const Kind = enum(u8) { equal, delete, insert, dropped };

/// One run of the script. `old` and `new` are where it starts on each
/// side; an equality covers `len` tokens of both, a deletion of the old
/// side and an insertion of the new.
const Op = struct { kind: Kind, len: u32, old: u32, new: u32 };

/// An equality still in play: its run, and the tokens changed between the
/// equality before it and it.
const Equality = struct { at: u32, inserted: u32, deleted: u32 };

pub const Buffers = struct {
    ops: std.ArrayList(Op) = .empty,
    /// The equalities still in play, in order.
    stack: std.ArrayList(Equality) = .empty,
    /// `commonOverlap`'s.
    borders: std.ArrayList(u32) = .empty,

    pub fn deinit(b: *Buffers, gpa: Allocator) void {
        b.ops.deinit(gpa);
        b.stack.deinit(gpa);
        b.borders.deinit(gpa);
        b.* = undefined;
    }

    /// Bytes held.
    pub fn capacity(b: *const Buffers) fit.Bytes {
        return fit.add(fit.add(fit.bytes(b.ops), fit.bytes(b.stack)), fit.bytes(b.borders));
    }
};

/// One side's tokens: their ids, and the bytes each covers, for the
/// boundary scores.
pub const Side = struct {
    ids: []const u32,
    text: []const u8,
    /// Where the tokens' text starts in `text`.
    from: u32,
    /// The end of each token in `text`.
    ends: []const u32,
    /// The start of each token, where the cut left bytes out between them;
    /// empty where each starts at the end of the one before.
    starts: []const u32 = &.{},

    /// Where token `i` starts in `text`.
    pub fn start(s: Side, i: usize) u32 {
        return if (s.starts.len != 0) s.starts[i] else s.endBefore(i);
    }

    /// Where the token before token `i` ends, and for none where the tokens
    /// start.
    pub fn endBefore(s: Side, i: usize) u32 {
        return if (i == 0) s.from else s.ends[i - 1];
    }

    fn bytes(s: Side, first: u32, len: u32) []const u8 {
        if (len == 0) return "";
        return s.text[s.start(first)..s.ends[first + len - 1]];
    }
};

/// Everything one cleanup reads.
pub const Input = struct {
    gpa: Allocator,
    buffers: *Buffers,
    old: Side,
    new: Side,
    /// For `.efficiency`: what one edit costs, in tokens.
    edit_cost: u32,
    /// The caller's flag, read before each pass: once it is raised the
    /// script stays as it came.
    stop: ?*const Stop = null,
    /// The caller's Io, asked before each pass whether the calling task is
    /// canceled.
    io: ?std.Io = null,
};

/// Clean up `changes`, a script over `in.old.ids` and `in.new.ids`, in
/// place.
pub fn run(in: Input, cleanup: Cleanup, changes: *std.ArrayList(Change)) Error!void {
    if (cleanup == .none) return;
    var s: Script = .{ .in = in, .ops = &in.buffers.ops };
    if (!try s.goOn()) return;
    try s.load(changes.items);
    const finished = switch (cleanup) {
        .none => unreachable, // unreachable: returned above
        .semantic => try s.semantic(),
        .efficiency => try s.efficiency(),
    };
    if (!finished) return;
    changes.clearRetainingCapacity();
    try s.store(changes, cleanup == .semantic);
}

const Script = struct {
    in: Input,
    ops: *std.ArrayList(Op),

    fn side(s: *const Script, kind: Kind) Side {
        return if (kind == .insert) s.in.new else s.in.old;
    }

    /// Where `op` starts on the side its tokens are read from.
    fn startOf(op: Op) u32 {
        return if (op.kind == .insert) op.new else op.old;
    }

    fn ids(s: *const Script, op: Op) []const u32 {
        return s.side(op.kind).ids[startOf(op)..][0..op.len];
    }

    fn bytes(s: *const Script, op: Op) []const u8 {
        return s.side(op.kind).bytes(startOf(op), op.len);
    }

    /// Whether to go on to the next pass: false once the caller's flag is
    /// raised.
    fn goOn(s: *const Script) std.Io.Cancelable!bool {
        if (s.in.io) |io| try io.checkCancel();
        const flag = s.in.stop orelse return true;
        return flag.load(.monotonic) == .no;
    }

    /// The script as runs: each change's deletion before its insertion,
    /// equalities between, as the reference's diffs come.
    fn load(s: *Script, changes: []const Change) Allocator.Error!void {
        const gpa = s.in.gpa;
        s.ops.clearRetainingCapacity();
        var old: u32 = 0;
        var new: u32 = 0;
        for (changes) |c| {
            if (c.old_start > old) try s.ops.append(gpa, .{ .kind = .equal, .len = c.old_start - old, .old = old, .new = new });
            if (c.old_len != 0) try s.ops.append(gpa, .{ .kind = .delete, .len = c.old_len, .old = c.old_start, .new = c.new_start });
            if (c.new_len != 0) try s.ops.append(gpa, .{ .kind = .insert, .len = c.new_len, .old = c.old_start + c.old_len, .new = c.new_start });
            old = c.old_start + c.old_len;
            new = c.new_start + c.new_len;
        }
        const n_old: u32 = @intCast(s.in.old.ids.len);
        if (n_old > old) try s.ops.append(gpa, .{ .kind = .equal, .len = n_old - old, .old = old, .new = new });
    }

    /// The runs as changes, empty runs dropped and edits that come to
    /// touch made one. With `overlaps`, the last step of the semantic
    /// cleanup on the way: where a deletion ends with what the insertion
    /// after it starts with, or the other way round, and that overlap is at
    /// least half of either, it becomes an equality.
    fn store(s: *const Script, out: *std.ArrayList(Change), overlaps: bool) Allocator.Error!void {
        const ops = s.ops.items;
        var changes: Changes = .{ .gpa = s.in.gpa, .out = out };
        var at: usize = 0;
        while (at < ops.len) : (at += 1) {
            const del = ops[at];
            if (!overlaps or at + 1 == ops.len or del.kind != .delete or ops[at + 1].kind != .insert) {
                try changes.add(del);
                continue;
            }
            at += 1;
            const ins = ops[at];
            const del_ids = s.ids(del);
            const ins_ids = s.ids(ins);
            const borders = &s.in.buffers.borders;
            const forward = try commonOverlap(s.in.gpa, borders, del_ids, ins_ids);
            const backward = try commonOverlap(s.in.gpa, borders, ins_ids, del_ids);
            if (forward >= backward and (2 * forward >= del.len or 2 * forward >= ins.len)) {
                try changes.add(.{ .kind = .delete, .len = del.len - forward, .old = del.old, .new = del.new });
                try changes.add(.{ .kind = .equal, .len = forward, .old = del.old + del.len - forward, .new = ins.new });
                try changes.add(.{ .kind = .insert, .len = ins.len - forward, .old = del.old + del.len, .new = ins.new + forward });
            } else if (forward < backward and (2 * backward >= del.len or 2 * backward >= ins.len)) {
                try changes.add(.{ .kind = .insert, .len = ins.len - backward, .old = del.old, .new = ins.new });
                try changes.add(.{ .kind = .equal, .len = backward, .old = del.old, .new = ins.new + ins.len - backward });
                try changes.add(.{ .kind = .delete, .len = del.len - backward, .old = del.old + backward, .new = ins.new + ins.len });
            } else {
                try changes.add(del);
                try changes.add(ins);
            }
        }
        try changes.close();
    }

    /// Runs, in order, gathered into changes.
    const Changes = struct {
        gpa: Allocator,
        out: *std.ArrayList(Change),
        open: ?Change = null,

        fn add(c: *Changes, op: Op) Allocator.Error!void {
            if (op.len == 0) return;
            if (op.kind == .equal) return c.close();
            var change = c.open orelse Change{ .old_start = op.old, .old_len = 0, .new_start = op.new, .new_len = 0 };
            if (op.kind == .delete) change.old_len += op.len else change.new_len += op.len;
            c.open = change;
        }

        fn close(c: *Changes) Allocator.Error!void {
            if (c.open) |change| try c.out.append(c.gpa, change);
            c.open = null;
        }
    };

    // ---- the merge pass ------------------------------------------------

    /// The merge pass: edits between two equalities gathered into one
    /// deletion and one insertion with what they share at either end moved
    /// into the equalities, neighbouring equalities joined, then any edit
    /// that ends or starts with the equality beside it shifted over it;
    /// again until no shift is left. False when the caller asked to stop.
    fn merge(s: *Script) Error!bool {
        while (true) {
            if (!try s.goOn()) return false;
            try s.gather();
            if (!s.shiftOver()) return true;
        }
    }

    fn gather(s: *Script) Allocator.Error!void {
        const gpa = s.in.gpa;
        // A dummy equality at the end closes the last run of edits, and one
        // before a script that starts with edits takes what those share at
        // their start.
        const leads = s.ops.items.len != 0 and s.ops.items[0].kind != .equal;
        if (leads) {
            const first = s.ops.items[0];
            try s.ops.insert(gpa, 0, .{ .kind = .equal, .len = 0, .old = first.old, .new = first.new });
        }
        try s.ops.append(gpa, .{ .kind = .equal, .len = 0, .old = @intCast(s.in.old.ids.len), .new = @intCast(s.in.new.ids.len) });
        const ops = s.ops.items;
        // The runs written so far. Each run of edits comes out as no more
        // runs than went in, so the writing never passes the reading.
        var out: usize = 0;
        // The run of edits being read: its runs, where it starts, and what
        // it deletes and inserts.
        var edits: usize = 0;
        var run_old: u32 = 0;
        var run_new: u32 = 0;
        var delete_len: u32 = 0;
        var insert_len: u32 = 0;
        for (0..ops.len) |at| {
            var op = ops[at];
            if (op.kind != .equal) {
                if (edits == 0) {
                    run_old = op.old;
                    run_new = op.new;
                }
                edits += 1;
                if (op.kind == .insert) insert_len += op.len else delete_len += op.len;
                continue;
            }
            if (edits == 0 and out != 0) {
                // Beside the equality before: one.
                ops[out - 1].len += op.len;
                continue;
            }
            if (edits == 1) {
                ops[out] = ops[at - 1];
                out += 1;
            } else if (edits > 1) {
                // What both start with goes to the equality before.
                const prefix = commonPrefix(s.in.new.ids[run_new..][0..insert_len], s.in.old.ids[run_old..][0..delete_len]);
                ops[out - 1].len += prefix;
                run_old += prefix;
                run_new += prefix;
                delete_len -= prefix;
                insert_len -= prefix;
                // What both end with goes to the equality after.
                const suffix = commonSuffix(s.in.new.ids[run_new..][0..insert_len], s.in.old.ids[run_old..][0..delete_len]);
                op.len += suffix;
                op.old -= suffix;
                op.new -= suffix;
                delete_len -= suffix;
                insert_len -= suffix;
                if (delete_len != 0) {
                    ops[out] = .{ .kind = .delete, .len = delete_len, .old = run_old, .new = run_new };
                    out += 1;
                }
                if (insert_len != 0) {
                    ops[out] = .{ .kind = .insert, .len = insert_len, .old = run_old + delete_len, .new = run_new };
                    out += 1;
                }
            }
            ops[out] = op;
            out += 1;
            edits = 0;
            delete_len = 0;
            insert_len = 0;
        }
        if (ops[out - 1].len == 0) out -= 1;
        s.ops.shrinkRetainingCapacity(out);
        if (leads and ops[0].len == 0) _ = s.ops.orderedRemove(0);
    }

    /// The second pass of the merge: an edit between two
    /// equalities that ends with the one before, or starts with the one
    /// after, moves over it, and the two equalities become one. True when
    /// one moved.
    fn shiftOver(s: *Script) bool {
        const ops = s.ops.items;
        if (ops.len < 3) return false;
        var changed = false;
        // The runs up to `at` are written, and `next` is the one after it.
        var at: usize = 1;
        var next: usize = 2;
        while (next < ops.len) {
            const before = ops[at - 1];
            const edit = ops[at];
            var after = ops[next];
            if (before.kind == .equal and after.kind == .equal) {
                const edit_ids = s.ids(edit);
                if (std.mem.endsWith(u32, edit_ids, s.ids(before))) {
                    // Over the equality before: the edit starts where it did.
                    ops[at - 1] = edit;
                    if (before.len != 0) {
                        ops[at - 1].old = before.old;
                        ops[at - 1].new = before.new;
                        after.len += before.len;
                        after.old -= before.len;
                        after.new -= before.len;
                    }
                    ops[at] = after;
                    next += 1;
                    changed = true;
                } else if (std.mem.startsWith(u32, edit_ids, s.ids(after))) {
                    // Over the equality after, which joins the one before.
                    ops[at - 1].len += after.len;
                    ops[at].old += after.len;
                    ops[at].new += after.len;
                    next += 1;
                    changed = true;
                }
            }
            if (next == ops.len) break;
            at += 1;
            ops[at] = ops[next];
            next += 1;
        }
        s.ops.shrinkRetainingCapacity(at + 1);
        return changed;
    }

    /// Turn the `count` equalities marked dropped into a deletion and an
    /// insertion of their tokens each, from the last run back, so that each
    /// is moved once.
    fn split(s: *Script, count: usize) Allocator.Error!void {
        var from = s.ops.items.len;
        try s.ops.resize(s.in.gpa, from + count);
        const ops = s.ops.items;
        var to = ops.len;
        while (from != to) {
            from -= 1;
            const op = ops[from];
            if (op.kind != .dropped) {
                to -= 1;
                ops[to] = op;
                continue;
            }
            to -= 2;
            ops[to] = .{ .kind = .delete, .len = op.len, .old = op.old, .new = op.new };
            ops[to + 1] = .{ .kind = .insert, .len = op.len, .old = op.old + op.len, .new = op.new };
        }
    }

    // ---- the semantic cleanup --------------------------------------------

    /// False when the caller asked to stop.
    fn semantic(s: *Script) Error!bool {
        const ops = s.ops.items;
        const stack = &s.in.buffers.stack;
        stack.clearRetainingCapacity();
        var dropped: usize = 0;
        // Tokens changed since the last equality in play.
        var inserted: u32 = 0;
        var deleted: u32 = 0;
        for (ops, 0..) |op, at| {
            if (op.kind == .equal) {
                try stack.append(s.in.gpa, .{ .at = @intCast(at), .inserted = inserted, .deleted = deleted });
                inserted = 0;
                deleted = 0;
                continue;
            }
            if (op.kind == .insert) inserted += op.len else deleted += op.len;
            // An equality no longer than the edits on both sides goes, and
            // then the one before has all of that after it and needs
            // another look.
            while (stack.last()) |equality| {
                const len = ops[equality.at].len;
                if (len == 0 or len > @max(equality.inserted, equality.deleted) or len > @max(inserted, deleted)) break;
                ops[equality.at].kind = .dropped;
                dropped += 1;
                inserted += equality.inserted + len;
                deleted += equality.deleted + len;
                _ = stack.pop();
            }
        }
        if (dropped != 0) {
            try s.split(dropped);
            if (!try s.merge()) return false;
        }
        if (!try s.goOn()) return false;
        s.lossless();
        return s.goOn();
    }

    /// The semantic cleanup's last pass over the runs, which changes no
    /// edit's length: each edit between two equalities slides, as far as the
    /// tokens allow, to the boundary that scores best, ties going right.
    fn lossless(s: *Script) void {
        const ops = s.ops.items;
        if (ops.len < 3) return;
        // The runs up to `at` are written, and `next` is the one after it.
        var at: usize = 1;
        var next: usize = 2;
        while (next < ops.len) {
            if (s.bestSlide(ops[at - 1], ops[at], ops[next])) |best| {
                // An equality the slide has used up goes. It never uses up
                // both: what one loses the other gains.
                if (best[0].len != 0) ops[at - 1] = best[0] else at -= 1;
                ops[at] = best[1];
                if (best[2].len == 0) {
                    next += 1;
                    continue;
                }
                ops[next] = best[2];
            }
            at += 1;
            ops[at] = ops[next];
            next += 1;
        }
        s.ops.shrinkRetainingCapacity(at + 1);
    }

    /// Where an edit between two equalities slides to, with the equalities
    /// as that leaves them; null where it stays or is not between two.
    fn bestSlide(s: *const Script, before: Op, between: Op, after: Op) ?[3]Op {
        if (before.kind != .equal or after.kind != .equal) return null;
        var eq1 = before;
        var edit = between;
        var eq2 = after;

        // As far left as it goes.
        const common = commonSuffix(s.ids(eq1), s.ids(edit));
        if (common != 0) {
            eq1.len -= common;
            edit.old -= common;
            edit.new -= common;
            eq2.old -= common;
            eq2.new -= common;
            eq2.len += common;
        }

        // Then right one token at a time, keeping the best boundary.
        var best = [3]Op{ eq1, edit, eq2 };
        var best_score = s.score(eq1, edit) + s.score(edit, eq2);
        while (edit.len != 0 and eq2.len != 0 and s.ids(edit)[0] == s.ids(eq2)[0]) {
            eq1.len += 1;
            edit.old += 1;
            edit.new += 1;
            eq2.old += 1;
            eq2.new += 1;
            eq2.len -= 1;
            const score_now = s.score(eq1, edit) + s.score(edit, eq2);
            // The >= puts whitespace at the end of an edit rather than
            // its start.
            if (score_now >= best_score) {
                best_score = score_now;
                best = .{ eq1, edit, eq2 };
            }
        }
        return if (best[0].len == before.len) null else best;
    }

    /// How good a boundary between `one` and `two` is, as the reference
    /// scores it, from 6 (an end) down to 0 (inside a word).
    fn score(s: *const Script, one: Op, two: Op) u32 {
        if (one.len == 0 or two.len == 0) return 6;
        const a = s.bytes(one);
        const b = s.bytes(two);
        const c1 = a[a.len - 1];
        const c2 = b[0];
        const other1 = !alphanumeric(c1);
        const other2 = !alphanumeric(c2);
        const space1 = other1 and isSpace(c1);
        const space2 = other2 and isSpace(c2);
        const break1 = space1 and (c1 == '\r' or c1 == '\n');
        const break2 = space2 and (c2 == '\r' or c2 == '\n');
        const blank1 = break1 and (std.mem.endsWith(u8, a, "\n\n") or std.mem.endsWith(u8, a, "\n\r\n"));
        const blank2 = break2 and blankLineStart(b);
        if (blank1 or blank2) return 5;
        if (break1 or break2) return 4;
        if (other1 and !space1 and space2) return 3;
        if (space1 or space2) return 2;
        if (other1 or other2) return 1;
        return 0;
    }

    // ---- the efficiency cleanup ------------------------------------------

    /// False when the caller asked to stop.
    fn efficiency(s: *Script) Error!bool {
        const ops = s.ops.items;
        const stack = &s.in.buffers.stack;
        stack.clearRetainingCapacity();
        const cost = s.in.edit_cost;
        var dropped: usize = 0;
        // Tokens changed since the last equality.
        var inserted: u32 = 0;
        var deleted: u32 = 0;
        for (ops, 0..) |op, at| {
            if (op.kind == .equal) {
                if (op.len < cost and (inserted != 0 or deleted != 0)) {
                    // A candidate.
                    try stack.append(s.in.gpa, .{ .at = @intCast(at), .inserted = inserted, .deleted = deleted });
                } else {
                    // Not one, and never to become one.
                    stack.clearRetainingCapacity();
                }
                inserted = 0;
                deleted = 0;
                continue;
            }
            if (op.kind == .insert) inserted += op.len else deleted += op.len;
            // A candidate goes with both an insertion and a deletion on
            // each side, or on one side when it is under half the cost.
            // Then the one before has both after it and needs another look.
            while (stack.last()) |equality| {
                const len = ops[equality.at].len;
                const both_before = equality.inserted != 0 and equality.deleted != 0;
                const both_after = inserted != 0 and deleted != 0;
                const short = @as(u64, len) * 2 < cost;
                if (len == 0 or !((both_before and both_after) or (short and (both_before or both_after)))) break;
                ops[equality.at].kind = .dropped;
                dropped += 1;
                inserted += equality.inserted + len;
                deleted += equality.deleted + len;
                // With both before it, nothing before can change.
                if (both_before) stack.clearRetainingCapacity() else _ = stack.pop();
            }
        }
        if (dropped == 0) return true;
        try s.split(dropped);
        return s.merge();
    }
};

fn commonPrefix(a: []const u32, b: []const u32) u32 {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    while (i < n and a[i] == b[i]) i += 1;
    return @intCast(i);
}

fn commonSuffix(a: []const u32, b: []const u32) u32 {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    while (i < n and a[a.len - 1 - i] == b[b.len - 1 - i]) i += 1;
    return @intCast(i);
}

/// The longest end of `a` that `b` starts with, found in one pass over each.
/// `borders` is scratch.
fn commonOverlap(gpa: Allocator, borders: *std.ArrayList(u32), a_whole: []const u32, b_whole: []const u32) Allocator.Error!u32 {
    const n = @min(a_whole.len, b_whole.len);
    if (n == 0) return 0;
    const a = a_whole[a_whole.len - n ..];
    const b = b_whole[0..n];
    // For each start of `b`, the longest shorter one that it ends with.
    try fit.resize(gpa, borders, n);
    const longest = borders.items;
    longest[0] = 0;
    var matched: u32 = 0;
    for (b[1..], longest[1..]) |id, *border| {
        while (matched != 0 and b[matched] != id) matched = longest[matched - 1];
        if (b[matched] == id) matched += 1;
        border.* = matched;
    }
    // How much of `b` each start of `a` ends with; all of `b` is matched
    // only by all of `a`, which is as long.
    matched = 0;
    for (a) |id| {
        while (matched != 0 and b[matched] != id) matched = longest[matched - 1];
        if (b[matched] == id) matched += 1;
    }
    return matched;
}

/// Python's `str.isalnum` for one byte; any byte of a multi-byte UTF-8
/// character counts, as letters there mostly are.
fn alphanumeric(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c >= 0x80;
}

/// Python's `str.isspace` for an ASCII byte.
fn isSpace(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', 0x0b, 0x0c, '\r', 0x1c, 0x1d, 0x1e, 0x1f => true,
        else => false,
    };
}

/// Whether `b` starts with two line ends: `^\r?\n\r?\n`.
fn blankLineStart(b: []const u8) bool {
    var i: usize = 0;
    if (i < b.len and b[i] == '\r') i += 1;
    if (i >= b.len or b[i] != '\n') return false;
    i += 1;
    if (i < b.len and b[i] == '\r') i += 1;
    return i < b.len and b[i] == '\n';
}

test "the overlap of one end with the other's start, as the reference finds it" {
    const ids = struct {
        fn of(comptime text: []const u8) [text.len]u32 {
            var out: [text.len]u32 = undefined;
            for (text, &out) |c, *o| o.* = c;
            return out;
        }
    };
    const gpa = std.testing.allocator;
    var borders: std.ArrayList(u32) = .empty;
    defer borders.deinit(gpa);
    try expect.equal(@as(u32, 0), try commonOverlap(gpa, &borders, &ids.of(""), &ids.of("abcd")));
    try expect.equal(@as(u32, 3), try commonOverlap(gpa, &borders, &ids.of("abc"), &ids.of("abcd")));
    try expect.equal(@as(u32, 0), try commonOverlap(gpa, &borders, &ids.of("123456"), &ids.of("abcd")));
    try expect.equal(@as(u32, 3), try commonOverlap(gpa, &borders, &ids.of("123456xxx"), &ids.of("xxxabcd")));
    try expect.equal(@as(u32, 4), try commonOverlap(gpa, &borders, &ids.of("yxxabxxab"), &ids.of("xxabxxxab")));
}
