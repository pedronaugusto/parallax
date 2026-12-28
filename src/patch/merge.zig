//! Applying one file's hunks to a text and merging the ones that do not
//! apply: the three-way merge of the hunk's old lines, the base's lines where
//! the hunk would go and the hunk's new lines, written with the merge's own
//! conflict markers. GNU patch's `--merge` does the same; the merge here is
//! git's.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const lines_mod = @import("../lines.zig");
const Lines = lines_mod.Lines;
const merge_mod = @import("../merge.zig");
const Differ = @import("../diff.zig").Differ;
const types = @import("types.zig");
const Hunk = types.Hunk;
const apply = @import("apply.zig");
const State = apply.State;

pub const MergeOptions = struct {
    /// How hunks are looked for and lines compared, the merge's among them.
    /// `rejects` says nothing here: no hunk is left out.
    apply: types.ApplyOptions = .{},
    style: merge_mod.Style = .merge,
    level: merge_mod.Level = .zealous_alnum,
    /// The markers: "ours" is the text, "theirs" the patch.
    write: merge_mod.WriteOptions = .{},
};

/// What became of one hunk.
pub const MergeResult = union(enum) {
    /// It applied, as `apply` has it.
    applied: types.Applied,
    /// It did not, and was merged.
    merged: struct {
        /// The base's lines the merge replaced: the first, 0-based, and how
        /// many.
        at: u32,
        len: u32,
        /// Conflicts in what was written in their place. None says that the
        /// text already has what the hunk brings, or changed only where the
        /// hunk does not.
        conflicts: u32,
    },
};

pub const MergeError = error{ OutOfMemory, WriteFailed, InputTooLarge, InvalidResults, Canceled };

/// Write `base` with `file`'s hunks applied, and those that do not apply
/// merged, with conflict markers where the text and the patch disagree.
/// Returns the conflicts written as markers. Every line of the base that no
/// hunk removes is in what is written, unless `write.resolve` is `theirs`,
/// which leaves out the text's side of a conflict. `results`, one per hunk,
/// is filled when given; one with another number of slots is
/// `error.InvalidResults`, before anything is written.
///
/// A hunk that does not apply is merged where the lines it changes are,
/// else where the context before or after them is, each the nearest to where
/// it says it goes, else there. A patch that creates a file which is there, or
/// deletes one that is different, is merged with all of it.
pub fn merge(
    gpa: Allocator,
    w: *Io.Writer,
    base: []const u8,
    file: types.File,
    options: MergeOptions,
    results: ?[]MergeResult,
) MergeError!u32 {
    if (results) |r| if (r.len != file.hunks.len) return error.InvalidResults;
    var ends: std.ArrayList(u32) = .empty;
    defer ends.deinit(gpa);
    try lines_mod.split(gpa, &ends, base);
    var m: Merger = .{
        .state = .init(gpa, w, .{ .text = base, .ends = ends.items }, options.apply),
        .options = options,
    };
    defer m.deinit();
    const s = &m.state;

    const reverse = options.apply.reverse;
    const hint = options.apply.reversed_hint;
    if (hint) |flag| flag.* = false;
    const created = isNull(if (reverse) file.new_name else file.old_name);
    const deleted = isNull(if (reverse) file.old_name else file.new_name);
    var conflicts: u32 = 0;
    for (file.hunks, 0..) |h, i| {
        const result: MergeResult = if (try apply.hunk(s, h, created, if (i == 0) hint else null)) |found| applied: {
            try apply.emit(s, h, found.where);
            break :applied .{ .applied = found.result.applied };
        } else try m.refused(h, created or deleted);
        if (result == .merged) conflicts += result.merged.conflicts;
        if (results) |r| r[i] = result;
    }
    try s.copyTill(s.inputLines());
    return conflicts;
}

fn isNull(name: ?[]const u8) bool {
    return std.mem.eql(u8, name orelse return false, "/dev/null");
}

/// Lines of the base, 0-based: `from .. to`.
const Window = struct { from: u32, to: u32 };

const Merger = struct {
    state: State,
    options: MergeOptions,
    /// Made for the first hunk that is refused.
    differ: ?Differ = null,
    /// The hunk's lines on each side, and what is written for it.
    old: std.ArrayList(u8) = .empty,
    new: std.ArrayList(u8) = .empty,
    out: Io.Writer.Allocating = undefined,

    fn deinit(m: *Merger) void {
        const gpa = m.state.gpa;
        if (m.differ) |*d| {
            d.deinit();
            m.out.deinit();
        }
        m.old.deinit(gpa);
        m.new.deinit(gpa);
        m.state.deinit();
    }

    /// Merge one hunk that does not apply and write what comes of it.
    fn refused(m: *Merger, h: Hunk, whole: bool) MergeError!MergeResult {
        const s = &m.state;
        if (m.differ == null) {
            m.differ = .init(s.gpa);
            m.out = .init(s.gpa);
        }
        const window = try m.place(h, whole);
        try s.copyTill(window.from);
        try m.texts(h);
        const apply_options = m.options.apply;
        var merged = try m.differ.?.merge(m.old.items, s.base.span(window.from, window.to - window.from), m.new.items, .{
            .compare = apply_options.compare,
            .style = m.options.style,
            .level = m.options.level,
            .io = apply_options.io,
        });
        // Lines put where there are none, by a hunk refused for where they
        // go: with nothing on either side the merge would just take them.
        const lone = [_]merge_mod.Region{.{
            .kind = .conflict,
            .base = .{ .start = 0, .len = 0 },
            .ours = .{ .start = 0, .len = 0 },
            .theirs = .{ .start = 0, .len = merged.theirs.len() },
        }};
        if (merged.base.len() == 0 and merged.ours.len() == 0 and merged.theirs.len() != 0) {
            merged.regions = &lone;
            merged.conflicts = 1;
        }
        // What is taken from the text at either end is not the merge's: the
        // lines after it stay for the hunks to come.
        var regions = merged.regions;
        while (regions.len != 0 and isOurs(regions[regions.len - 1])) regions = regions[0 .. regions.len - 1];
        var from = window.from;
        while (regions.len != 0 and isOurs(regions[0])) {
            from = window.from + regions[0].ours.start + regions[0].ours.len;
            regions = regions[1..];
        }
        const to = if (regions.len == 0) from else window.from + regions[regions.len - 1].ours.start + regions[regions.len - 1].ours.len;
        merged.regions = regions;
        m.out.clearRetainingCapacity();
        merge_mod.write(&m.out.writer, merged, m.options.write) catch |err| switch (err) {
            // An allocating writer fails for want of memory alone.
            error.WriteFailed => return error.OutOfMemory,
        };
        try s.copyTill(from);
        try s.write(m.out.written());
        s.frozen = @max(s.frozen, to);
        const marked = m.options.write.resolve == .markers;
        return .{ .merged = .{ .at = from, .len = to - from, .conflicts = if (marked) merged.conflicts else 0 } };
    }

    fn isOurs(region: merge_mod.Region) bool {
        return switch (region.kind) {
            .unchanged, .ours, .same => true,
            .theirs, .conflict => false,
        };
    }

    /// The lines of the base a hunk is merged with: after the hunk before it,
    /// and in the base.
    fn place(m: *Merger, h: Hunk, whole: bool) MergeError!Window {
        const s = &m.state;
        const lines = s.inputLines();
        const low = @min(s.frozen, lines);
        if (whole and s.frozen == 0) return .{ .from = 0, .to = s.base.len() };
        const shape = try apply.prepare(s, &s.pattern, h, m.options.apply.reverse);
        const pattern = s.pattern.items;
        const n: i64 = @intCast(pattern.len);
        const lead: usize = @intCast(@min(shape.prefix_context, n)); // safe: no less than none
        const tail: usize = @intCast(@min(shape.suffix_context, n - @as(i64, @intCast(lead)))); // safe: no less than none
        const after: i64 = n - @as(i64, @intCast(tail));
        const guess = shape.first + s.offset;
        // All 1-based from here, `to` the line after the last.
        var from = guess;
        var to = guess + n;
        var found = true;
        if (try m.look(pattern[lead .. pattern.len - tail], guess + @as(i64, @intCast(lead)), std.math.maxInt(i64))) |at| {
            from = at - @as(i64, @intCast(lead));
            to = from + n;
        } else if (try m.look(pattern[0..lead], guess, std.math.maxInt(i64))) |at| {
            from = at;
            to = from + n;
            // The text may have lines more or fewer than the hunk before
            // the context that follows; far off, it is another place.
            if (try m.look(pattern[pattern.len - tail ..], from + after, n)) |end| {
                if (end >= from + @as(i64, @intCast(lead))) to = end + @as(i64, @intCast(tail));
            }
        } else if (try m.look(pattern[pattern.len - tail ..], guess + after, std.math.maxInt(i64))) |at| {
            from = at - after;
            to = from + n;
        } else found = false;
        if (found) s.offset = from - shape.first;
        const first = std.math.clamp(from - 1, low, lines);
        return .{ .from = @intCast(first), .to = @intCast(std.math.clamp(to - 1, first, lines)) }; // safe: both lie in the base
    }

    /// The line nearest `guess`, no more than `reach` from it, at which
    /// `wanted` is, after the hunk before; null for none and for no lines.
    fn look(m: *Merger, wanted: []const apply.Pattern, guess: i64, reach: i64) MergeError!?i64 {
        if (wanted.len == 0) return null;
        const s = &m.state;
        if (m.options.apply.io) |io| try io.checkCancel();
        const most: i64 = if (m.options.apply.max_offset) |cap| @min(reach, cap) else reach;
        const low = @max(s.frozen + 1, guess -| most);
        const high = @min(s.inputLines() - @as(i64, @intCast(wanted.len)) + 1, guess +| most);
        return s.nearest(wanted, guess, low, high);
    }

    /// The hunk's old and new lines as texts, under `.base` with the endings
    /// of the base around them.
    fn texts(m: *Merger, h: Hunk) Allocator.Error!void {
        const reverse = m.options.apply.reverse;
        const crlf = m.state.baseCrlf();
        m.old.clearRetainingCapacity();
        m.new.clearRetainingCapacity();
        for (h.lines) |line| {
            if (!apply.adds(line.kind, reverse)) try addLine(m.state.gpa, &m.old, line.text, crlf);
            if (!apply.removes(line.kind, reverse)) try addLine(m.state.gpa, &m.new, line.text, crlf);
        }
    }

    fn addLine(gpa: Allocator, text: *std.ArrayList(u8), line: []const u8, crlf: ?bool) Allocator.Error!void {
        // A line marked as the last one that is not starts a new one all the same.
        if (text.items.len != 0 and text.items[text.items.len - 1] != '\n') try text.append(gpa, '\n');
        const wants = crlf orelse return text.appendSlice(gpa, line);
        if (!std.mem.endsWith(u8, line, "\n")) return text.appendSlice(gpa, line);
        const body = line[0 .. line.len - @as(usize, if (std.mem.endsWith(u8, line, "\r\n")) 2 else 1)];
        try text.appendSlice(gpa, body);
        try text.appendSlice(gpa, if (wants) "\r\n" else "\n");
    }
};
