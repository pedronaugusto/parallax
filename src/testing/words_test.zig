//! Word differences as text, against what git printed (`testdata/git-2.56/`),
//! and by a caller's painter.

const std = @import("std");
const Io = std.Io;
const expect = @import("shakedown").expect;
const shakedown = @import("shakedown");
const parallax = @import("../parallax.zig");
const corpus = @import("corpus.zig");
const support = @import("support.zig");
const Tokens = parallax.Tokens;

const words_corpus = @embedFile("words.corpus");

/// Which cut stands for the flags' words: git's default, or the
/// `--word-diff-regex` that matches what the cut makes of ASCII.
fn cutOf(name: []const u8) !Tokens {
    if (std.mem.eql(u8, name, "spaced")) return .spaced;
    // [A-Za-z0-9_]+|[[:blank:]]+|[^[:space:]]
    if (std.mem.eql(u8, name, "words")) return .words;
    // .
    if (std.mem.eql(u8, name, "bytes")) return .bytes;
    return error.UnknownFlag;
}

test "a word diff is what git prints, plain and porcelain, by its words and by a regex's" {
    const gpa = std.testing.allocator;
    const c = try corpus.Corpus.parse(words_corpus);
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    var it = c.records();
    var count: usize = 0;
    while (it.next()) |r| : (count += 1) {
        errdefer std.debug.print("words.corpus record {d}, flags {s}\n", .{ r.index, r.fields[0] });
        var flags = corpus.flags(r.fields[0]);
        const style = std.meta.stringToEnum(parallax.WordStyle, flags.next().?).?;
        const cut = try cutOf(flags.next().?);
        const context = try std.fmt.parseInt(u32, flags.next().?["-U".len..], 10);
        const diff = try d.lines(r.fields[1], r.fields[2], .{});
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try parallax.writeWords(&out.writer, &d, diff, .{
            .style = style,
            .unified = .{ .hunks = .{ .context = context }, .function_names = true },
        }, cut, .{});
        try std.testing.expectEqualStrings(r.fields[3], out.written());
    }
    try expect.equal(@as(usize, 360), count);
}

fn expectWords(old: []const u8, new: []const u8, options: parallax.WordOptions, context: anytype, want: []const u8) !void {
    const gpa = std.testing.allocator;
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const diff = try d.lines(old, new, .{});
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try parallax.writeWords(&out.writer, &d, diff, options, Tokens.spaced, context);
    try std.testing.expectEqualStrings(want, out.written());
}

test "a word diff by hand: marks, whitespace, and lines without an end" {
    // git diff --no-index --word-diff=plain, and =porcelain, with git 2.56.1.
    const old = "let total = sum(a, b);\nkeep\n  gone here\n";
    const new = "let total = sum(a, c);\nkeep\n  new line\nadded  words \n";
    try expectWords(old, new, .{}, .{}, "@@ -1,3 +1,4 @@\nlet total = sum(a, [-b);-]{+c);+}\nkeep\n  [-gone here-]{+new line+}\n{+added  words+} \n");
    try expectWords(old, new, .{ .style = .porcelain }, .{}, "@@ -1,3 +1,4 @@\n let total = sum(a, \n-b);\n+c);\n~\n keep\n~\n   \n-gone here\n+new line\n~\n+added  words\n  \n~\n");
    // Removed lines alone are marked with their space, added ones without.
    try expectWords("a\n", "a\n  b c\n\n", .{}, .{}, "@@ -1 +1,3 @@\na\n  {+b c+}\n\n");
    try expectWords("a\n  b c\n\n", "a\n", .{}, .{}, "@@ -1,3 +1 @@\na\n[-  b c-]\n\n");
    try expectWords("x\ny", "x\nz", .{}, .{}, "@@ -1,2 +1,2 @@\nx\n[-y-]{+z+}\n");
    try expectWords("x\ny", "x\nz", .{ .style = .porcelain }, .{}, "@@ -1,2 +1,2 @@\n x\n~\n-y\n+z\n~\n");
    try expectWords("same\n", "same\n", .{}, .{}, "");
}

/// Colours as `git diff --color --word-diff=color` has them.
const Colors = struct {
    pub fn paint(_: Colors, w: *Io.Writer, line: parallax.UnifiedLine) Io.Writer.Error!void {
        if (line.kind != .hunk) return parallax.writeLine(w, line);
        try w.print("\x1b[36m{s}\x1b[m\n", .{line.text});
    }
    pub fn paintWord(_: Colors, w: *Io.Writer, piece: parallax.WordPiece) Io.Writer.Error!void {
        switch (piece.kind) {
            .context, .same => try w.writeAll(piece.text),
            .old => try w.print("\x1b[31m{s}\x1b[m", .{piece.text}),
            .new => try w.print("\x1b[32m{s}\x1b[m", .{piece.text}),
        }
    }
};

test "a painter has every piece and the hunk lines" {
    // git diff --no-index --color --word-diff=color, with git 2.56.1.
    try expectWords("x\n\ny z\n", "x\n\ny w\n\n\nq", .{}, Colors{}, "\x1b[36m@@ -1,3 +1,6 @@\x1b[m\nx\n\ny \x1b[31mz\x1b[m\x1b[32mw\x1b[m\n\n\n\x1b[32mq\x1b[m\n");
}

/// Refuses at the first piece, and leaves out hunks of comments.
const Stops = struct {
    pub fn ignore(_: Stops, line: []const u8) bool {
        return std.mem.startsWith(u8, line, "#");
    }
    pub fn paintWord(_: Stops, _: *Io.Writer, _: parallax.WordPiece) error{Enough}!void {
        return error.Enough;
    }
};

test "a context's error comes back, and its ignored lines make no hunk" {
    try expect.failure(error.Enough, expectWords("a\n", "b\n", .{}, Stops{}, ""));
    try expectWords("#a\n", "#b\n", .{}, Stops{}, "");
}

/// Under the plain style, the text with its removals taken out is the new
/// one, a newline at its end, where all of it is shown.
fn wordsOne(_: void, case: *shakedown.Case) !void {
    const gpa = std.testing.allocator;
    var a_buf: [256]u8 = undefined;
    var b_buf: [320]u8 = undefined;
    const old = try support.drawText(case, &a_buf);
    const new = support.drawEdit(case, old, &b_buf);
    const Keeps = struct {
        old: *Io.Writer.Allocating,
        pub fn paint(_: @This(), _: *Io.Writer, _: parallax.UnifiedLine) Io.Writer.Error!void {}
        pub fn paintWord(k: @This(), w: *Io.Writer, piece: parallax.WordPiece) Io.Writer.Error!void {
            if (piece.kind == .old) return k.old.writer.writeAll(piece.text);
            try w.writeAll(piece.text);
        }
    };
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const diff = try d.lines(old, new, .{});
    if (diff.changes.len == 0 or diff.changes[diff.changes.len - 1].new_len == 0) return;
    var removed: Io.Writer.Allocating = .init(gpa);
    defer removed.deinit();
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    // Lines removed alone leave their ends behind: only changes that put
    // something in their place are looked at.
    for (diff.changes) |c| if (c.new_len == 0) return;
    const cut: Tokens = @fromBackingInt(@intCast(shakedown.gen.intRange(case.source, usize, 0, 3)));
    try parallax.writeWords(&out.writer, &d, diff, .{ .unified = .{ .hunks = .{ .context = 1000 } } }, cut, Keeps{ .old = &removed });
    try std.testing.expect(std.mem.startsWith(u8, out.written(), new));
    try expect.equal(new.len + @intFromBool(new[new.len - 1] != '\n'), out.written().len);
}

test "a word diff without its removals is the new text" {
    try shakedown.check(std.testing.allocator, {}, wordsOne, .{ .seed = 0x776f7264, .cases = 3000 });
}

fn writeOnce(gpa: std.mem.Allocator, old: []const u8, new: []const u8) !void {
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const diff = try d.lines(old, new, .{});
    var discard: Io.Writer.Discarding = .init(&.{});
    try parallax.writeWords(&discard.writer, &d, diff, .{}, Tokens.spaced, .{});
}

test "a word diff gives back what it took when memory runs out" {
    const old: []const u8 = "a b\nc d\n";
    const new: []const u8 = "a x\nc y z\n";
    try std.testing.checkAllAllocationFailures(std.testing.allocator, writeOnce, .{ old, new });
}
