//! Applying one file's hunks to a text, as GNU patch does: each hunk is
//! looked for at its stated line plus the offset the hunks before it found,
//! then at the nearest line it matches at, the later of two as near, never
//! before the end of the previous hunk; when that fails, again with up to
//! `fuzz` context lines ignored at each end. One search reads the base's
//! lines and the hunk's once each. A hunk with less context at one
//! end than the other is held to the start or the end of the file, as GNU
//! patch holds it. The base's lines are kept wherever the hunk has context,
//! so ignored context is never rewritten.

const std = @import("std");
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const compare = @import("../compare.zig");
const Compare = compare.Compare;
const lines_mod = @import("../lines.zig");
const Lines = lines_mod.Lines;
const types = @import("types.zig");
const Line = types.Line;
const Hunk = types.Hunk;

/// One line of the text a hunk looks for, with its hash once the base's
/// lines have theirs (`State.hashes`), else 0.
pub const Pattern = struct { text: []const u8, hash: u64 };

/// One apply under way: what `apply` and the merge of refused hunks share.
pub const State = struct {
    gpa: Allocator,
    w: *Io.Writer,
    base: Lines,
    options: types.ApplyOptions,
    /// `options.compare`, with a carriage return at the end of a line ignored
    /// where the base's endings are taken.
    compare: Compare,
    /// Whether a line with a newline still differs from one without, where
    /// `compare` would overlook it.
    ends_differ: bool,
    /// Each base line's hash, from the first hunk that has to be looked for
    /// on. A hunk that is where it says is compared with the lines there.
    hashes: ?[]const u64 = null,
    /// Base lines, 1-based, already written or deleted. Past the base's
    /// last line after an insertion stated past it.
    frozen: i64 = 0,
    /// How far the hunks so far were from where they said they were.
    offset: i64 = 0,
    /// Whether the output so far ends with a newline.
    after_newline: bool = true,
    pattern: std.ArrayList(Pattern) = .empty,
    /// The first hunk's lines the other way round, for the reversed probe.
    pattern_back: std.ArrayList(Pattern) = .empty,
    /// `nearest`'s: for each start of the lines looked for, the longest
    /// shorter one that it ends with.
    borders: std.ArrayList(u32) = .empty,
    /// Pairs of lines compared, which the tests read.
    compared: u64 = 0,

    pub fn init(gpa: Allocator, w: *Io.Writer, base: Lines, options: types.ApplyOptions) State {
        var s: State = .{ .gpa = gpa, .w = w, .base = base, .options = options, .compare = options.compare, .ends_differ = false };
        if (options.endings == .base and !options.compare.whitespace.any()) {
            s.compare.whitespace.cr_at_eol = true;
            s.ends_differ = true;
        }
        return s;
    }

    pub fn deinit(s: *State) void {
        if (s.hashes) |hashes| s.gpa.free(hashes);
        s.pattern.deinit(s.gpa);
        s.pattern_back.deinit(s.gpa);
        s.borders.deinit(s.gpa);
    }

    pub fn inputLines(s: *const State) i64 {
        return s.base.len();
    }

    fn same(s: *State, a: Pattern, b: Pattern) bool {
        s.compared += 1;
        if (a.hash != b.hash or !compare.sameForm(a.text, b.text, s.compare)) return false;
        return !s.ends_differ or whole(a.text) == whole(b.text);
    }

    /// Whether 1-based base line `line` is `p`.
    fn fits(s: *State, line: i64, p: Pattern) bool {
        const i: u32 = @intCast(line - 1);
        return s.same(.{ .text = s.base.get(i), .hash = if (s.hashes) |hashes| hashes[i] else 0 }, p);
    }

    fn hashOf(s: *const State, line: []const u8) u64 {
        return compare.hash(line, s.compare);
    }

    /// Hash the base's lines and those looked for, once in an apply: a hash
    /// settles most of the lines a search compares.
    fn hashLines(s: *State) Allocator.Error!void {
        if (s.hashes != null) return;
        const hashes = try s.gpa.alloc(u64, s.base.len());
        for (hashes, 0..) |*h, i| h.* = s.hashOf(s.base.get(@intCast(i)));
        for (s.pattern.items) |*p| p.hash = s.hashOf(p.text);
        for (s.pattern_back.items) |*p| p.hash = s.hashOf(p.text);
        s.hashes = hashes;
    }

    /// Whether the base's lines from 1-based line `at` on are `wanted`.
    fn matches(s: *State, wanted: []const Pattern, at: i64) bool {
        const n: i64 = @intCast(wanted.len);
        if (at < 1 or at + n - 1 > s.inputLines()) return false;
        for (wanted, 0..) |p, i| if (!s.fits(at + @as(i64, @intCast(i)), p)) return false;
        return true;
    }

    /// The line nearest `guess` from `lo` to `hi` at which `wanted` is, the
    /// later of two as near; null for none. `lo` is 1 or more, and at `hi`
    /// `wanted` ends within the base. `wanted` is lines of one of the
    /// state's own patterns.
    pub fn nearest(s: *State, wanted: []const Pattern, guess: i64, lo: i64, hi: i64) Allocator.Error!?i64 {
        if (lo > hi) return null;
        // Where most hunks are.
        const first = std.math.clamp(guess, lo, hi);
        if (s.matches(wanted, first)) return first;
        if (lo == hi) return null;
        try s.hashLines();

        // Knuth, Morris and Pratt's search: one pass over the base's lines,
        // and none is gone back to.
        try s.border(wanted);
        const borders = s.borders.items;
        const n: i64 = @intCast(wanted.len);
        var before: ?i64 = null;
        var matched: usize = 0;
        var line = lo;
        var last = hi + n - 1;
        while (line <= last) : (line += 1) {
            while (!s.fits(line, wanted[matched])) {
                if (matched == 0) break;
                matched = borders[matched - 1];
            } else matched += 1;
            if (matched < wanted.len) continue;
            matched = borders[matched - 1];
            const at = line - n + 1;
            if (at >= guess) return at;
            before = at;
            // One after the guess has to be as near.
            last = @min(last, 2 * guess - at + n - 1);
        }
        return before;
    }

    /// Fill `borders` for `wanted`, which holds a line or more.
    fn border(s: *State, wanted: []const Pattern) Allocator.Error!void {
        s.borders.clearRetainingCapacity();
        try s.borders.ensureTotalCapacity(s.gpa, wanted.len);
        s.borders.appendAssumeCapacity(0);
        var matched: u32 = 0;
        for (wanted[1..]) |p| {
            while (!s.same(p, wanted[matched])) {
                if (matched == 0) break;
                matched = s.borders.items[matched - 1];
            } else matched += 1;
            s.borders.appendAssumeCapacity(matched);
        }
    }

    /// GNU patch's `locate_hunk`: the 1-based base line the pattern's first
    /// line goes on, or 0.
    fn locate(s: *State, pat: []const Pattern, shape: Shape, fuzz: i64) SearchError!i64 {
        if (s.options.io) |io| try io.checkCancel();
        const first = shape.first;
        const prefix_context = shape.prefix_context;
        const suffix_context = shape.suffix_context;
        const first_guess = first + s.offset;
        if (pat.len == 0) return first_guess;
        const pat_lines: i64 = @intCast(pat.len);
        const context = @max(prefix_context, suffix_context);
        const prefix_fuzz = fuzz + prefix_context - context;
        const suffix_fuzz = fuzz + suffix_context - context;

        if (prefix_fuzz < 0 and first <= 1) {
            // Less context before than after: only the start of the file.
            if (s.frozen <= prefix_context and s.allowed(1 - first_guess) and s.matches(pat[0..@intCast(pat_lines - suffix_fuzz)], 1)) {
                s.offset += 1 - first_guess;
                return 1;
            }
            return 0;
        }
        const skipped: i64 = @max(prefix_fuzz, 0);

        if (suffix_fuzz < 0) {
            // Less context after than before: only the end of the file.
            const at = s.inputLines() - pat_lines + 1;
            if (at > s.frozen and s.allowed(at - first_guess) and s.matches(pat[@intCast(@min(skipped, pat_lines))..], at + skipped)) {
                s.offset += at - first_guess;
                return at;
            }
            return 0;
        }

        var lo = s.frozen + 1;
        var hi = s.inputLines() - (pat_lines - suffix_fuzz) + 1;
        if (s.options.max_offset) |cap| {
            lo = @max(lo, first_guess - cap);
            hi = @min(hi, first_guess + cap);
        }
        // The lines fuzz leaves. They start `skipped` lines into the hunk.
        const end = pat_lines - suffix_fuzz;
        const wanted = pat[@intCast(@min(skipped, end))..@intCast(end)];
        const at = if (wanted.len == 0)
            (if (lo <= hi) std.math.clamp(first_guess, lo, hi) else return 0)
        else
            (try s.nearest(wanted, first_guess + skipped, lo + skipped, hi + skipped) orelse return 0) - skipped;
        s.offset += at - first_guess;
        return at;
    }

    /// Whether `max_offset` lets a hunk move `shift` lines.
    fn allowed(s: *const State, shift: i64) bool {
        const cap = s.options.max_offset orelse return true;
        return @abs(shift) <= cap;
    }

    /// Write whole lines, the last of which may lack its newline.
    pub fn write(s: *State, text: []const u8) Io.Writer.Error!void {
        if (text.len == 0) return;
        try s.startLine();
        try s.w.writeAll(text);
        s.after_newline = whole(text);
    }

    /// End the line written last, where the base's last one had no newline.
    fn startLine(s: *State) Io.Writer.Error!void {
        if (!s.after_newline) try s.w.writeAll(if (s.baseCrlf() orelse false) "\r\n" else "\n");
    }

    /// Write a line the hunk adds.
    fn add(s: *State, line: []const u8) Io.Writer.Error!void {
        const crlf = s.baseCrlf() orelse return s.write(line);
        const had = std.mem.endsWith(u8, line, "\r\n");
        if (!whole(line) or crlf == had) return s.write(line);
        try s.startLine();
        try s.w.writeAll(line[0 .. line.len - @as(usize, if (had) 2 else 1)]);
        try s.w.writeAll(if (crlf) "\r\n" else "\n");
        s.after_newline = true;
    }

    /// Whether the base's line before the one that comes next ends in a
    /// carriage return and a newline; null where the patch's endings stay.
    pub fn baseCrlf(s: *const State) ?bool {
        if (s.options.endings == .patch or s.base.len() == 0) return null;
        const before = std.math.clamp(s.frozen, 1, s.inputLines());
        return s.base.endsCrlf(@intCast(before - 1)); // safe: a line of the base
    }

    /// Write the base's lines up to and including 1-based line `last`, in
    /// one piece: only the base's last line can lack its newline. Past the
    /// base's end there is nothing to write.
    pub fn copyTill(s: *State, last: i64) Io.Writer.Error!void {
        if (last <= s.frozen) return;
        const end = @min(last, s.inputLines());
        if (s.frozen < end) try s.write(s.base.span(@intCast(s.frozen), @intCast(end - s.frozen)));
        s.frozen = last;
    }
};

/// Whether `line` ends in a newline.
fn whole(line: []const u8) bool {
    return line.len != 0 and line[line.len - 1] == '\n';
}

pub fn removes(kind: Line.Kind, reverse: bool) bool {
    return kind == if (reverse) Line.Kind.added else Line.Kind.removed;
}

pub fn adds(kind: Line.Kind, reverse: bool) bool {
    return kind == if (reverse) Line.Kind.removed else Line.Kind.added;
}

/// Where a hunk says it goes, and how much context it has at each end.
pub const Shape = struct { first: i64, prefix_context: i64, suffix_context: i64 };

/// The lines a hunk looks for when applied forwards or `reverse`, into
/// `pattern`, and where it says they are.
pub fn prepare(s: *State, pattern: *std.ArrayList(Pattern), h: Hunk, reverse: bool) Allocator.Error!Shape {
    pattern.clearRetainingCapacity();
    var prefix_context: i64 = -1;
    var context: i64 = 0;
    for (h.lines) |line| {
        if (!adds(line.kind, reverse)) try pattern.append(s.gpa, .{ .text = line.text, .hash = if (s.hashes != null) s.hashOf(line.text) else 0 });
        if (line.kind == .context) {
            context += 1;
        } else {
            if (prefix_context < 0) prefix_context = context;
            context = 0;
        }
    }
    // A hunk of context only, as GNU patch takes it: no change at all.
    if (prefix_context < 0) prefix_context = context;
    const stated_start: i64 = if (reverse) h.new_start else h.old_start;
    return .{
        .first = if (pattern.items.len == 0) stated_start + 1 else stated_start,
        .prefix_context = prefix_context,
        .suffix_context = context,
    };
}

/// What looking for a hunk can fail with.
pub const SearchError = error{ OutOfMemory, Canceled };

/// Where a hunk goes, 1-based and past the base's end where it says so, and
/// what is reported of it.
pub const Found = struct { where: i64, result: types.HunkResult };

/// Look for one hunk, or say it does not apply. With `hint`, a hunk that does
/// not apply at some fuzz is looked for at that fuzz the other way round
/// too, as GNU patch does for a file's first hunk, and finding it there
/// sets `hint`. The probe moves nothing: the hunk goes on as given.
pub fn hunk(s: *State, h: Hunk, nonexistent: bool, hint: ?*bool) SearchError!?Found {
    const reverse = s.options.reverse;
    const shape = try prepare(s, &s.pattern, h, reverse);
    // The other way round, read only when there is a hint to give.
    const back: Shape = if (hint != null) try prepare(s, &s.pattern_back, h, !reverse) else undefined;
    const max_fuzz = @min(@as(i64, s.options.fuzz), @max(shape.prefix_context, shape.suffix_context));

    var fuzz: i64 = 0;
    var where: i64 = 0;
    while (fuzz <= max_fuzz) : (fuzz += 1) {
        where = try s.locate(s.pattern.items, shape, fuzz);
        if (where != 0) break;
        const flag = hint orelse continue;
        if (flag.*) continue;
        const offset = s.offset;
        flag.* = try s.locate(s.pattern_back.items, back, fuzz) != 0;
        s.offset = offset;
    }
    if (where == 0) return null;
    if (where == 1 and nonexistent and s.base.text.len != 0) return null;
    // Hunks apply in order; one before the previous one's end garbles.
    if (where - 1 < s.frozen) return null;
    return .{ .where = where, .result = .{ .applied = .{
        .at = @intCast(@min(where - 1, s.inputLines())),
        .offset = s.offset,
        .fuzz = @intCast(fuzz),
    } } };
}

/// Write the hunk found at 1-based base line `where`.
pub fn emit(s: *State, h: Hunk, where: i64) Io.Writer.Error!void {
    const reverse = s.options.reverse;
    var old: i64 = 1;
    for (h.lines) |line| {
        if (removes(line.kind, reverse)) {
            try s.copyTill(where + old - 2);
            s.frozen += 1;
            old += 1;
        } else if (adds(line.kind, reverse)) {
            try s.copyTill(where + old - 2);
            try s.add(line.text);
        } else old += 1;
    }
}

/// Write `base` with `file`'s hunks applied. `results`, one per hunk, is
/// filled when given. With `.fail`, the first hunk that does not apply ends
/// the call with `error.HunkFailed`, its result `.rejected`, and nothing is
/// promised about what `w` holds. A `results` with other than one slot per
/// hunk is `error.InvalidResults`, before anything is written.
pub fn apply(
    gpa: Allocator,
    w: *Io.Writer,
    base: []const u8,
    file: types.File,
    options: types.ApplyOptions,
    results: ?[]types.HunkResult,
) types.ApplyError!void {
    if (results) |r| if (r.len != file.hunks.len) return error.InvalidResults;
    var ends: std.ArrayList(u32) = .empty;
    defer ends.deinit(gpa);
    try lines_mod.split(gpa, &ends, base);
    const lines: Lines = .{ .text = base, .ends = ends.items };
    var s: State = .init(gpa, w, lines, options);
    defer s.deinit();
    return run(&s, file, results);
}

fn run(s: *State, file: types.File, results: ?[]types.HunkResult) types.ApplyError!void {
    const options = s.options;
    if (options.reversed_hint) |hint| hint.* = false;

    const old_name = if (options.reverse) file.new_name else file.old_name;
    const nonexistent = if (old_name) |n| std.mem.eql(u8, n, "/dev/null") else false;
    for (file.hunks, 0..) |h, i| {
        const found = try hunk(s, h, nonexistent, if (i == 0) options.reversed_hint else null) orelse {
            if (results) |r| r[i] = .rejected;
            if (options.rejects == .fail) return error.HunkFailed;
            continue;
        };
        if (results) |r| r[i] = found.result;
        try emit(s, h, found.where);
    }
    try s.copyTill(s.base.len());
}

/// Pairs of lines compared to apply `text`'s hunks to `base`, going on past
/// those that do not apply.
fn comparedFor(gpa: Allocator, base: []const u8, text: []const u8, fuzz: u8) !u64 {
    var p = try @import("parse.zig").parse(gpa, text, .{});
    defer p.deinit();
    var ends: std.ArrayList(u32) = .empty;
    defer ends.deinit(gpa);
    try lines_mod.split(gpa, &ends, base);
    const lines: Lines = .{ .text = base, .ends = ends.items };
    var discard: Io.Writer.Discarding = .init(&.{});
    var s: State = .init(gpa, &discard.writer, lines, .{ .fuzz = fuzz, .rejects = .skip });
    defer s.deinit();
    try run(&s, p.files[0], null);
    return s.compared;
}

test "looking for a hunk compares lines in proportion to the base and the hunk" {
    const gpa = std.testing.allocator;
    // Stated two thousand million lines away, the first hunk moves the
    // others as far.
    const far = "--- a\n+++ b\n@@ -2147483648 +1 @@\n-a\n+b\n" ++ shakedown.corpus.repeat("@@ -1 +1 @@\n-nope\n+x\n", 8);
    try std.testing.expect(try comparedFor(gpa, "a\nb\n", far, 0) < 64);

    // Every line of the base is the hunk's context, and none the line
    // between.
    var counts: [2]u64 = undefined;
    for ([_]usize{ 1000, 2000 }, &counts) |lines, *count| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        try text.print(gpa, "--- a\n+++ b\n@@ -1,{d} +1,{d} @@\n", .{ lines / 2 + 1, lines / 2 });
        for (0..lines / 4) |_| try text.appendSlice(gpa, " a\n");
        try text.appendSlice(gpa, "-b\n");
        for (0..lines / 4) |_| try text.appendSlice(gpa, " a\n");
        const base = try gpa.alloc(u8, 2 * lines);
        defer gpa.free(base);
        for (base, 0..) |*c, i| c.* = if (i % 2 == 0) 'a' else '\n';
        count.* = try comparedFor(gpa, base, text.items, 0);
        try std.testing.expect(count.* < 8 * lines);
    }
    try std.testing.expect(counts[1] < 3 * counts[0]);
}

test "the nearest place is the one a try at every distance finds first" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x6e656172);
    const random = prng.random();
    for (0..2000) |_| {
        var text: [80]u8 = undefined;
        var ends: [40]u32 = undefined;
        const n = random.intRangeAtMost(usize, 1, 40);
        for (0..n) |i| {
            text[2 * i] = 'a' + random.uintLessThan(u8, 2);
            text[2 * i + 1] = '\n';
            ends[i] = @intCast(2 * i + 2);
        }
        const lines: Lines = .{ .text = text[0 .. 2 * n], .ends = ends[0..n] };
        const len = random.intRangeAtMost(usize, 1, @min(n, 6));
        var discard: Io.Writer.Discarding = .init(&.{});
        var s: State = .init(gpa, &discard.writer, lines, .{});
        defer s.deinit();
        for (0..len) |_| try s.pattern.append(gpa, .{ .text = if (random.boolean()) "a\n" else "b\n", .hash = 0 });
        const wanted = s.pattern.items;
        const top: i64 = @intCast(n - len + 1);
        const lo = random.intRangeAtMost(i64, 1, top);
        const hi = random.intRangeAtMost(i64, lo, top);
        const guess = random.intRangeAtMost(i64, -10, 60);
        var want: ?i64 = null;
        for (0..80) |distance| {
            const shift: i64 = @intCast(distance);
            for ([_]i64{ guess + shift, guess - shift }) |at| {
                if (want == null and at >= lo and at <= hi and s.matches(wanted, at)) want = at;
            }
        }
        try expect.equal(want, try s.nearest(wanted, guess, lo, hi));
    }
}
