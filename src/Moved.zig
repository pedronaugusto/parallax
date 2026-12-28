//! Lines that moved: which removed lines were added again elsewhere, over any
//! number of diffs, as `git diff --color-moved` finds them (git's
//! `add_lines_to_move_detection`, `mark_color_as_moved`,
//! `pmb_advance_or_null`, `adjust_last_block` and `dim_moved_lines` in
//! diff.c). Add the diffs in the order they are written, then `find`: the
//! marks are in the order of the `-` and `+` lines, so a painter that counts
//! the lines it is handed has the mark of each.
//!
//! The texts are borrowed until `clear` or `deinit`.

const Moved = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const moving = @import("moving.zig");
const Diff = @import("script.zig").Diff;
const hunks = @import("hunks.zig");
const unified = @import("unified.zig");

gpa: Allocator,
/// Private: the removed and added lines, without their newlines.
texts: std.ArrayList([]const u8) = .empty,
kinds: std.ArrayList(Kind) = .empty,
/// Private: the diffs in order, a line by its index and null for whatever
/// stands between two of them.
symbols: std.ArrayList(?u32) = .empty,
/// Private: what `find` found.
marks: std.ArrayList(Mark) = .empty,
/// Private: the scratch of `find`.
scratch: moving.Scratch = .{},

/// Which side of its diff a line is on.
pub const Kind = moving.Kind;
/// What is known of one removed or added line.
pub const Mark = moving.Mark;
/// Which lines count as one.
pub const Same = moving.Same;
/// How `find` looks.
pub const Options = moving.Options;

/// What adding lines can fail with: memory, or more lines than a u32 counts.
pub const AddError = error{ OutOfMemory, InputTooLarge };
/// What `find` can fail with: memory, or the caller's task canceled.
pub const FindError = moving.FindError;

pub fn init(gpa: Allocator) Moved {
    return .{ .gpa = gpa };
}

pub fn deinit(m: *Moved) void {
    m.texts.deinit(m.gpa);
    m.kinds.deinit(m.gpa);
    m.symbols.deinit(m.gpa);
    m.marks.deinit(m.gpa);
    m.scratch.deinit(m.gpa);
    m.* = undefined;
}

/// Forget every line, keeping the memory.
pub fn clear(m: *Moved) void {
    m.texts.clearRetainingCapacity();
    m.kinds.clearRetainingCapacity();
    m.symbols.clearRetainingCapacity();
    m.marks.clearRetainingCapacity();
}

/// Add the lines `writeUnified` writes for `diff` with these hunks and this
/// context, of which only `heading` and `ignore` are used. No block goes on
/// from one diff into the next. On an error none of the diff's lines are
/// added, so it can be added again.
pub fn addDiff(m: *Moved, diff: Diff, options: hunks.HunkOptions, context: anytype) AddError!void {
    const lines = m.texts.items.len;
    const symbols = m.symbols.items.len;
    errdefer {
        m.texts.shrinkRetainingCapacity(lines);
        m.kinds.shrinkRetainingCapacity(lines);
        m.symbols.shrinkRetainingCapacity(symbols);
    }
    try m.addBreak();
    var nowhere: Io.Writer.Discarding = .init(&.{});
    var recorder: Recorder(@TypeOf(context)) = .{ .moved = m, .context = context };
    unified.writeUnified(&nowhere.writer, diff, .{ .hunks = options }, &recorder) catch |err| switch (err) {
        error.WriteFailed => aegis.assert.never("the recorder writes nothing"),
        error.OutOfMemory, error.InputTooLarge => |e| return e,
    };
}

/// Add one removed or added line, for a caller that writes its diffs another
/// way.
pub fn addLine(m: *Moved, kind: Kind, text: []const u8) AddError!void {
    if (m.texts.items.len == std.math.maxInt(u32)) return error.InputTooLarge;
    try m.texts.ensureUnusedCapacity(m.gpa, 1);
    try m.kinds.ensureUnusedCapacity(m.gpa, 1);
    try m.symbols.append(m.gpa, @intCast(m.texts.items.len)); // safe: checked above
    m.texts.appendAssumeCapacity(text[0 .. text.len - @intFromBool(std.mem.endsWith(u8, text, "\n"))]);
    m.kinds.appendAssumeCapacity(kind);
}

/// Say that something else stands here, a context line or a header: no block
/// goes on over it.
pub fn addBreak(m: *Moved) Allocator.Error!void {
    const symbols = m.symbols.items;
    if (symbols.len != 0 and symbols[symbols.len - 1] != null) try m.symbols.append(m.gpa, null);
}

fn Recorder(comptime Context: type) type {
    return struct {
        moved: *Moved,
        context: Context,

        pub fn heading(r: *const @This(), line: []const u8) ?[]const u8 {
            return hunks.headingOf(r.context, line);
        }

        pub fn ignore(r: *const @This(), line: []const u8) bool {
            return if (comptime std.meta.hasMethod(Context, "ignore")) r.context.ignore(line) else false;
        }

        pub fn paint(r: *@This(), _: *Io.Writer, line: unified.UnifiedLine) AddError!void {
            switch (line.kind) {
                .old => try r.moved.addLine(.old, line.text),
                .new => try r.moved.addLine(.new, line.text),
                else => try r.moved.addBreak(),
            }
        }
    };
}

/// Find the lines that moved among those added: a mark for each, in their
/// order. The marks are valid until the next call; the lines stay, for
/// another search or more diffs.
pub fn find(m: *Moved, options: Options) FindError![]const Mark {
    const gpa = m.gpa;
    try m.marks.resize(gpa, m.texts.items.len);
    @memset(m.marks.items, .{});
    if (m.marks.items.len == 0) return m.marks.items;
    try m.scratch.classify(gpa, m.texts.items, options.same);
    try m.scratch.link(gpa, m.kinds.items, m.symbols.items);
    var search: moving.Search = .{
        .gpa = gpa,
        .options = options,
        .symbols = m.symbols.items,
        .kinds = m.kinds.items,
        .marks = m.marks.items,
        .scratch = &m.scratch,
    };
    try search.run();
    if (!options.every_line) search.dim();
    return m.marks.items;
}
