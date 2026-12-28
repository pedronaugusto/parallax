//! Refinement: which bytes of two stretches of text differ. Each stretch, the
//! lines of one change or a whole text, is cut into tokens (`tokens.zig`), the
//! token sequences are diffed and slid like lines, and the token runs come
//! back as byte spans that never cross a line, and as changes of bytes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const fit = @import("fit.zig");
const compare_mod = @import("compare.zig");
const keyed = @import("keyed.zig");
const Compare = compare_mod.Compare;
const Lines = @import("lines.zig").Lines;
const change_mod = @import("change.zig");
const Change = change_mod.Change;
const Algorithm = change_mod.Algorithm;
const core = @import("core.zig");
/// What a refinement can fail with: memory, or the caller's task canceled.
pub const Error = core.Error;
const Interner = @import("interner.zig").Interner;
const cleanup_mod = @import("cleanup.zig");
const Side = cleanup_mod.Side;
const tokens_mod = @import("tokens.zig");

/// What refinement does to the token script before it becomes spans.
pub const Cleanup = cleanup_mod.Cleanup;

pub const RefineOptions = struct {
    /// `.histogram` hands what is left of a large change to `.myers` once it
    /// has read the change's tokens a fixed number of times over: it splits
    /// a change of many lines that each keep a little one line at a time,
    /// and would read the rest again for each.
    algorithm: Algorithm = .histogram,
    /// Tokens are equal when their comparison forms are.
    compare: Compare = .{},
    /// What is done to the token script before it becomes spans, measured
    /// in tokens.
    cleanup: Cleanup = .none,
    /// For `.efficiency`: what one edit costs, in tokens; an equality
    /// shorter than this between edits goes.
    edit_cost: u32 = 4,
    /// A flag the caller may raise, from another thread, to abandon the
    /// call. It is read once per work unit and once per histogram or
    /// patience region; from the first time it reads true, what is left is
    /// described as one deletion and one insertion, as when `max_work` runs
    /// out, so the call returns soon with a result that is correct but
    /// coarse. The caller that raised it knows to discard that result. A
    /// cleanup reads it before each of its passes, and once it is raised
    /// leaves the script as it is.
    stop: ?*const core.Stop = null,
    /// The caller's Io. When given, the call asks it once per work unit and
    /// once per histogram or patience region, and before each pass of a
    /// cleanup, whether the calling task is canceled, and returns
    /// `error.Canceled` if so: the call is abandoned, where `stop` still
    /// returns a result.
    io: ?std.Io = null,
};

/// Tokens histogram's regions read of any change before Myers takes the rest:
/// a change of a thousand tokens a side is histogram's to the end.
const histogram_reads: u64 = 1 << 20;
/// And for each token of the change.
const histogram_reads_per_token: u64 = 32;

/// Bytes `start .. start + len` of a side's text, changed or not.
// docs/design.md#numeric-boundaries; bounded token/line ends produce compact byte-only span views for iteration.
pub const Span = struct { start: u32, len: u32, changed: bool };

/// What differs between two stretches of text.
pub const Refined = struct {
    /// Spans covering each side's stretch, in order. No span crosses the end
    /// of a line. Bytes the cut left out are changed between two tokens of
    /// one edit, and unchanged elsewhere, whatever the other side has there.
    /// Where one side is empty the other is not cut: all of it is changed,
    /// what the cut would leave out too.
    old: []const Span,
    new: []const Span,
    /// The same as edits: each replaces `old_len` bytes from `old_start` of
    /// the old text by `new_len` bytes from `new_start` of the new, from an
    /// edit's first token to its last. Where one side has no token it stands
    /// at the end of the token before. Where one side is empty there is one
    /// edit, all of the other.
    changes: []const Change,
};

/// A token as its comparison form decides.
pub const TokenContext = struct {
    compare: Compare,
    /// What the tokens are hashed under once `compare.hash` has crowded the
    /// interner; null while it has not.
    key: ?keyed.Key = null,
    pub fn hash(c: TokenContext, token: []const u8) u64 {
        return if (c.key) |*key| keyed.hash(token, c.compare, key) else compare_mod.hash(token, c.compare);
    }
    pub fn eql(c: TokenContext, a: []const u8, b: []const u8) bool {
        return compare_mod.sameForm(a, b, c.compare);
    }
};

pub const Buffers = struct {
    /// The end offset of every token, per side.
    ends: [2]std.ArrayList(u32) = .{ .empty, .empty },
    /// The start offset of every token, for a side whose cut left bytes out.
    starts: [2]std.ArrayList(u32) = .{ .empty, .empty },
    ids: std.ArrayList(u32) = .empty,
    changes: std.ArrayList(Change) = .empty,
    spans: [2]std.ArrayList(Span) = .{ .empty, .empty },
    interner: ?Interner([]const u8, TokenContext) = null,
    cleanup: cleanup_mod.Buffers = .{},

    pub fn deinit(b: *Buffers, gpa: Allocator) void {
        for (&b.ends) |*e| e.deinit(gpa);
        for (&b.starts) |*e| e.deinit(gpa);
        b.ids.deinit(gpa);
        b.changes.deinit(gpa);
        for (&b.spans) |*s| s.deinit(gpa);
        if (b.interner) |*i| i.deinit();
        b.cleanup.deinit(gpa);
        b.* = undefined;
    }

    /// Bytes held.
    pub fn capacity(b: *const Buffers) fit.Bytes {
        var n: fit.Bytes = fit.add(fit.add(fit.bytes(b.ids), fit.bytes(b.changes)), b.cleanup.capacity());
        for (b.ends) |e| n = fit.add(n, fit.bytes(e));
        for (b.starts) |e| n = fit.add(n, fit.bytes(e));
        for (b.spans) |s| n = fit.add(n, fit.bytes(s));
        if (b.interner) |i| n = fit.add(n, fit.add(fit.bytes(i.items), fit.bytes(i.slots)));
        return n;
    }
};

/// Bytes `from .. to` of a side's text, the part of it that is refined.
pub const Stretch = struct {
    text: []const u8,
    from: u32,
    to: u32,

    /// Lines `first .. first + count`.
    pub fn ofLines(lines: Lines, first: u32, count: u32) Stretch {
        const from = lines.start(first);
        return .{ .text = lines.text, .from = from, .to = if (count == 0) from else lines.ends[first + count - 1] };
    }

    fn bytes(s: Stretch) []const u8 {
        return s.text[s.from..s.to];
    }
};

/// Everything one refinement reads.
pub const Input = struct {
    gpa: Allocator,
    core: *core.Buffers,
    buffers: *Buffers,
    old: Stretch,
    new: Stretch,
    options: RefineOptions,
    /// Take the tokens as git's word diff takes them: a newline is none,
    /// whatever the cut says, and those both sides end with are left out of
    /// the diff where git's `xdi_diff` leaves them out of one with no context.
    as_words: bool = false,

    /// One side's tokens as `tokenDiff` left them.
    pub fn side(in: Input, comptime which: enum { old, new }) Side {
        const b = in.buffers;
        const n_old = b.ends[0].items.len;
        const s: usize = @backingInt(which);
        const stretch = if (which == .old) in.old else in.new;
        return .{
            .ids = if (which == .old) b.ids.items[0..n_old] else b.ids.items[n_old..],
            .text = stretch.text,
            .from = stretch.from,
            .ends = b.ends[s].items,
            .starts = b.starts[s].items,
        };
    }
};

/// Refine two stretches of text by the tokens `cut` makes of them.
pub fn refine(in: Input, cut: anytype) Error!Refined {
    const b = in.buffers;
    if (in.old.from == in.old.to or in.new.from == in.new.to) {
        // Nothing to line up: each line is one changed span.
        for ([_]Stretch{ in.old, in.new }, &b.spans) |s, *out| {
            out.clearRetainingCapacity();
            _ = try addPiece(in.gpa, out, s.text, s.from, s.to, true, true);
        }
        b.changes.clearRetainingCapacity();
        const c: Change = .{
            .old_start = in.old.from,
            .old_len = in.old.to - in.old.from,
            .new_start = in.new.from,
            .new_len = in.new.to - in.new.from,
        };
        if (c.old_len != 0 or c.new_len != 0) try b.changes.append(in.gpa, c);
        return .{ .old = b.spans[0].items, .new = b.spans[1].items, .changes = b.changes.items };
    }
    try tokenDiff(in, cut);
    return finish(in);
}

/// The spans and the changes in bytes of what `tokenDiff` found.
pub fn finish(in: Input) Allocator.Error!Refined {
    const b = in.buffers;
    try spans(in.gpa, &b.spans[0], in.side(.old), in.old.to, b.changes.items, true);
    try spans(in.gpa, &b.spans[1], in.side(.new), in.new.to, b.changes.items, false);
    return .{ .old = b.spans[0].items, .new = b.spans[1].items, .changes = byteChanges(in) };
}

/// Cut both stretches into tokens and diff them: `in.buffers.changes` is the
/// script over the tokens then, cleaned up as the options say.
pub fn tokenDiff(in: Input, cut: anytype) Error!void {
    const b = in.buffers;
    if (b.interner == null) b.interner = .init(in.gpa, .{ .compare = in.options.compare });
    const interner = &b.interner.?;
    interner.context = .{ .compare = in.options.compare };
    interner.clear();
    const stretches = [2]Stretch{ in.old, in.new };
    for (stretches, &b.ends, &b.starts) |s, *ends, *starts| try cutStretch(in.gpa, ends, starts, s, cut, in.as_words);
    const n_old = b.ends[0].items.len;
    try b.ids.resize(in.gpa, n_old + b.ends[1].items.len);
    var looked: u64 = 0;
    for ([_]Side{ in.side(.old), in.side(.new) }, [_][]u32{ b.ids.items[0..n_old], b.ids.items[n_old..] }) |side, ids| {
        for (side.ends, ids, 0..) |end, *id, i| {
            if (interner.context.key == null and keyed.crowded(interner.steps, looked)) {
                interner.context.key = keyed.keyOf(&.{ in.old.bytes(), in.new.bytes() });
                interner.rehash();
            }
            looked += 1;
            // docs/design.md#numeric-boundaries; interned classes enter the raw token kernel after bounded tokenization.
            id.* = (interner.intern(side.text[side.start(i)..end]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // Fewer tokens than bytes, and the inputs are under 4 GiB.
                error.TooManyClasses => unreachable,
            }).raw();
        }
    }
    const old = in.side(.old);
    const new = in.side(.new);
    const tail = if (in.as_words) commonTail(old, new) else 0;
    b.changes.clearRetainingCapacity();
    _ = try core.diff(core.Plain, in.gpa, .{}, in.core, old.ids[0 .. old.ids.len - tail], new.ids[0 .. new.ids.len - tail], .{
        .algorithm = in.options.algorithm,
        .minimal = false,
        .max_work = .fromRaw(0),
        .classes = interner.classes().raw(),
        .indent_heuristic = false,
        .histogram_reads = histogram_reads + histogram_reads_per_token * b.ids.items.len,
        .stop = in.options.stop,
        .io = in.options.io,
    }, &b.changes);
    try cleanup_mod.run(.{
        .gpa = in.gpa,
        .buffers = &b.cleanup,
        .old = old,
        .new = new,
        .edit_cost = in.options.edit_cost,
        .stop = in.options.stop,
        .io = in.options.io,
    }, in.options.cleanup, &b.changes);
}

/// The end of every token of `s` into `ends`, and into `starts` the starts,
/// from the first token on that does not start where the one before ended:
/// `starts` stays empty for a cut that leaves nothing out between tokens.
/// With `skip_newlines`, a token that is a newline is left out.
fn cutStretch(gpa: Allocator, ends: *std.ArrayList(u32), starts: *std.ArrayList(u32), s: Stretch, cut: anytype, skip_newlines: bool) Allocator.Error!void {
    ends.clearRetainingCapacity();
    starts.clearRetainingCapacity();
    var it: tokens_mod.Cursor(@TypeOf(cut)) = .{ .cut = cut, .text = s.bytes() };
    var at: usize = 0;
    while (it.next()) |t| {
        if (skip_newlines and it.text[t.start] == '\n') continue;
        if (starts.items.len != 0 or t.start != at) {
            if (starts.items.len == 0) {
                try starts.ensureTotalCapacity(gpa, ends.items.len + 1);
                for (0..ends.items.len) |i| starts.appendAssumeCapacity(if (i == 0) s.from else ends.items[i - 1]);
            }
            try starts.append(gpa, @intCast(s.from + t.start)); // safe: the token lies in a text a u32 indexes
        }
        try ends.append(gpa, @intCast(s.from + t.end)); // safe: the token lies in a text a u32 indexes
        at = t.end;
    }
}

/// How many tokens at the end git's word diff leaves to the common end of
/// both sides before it diffs them. git diffs the words written one to a
/// line, and `trim_common_tail` (xdiff-interface.c) first takes off what the
/// two lists end with alike in whole blocks of 1024 bytes, giving back the
/// line the cut falls in.
fn commonTail(old: Side, new: Side) usize {
    const block = 1024;
    const most = @min(old.ids.len, new.ids.len);
    var alike: u64 = 0;
    var tokens: usize = 0;
    while (tokens < most) : (tokens += 1) {
        const i = old.ids.len - 1 - tokens;
        const j = new.ids.len - 1 - tokens;
        if (old.ids[i] == new.ids[j]) {
            alike += @as(u64, old.ends[i] - old.start(i)) + 1;
            continue;
        }
        const a = old.text[old.start(i)..old.ends[i]];
        const b = new.text[new.start(j)..new.ends[j]];
        var n: usize = 0;
        while (n < @min(a.len, b.len) and a[a.len - 1 - n] == b[b.len - 1 - n]) n += 1;
        alike += n + 1;
        break;
    }
    const trimmed = alike / block * block;
    var kept: u64 = 0;
    var tail: usize = 0;
    while (tail < tokens) : (tail += 1) {
        const i = old.ids.len - 1 - tail;
        kept += @as(u64, old.ends[i] - old.start(i)) + 1;
        if (kept >= trimmed) break;
    }
    return tail;
}

/// The script over tokens, in `in.buffers.changes`, as changes of bytes, in
/// the same place.
pub fn byteChanges(in: Input) []const Change {
    const old = in.side(.old);
    const new = in.side(.new);
    for (in.buffers.changes.items) |*c| {
        const o = byteRange(old, c.old_start, c.old_len);
        const n = byteRange(new, c.new_start, c.new_len);
        c.* = .{ .old_start = o[0], .old_len = o[1], .new_start = n[0], .new_len = n[1] };
    }
    return in.buffers.changes.items;
}

/// Where `len` tokens from `first` on start, and their length in bytes; for
/// none, the end of the token before.
fn byteRange(side: Side, first: u32, len: u32) [2]u32 {
    if (len == 0) return .{ side.endBefore(first), 0 };
    const start = side.start(first);
    return .{ start, side.ends[first + len - 1] - start };
}

/// The stretch of one side as spans: runs of changed or unchanged bytes, cut
/// after every newline. `to` is the end of the stretch.
fn spans(gpa: Allocator, out: *std.ArrayList(Span), side: Side, to: u32, changes: []const Change, old_side: bool) Allocator.Error!void {
    out.clearRetainingCapacity();
    var at = side.from;
    var next_change: usize = 0;
    var line_break = true;
    for (side.ends, 0..) |end, i| {
        while (next_change < changes.len and runEnd(changes[next_change], old_side) <= i) next_change += 1;
        const changed = next_change < changes.len and runStart(changes[next_change], old_side) <= i;
        const start = side.start(i);
        if (start != at) {
            const inside = changed and runStart(changes[next_change], old_side) < i;
            line_break = try addPiece(gpa, out, side.text, at, start, inside, line_break);
        }
        try addSpan(gpa, out, start, end, changed, line_break);
        line_break = side.text[end - 1] == '\n';
        at = end;
    }
    _ = try addPiece(gpa, out, side.text, at, to, false, line_break);
}

/// Bytes `start .. end` as spans, cut after every newline. `line_break` says
/// whether a line starts at `start`; what is returned, whether one does at
/// `end`.
fn addPiece(gpa: Allocator, out: *std.ArrayList(Span), text: []const u8, start: u32, end: u32, changed: bool, line_break: bool) Allocator.Error!bool {
    var at = start;
    var fresh = line_break;
    while (at != end) {
        const newline = std.mem.findScalar(u8, text[at..end], '\n');
        const stop: u32 = if (newline) |nl| @intCast(at + nl + 1) else end; // safe: it lies before `end`
        try addSpan(gpa, out, at, stop, changed, fresh);
        fresh = newline != null;
        at = stop;
    }
    return fresh;
}

/// Bytes `start .. end`, which hold no newline but as their last: the span
/// before them made longer, where that is one of the same kind in the same
/// line.
fn addSpan(gpa: Allocator, out: *std.ArrayList(Span), start: u32, end: u32, changed: bool, line_break: bool) Allocator.Error!void {
    const items = out.items;
    if (!line_break and items.len != 0 and items[items.len - 1].changed == changed) {
        items[items.len - 1].len += end - start;
    } else {
        try out.append(gpa, .{ .start = start, .len = end - start, .changed = changed });
    }
}

fn runStart(c: Change, old_side: bool) u32 {
    return if (old_side) c.old_start else c.new_start;
}

fn runEnd(c: Change, old_side: bool) u32 {
    return if (old_side) c.old_start + c.old_len else c.new_start + c.new_len;
}
