//! Word differences as text: `git diff --word-diff`, byte for byte. The
//! removed and added lines of a change are gathered until the next context
//! line, hunk or end and written as one text, the new one, with what was
//! removed from it and added to it between marks (`diff_words_show` and
//! `fn_out_consume` in git's diff.c).

const std = @import("std");
const Io = std.Io;
const Differ = @import("Differ.zig");
const Diff = @import("script.zig").Diff;
const hunks = @import("hunks.zig");
const core = @import("core.zig");
const refine = @import("refine.zig");
const unified = @import("unified.zig");
const UnifiedLine = unified.UnifiedLine;

/// How a word difference is marked.
pub const WordStyle = enum {
    /// `[-removed-]{+added+}` in the lines of the new text: git's
    /// `--word-diff=plain`.
    plain,
    /// A line for every piece, after a space, `-` or `+`, and `~` for the end
    /// of a line of the text: git's `--word-diff=porcelain`.
    porcelain,
};

pub const WordOptions = struct {
    style: WordStyle = .plain,
    /// The hunks, headings and file lines around the words, as
    /// `writeUnified` writes them. git keeps the mark of a blank context line
    /// here, so `suppress_blank_empty` does nothing.
    unified: unified.UnifiedOptions = .{},
    /// As `RefineOptions.stop`, for the words of one change after the other.
    stop: ?*const core.Stop = null,
    /// As `RefineOptions.io`.
    io: ?Io = null,
};

/// A piece of a word difference, as `writeWord` writes it: what a caller's
/// `paintWord` is handed. No piece crosses the end of a line, and the ends of
/// lines are no piece: they are written between them.
pub const WordPiece = struct {
    kind: Kind,
    text: []const u8,
    /// What `style` writes before and after the text, which may be empty.
    prefix: []const u8,
    suffix: []const u8,

    pub const Kind = enum {
        /// A line of context, without its newline.
        context,
        /// Text of a changed line both sides have, as the new side has it.
        same,
        old,
        new,
    };
};

/// What `writeWords` fails with given a context of type `Context`: memory,
/// the caller's task canceled, the writer's error, and whatever the context's
/// `paint` and `paintWord` return.
pub fn WordError(comptime Context: type) type {
    const Error = refine.Error || unified.WriteError(Context);
    if (!std.meta.hasMethod(Context, "paintWord")) return Error;
    const Self = switch (@typeInfo(Context)) {
        .pointer => |p| p.child,
        else => Context,
    };
    const Return = @typeInfo(@TypeOf(Self.paintWord)).@"fn".return_type.?;
    return Error || @typeInfo(Return).error_union.error_set;
}

/// Write a piece plainly, between its marks: what a painter writes for the
/// pieces it leaves uncoloured.
pub fn writeWord(w: *Io.Writer, piece: WordPiece) Io.Writer.Error!void {
    try w.writeAll(piece.prefix);
    try w.writeAll(piece.text);
    try w.writeAll(piece.suffix);
}

/// Write `diff` as a word diff, as git prints one. `cut` makes the words:
/// `Tokens.spaced` those of git's default, a caller's own what a
/// `--word-diff-regex` would match; a newline is in no word. The words are
/// diffed through `d`, which `diff` may come from. `context` is the caller's,
/// `.{}` for none, with the methods `writeUnified` takes, of which `paint` is
/// handed the file and hunk lines, and
///
/// - `paintWord(w: *Io.Writer, piece: WordPiece) !void`, handed every piece
///   of a line and writing it in place of `writeWord`: how a caller colours
///   one, or replaces the marks, as git's `--color-words` does.
pub fn writeWords(w: *Io.Writer, d: *Differ, diff: Diff, options: WordOptions, cut: anytype, context: anytype) WordError(@TypeOf(context))!void {
    var painter: Painter(@TypeOf(cut), @TypeOf(context)) = .{ .d = d, .diff = diff, .options = options, .cut = cut, .context = context };
    try unified.writeUnified(w, diff, options.unified, &painter);
    try painter.show(w);
}

/// A run of lines of one side.
const Run = struct { start: u32 = 0, len: u32 = 0 };

/// What `writeUnified` hands the lines to.
fn Painter(comptime Cut: type, comptime Context: type) type {
    return struct {
        d: *Differ,
        diff: Diff,
        options: WordOptions,
        cut: Cut,
        context: Context,
        /// The lines removed and added since the last context line.
        old: Run = .{},
        new: Run = .{},

        const Self = @This();
        const Error = WordError(Context);

        pub fn heading(p: *const Self, line: []const u8) ?[]const u8 {
            return hunks.headingOf(p.context, line);
        }

        pub fn ignore(p: *const Self, line: []const u8) bool {
            return if (comptime std.meta.hasMethod(Context, "ignore")) p.context.ignore(line) else false;
        }

        pub fn paint(p: *Self, w: *Io.Writer, line: UnifiedLine) Error!void {
            switch (line.kind) {
                .old_file, .new_file, .hunk => {
                    try p.show(w);
                    if (comptime std.meta.hasMethod(Context, "paint")) return p.context.paint(w, line);
                    return unified.writeLine(w, line);
                },
                .old, .new => {
                    const run = if (line.kind == .old) &p.old else &p.new;
                    if (run.len == 0) run.start = line.number;
                    run.len += 1;
                },
                // Every line is written with its end.
                .incomplete => {},
                .context => {
                    try p.show(w);
                    const whole = line.text.len != 0 and line.text[line.text.len - 1] == '\n';
                    const text = line.text[0 .. line.text.len - @intFromBool(whole)];
                    const porcelain = p.options.style == .porcelain;
                    if (porcelain or text.len != 0) try p.write(w, .{ .kind = .context, .text = text, .prefix = if (porcelain) " " else "", .suffix = "" });
                    try w.writeAll(if (porcelain) "\n~\n" else "\n");
                },
            }
        }

        /// Write the lines gathered, and gather anew.
        fn show(p: *Self, w: *Io.Writer) Error!void {
            const old = p.old;
            const new = p.new;
            p.old = .{};
            p.new = .{};
            if (old.len == 0 and new.len == 0) return;
            const in: refine.Input = .{
                .gpa = p.d.gpa,
                .core = &p.d.scratch,
                .buffers = &p.d.refine_buffers,
                .old = .ofLines(p.diff.old, old.start, old.len),
                .new = .ofLines(p.diff.new, new.start, new.len),
                .options = .{ .algorithm = .myers, .stop = p.options.stop, .io = p.options.io },
                .as_words = true,
            };
            // Removed lines alone are marked whole, the space in them too.
            if (new.len == 0) return p.lines(w, .old, in.old.text[in.old.from..in.old.to], true);
            try refine.tokenDiff(in, p.cut);
            var at = in.new.from;
            for (refine.byteChanges(in)) |c| {
                try p.lines(w, .same, in.new.text[at..c.new_start], false);
                try p.lines(w, .old, in.old.text[c.old_start..][0..c.old_len], false);
                try p.lines(w, .new, in.new.text[c.new_start..][0..c.new_len], false);
                at = c.new_start + c.new_len;
            }
            try p.lines(w, .same, in.new.text[at..in.new.to], true);
        }

        /// `text` a line at a time between the marks of `kind`: git's
        /// `fn_out_diff_words_write_helper`. With `last`, the text is the end
        /// of a line, whether or not it has a newline.
        fn lines(p: *Self, w: *Io.Writer, kind: WordPiece.Kind, text: []const u8, last: bool) Error!void {
            const newline = if (p.options.style == .porcelain) "~\n" else "\n";
            const marks: [2][]const u8 = switch (p.options.style) {
                .plain => switch (kind) {
                    .old => .{ "[-", "-]" },
                    .new => .{ "{+", "+}" },
                    .same, .context => .{ "", "" },
                },
                .porcelain => switch (kind) {
                    .old => .{ "-", "\n" },
                    .new => .{ "+", "\n" },
                    .same, .context => .{ " ", "\n" },
                },
            };
            var rest = text;
            while (rest.len != 0) {
                const end = std.mem.findScalar(u8, rest, '\n');
                const part = rest[0 .. end orelse rest.len];
                if (part.len != 0) try p.write(w, .{ .kind = kind, .text = part, .prefix = marks[0], .suffix = marks[1] });
                const at = end orelse break;
                try w.writeAll(newline);
                rest = rest[at + 1 ..];
                if (rest.len == 0) return;
            }
            if (last) try w.writeAll(newline);
        }

        fn write(p: *Self, w: *Io.Writer, piece: WordPiece) Error!void {
            if (comptime std.meta.hasMethod(Context, "paintWord")) return p.context.paintWord(w, piece);
            return writeWord(w, piece);
        }
    };
}
