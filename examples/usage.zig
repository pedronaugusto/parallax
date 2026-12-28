const std = @import("std");
const parallax = @import("parallax");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    // --- README:usage ---
    // One workspace for many diffs: once warm it allocates nothing.
    var differ: parallax.Differ = .init(gpa);
    defer differ.deinit();
    const diff = try differ.lines("a\nb\nc\n", "a\nB\nc\nd\n", .{ .algorithm = .histogram });
    std.debug.assert(diff.changes.len == 2);
    std.debug.assert(diff.stat().added == 2);
    // The unified body, as `git diff` prints it.
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try parallax.writeUnified(&out.writer, diff, .{ .function_names = true }, .{});
    std.debug.assert(std.mem.eql(u8, out.written(), "@@ -1,3 +1,4 @@\n a\n-b\n+B\n c\n+d\n"));
    // --- README:usage ---
    try merging(gpa);
    try refining(gpa);
    try beside(gpa);
    try wording(gpa);
    try moving(gpa);
    try patching(gpa);
    try mergingPatch(gpa);
    try reversing(gpa);
}

fn merging(gpa: std.mem.Allocator) !void {
    // --- README:merge ---
    var differ: parallax.Differ = .init(gpa);
    defer differ.deinit();
    const m = try differ.merge("one\nbase\nend\n", "one\nours\nend\n", "one\ntheirs\nend\n", .{ .style = .diff3 });
    std.debug.assert(m.conflicts == 1);
    for (m.regions) |region| switch (region.kind) {
        .conflict => std.debug.assert(region.ours.start == 1),
        else => {},
    };
    // The text `git merge-file --diff3` writes.
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try parallax.merge.write(&out.writer, m, .{ .labels = .{ .ours = "HEAD", .base = "base", .theirs = "topic" } });
    std.debug.assert(std.mem.startsWith(u8, out.written(), "one\n<<<<<<< HEAD\nours\n||||||| base\nbase\n=======\ntheirs\n>>>>>>> topic\n"));
    // --- README:merge ---
}

fn refining(gpa: std.mem.Allocator) !void {
    // --- README:refine ---
    var differ: parallax.Differ = .init(gpa);
    defer differ.deinit();
    const old = "let total = sum(a, b);\n";
    const new = "let total = sum(a, c);\n";
    const diff = try differ.lines(old, new, .{});
    // Which words of a changed line differ, as spans that never cross a line.
    const refined = try differ.refine(diff, diff.changes[0], .{}, parallax.Tokens.words);
    for (refined.new) |span| {
        if (span.changed) std.debug.assert(std.mem.eql(u8, new[span.start..][0..span.len], "c"));
    }
    // Two whole texts by tokens of one's own: here, the fields between commas.
    const Fields = struct {
        pub fn next(_: @This(), text: []const u8, from: usize) ?parallax.Token {
            const start = std.mem.findNonePos(u8, text, from, ",") orelse return null;
            return .{ .start = start, .end = std.mem.findScalarPos(u8, text, start, ',') orelse text.len };
        }
    };
    const record = "1,New York,2";
    const edits = (try differ.tokens(record, "1,New Haven,2", .{}, Fields{})).changes;
    std.debug.assert(edits.len == 1);
    std.debug.assert(std.mem.eql(u8, record[edits[0].old_start..][0..edits[0].old_len], "New York"));
    // Any sequence diffs once interned: here, words.
    var interner: parallax.Interner([]const u8, std.hash_map.StringContext) = .init(gpa, .{});
    defer interner.deinit();
    var a: [3]parallax.ClassId = undefined;
    var b: [3]parallax.ClassId = undefined;
    try interner.internSlice(&.{ "red", "green", "blue" }, &a);
    try interner.internSlice(&.{ "red", "yellow", "blue" }, &b);
    const changes = try differ.sequences(&a, &b, .{ .classes = interner.classes() }, .{});
    std.debug.assert(changes.len == 1);
    std.debug.assert(changes[0].old_start == 1);
    // --- README:refine ---
}

fn beside(gpa: std.mem.Allocator) !void {
    // --- README:rows ---
    var differ: parallax.Differ = .init(gpa);
    defer differ.deinit();
    const old = "sum(a, b)\nend\n";
    const new = "// add\nsum(a, c)\nend\n";
    const diff = try differ.lines(old, new, .{});
    var rows = differ.rows(diff, diff.whole(), .{}, parallax.Tokens.words);
    while (try rows.next()) |row| {
        // The note stands alone, and the edited line beside what it was.
        if (row.new == 0) std.debug.assert(row.old == null);
        if (row.new == 1) std.debug.assert(row.old == 0);
        for (row.new_spans) |span| {
            if (span.changed and row.old != null) std.debug.assert(std.mem.eql(u8, new[span.start..][0..span.len], "c"));
        }
    }
    // --- README:rows ---
}

fn wording(gpa: std.mem.Allocator) !void {
    // --- README:words ---
    var differ: parallax.Differ = .init(gpa);
    defer differ.deinit();
    const diff = try differ.lines("the cat sat\n", "the old dog sat\n", .{});
    // As `git diff --word-diff` prints it.
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try parallax.writeWords(&out.writer, &differ, diff, .{}, parallax.Tokens.spaced, .{});
    std.debug.assert(std.mem.eql(u8, out.written(), "@@ -1 +1 @@\nthe [-cat-]{+old dog+} sat\n"));
    // --- README:words ---
}

fn moving(gpa: std.mem.Allocator) !void {
    // --- README:moved ---
    var differ: parallax.Differ = .init(gpa);
    defer differ.deinit();
    const diff = try differ.lines(
        "first(one, two, three, four);\nkept\n",
        "kept\nfirst(one, two, three, four);\n",
        .{},
    );
    var moved: parallax.Moved = .init(gpa);
    defer moved.deinit();
    // Every diff that is written, with the hunks it is written with.
    try moved.addDiff(diff, .{}, .{});
    const marks = try moved.find(.{});
    // The first line written is the removed one, and it went to the second.
    std.debug.assert(marks.len == 2);
    std.debug.assert(marks[0].counterpart == 1);
    // --- README:moved ---
}

fn patching(gpa: std.mem.Allocator) !void {
    // --- README:patch ---
    const text =
        \\--- a/notes.txt
        \\+++ b/notes.txt
        \\@@ -2,3 +2,3 @@
        \\ two
        \\-three
        \\+THREE
        \\ four
        \\
    ;
    var patch = try parallax.patch.parse(gpa, text, .{});
    defer patch.deinit();
    // The base has gained a line at the top: the hunk applies one line on.
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var results: [1]parallax.patch.HunkResult = undefined;
    try parallax.patch.apply(gpa, &out.writer, "zero\none\ntwo\nthree\nfour\n", patch.files[0], .{ .fuzz = 2 }, &results);
    std.debug.assert(std.mem.eql(u8, out.written(), "zero\none\ntwo\nTHREE\nfour\n"));
    std.debug.assert(results[0].applied.offset == 1);
    // --- README:patch ---
}

fn mergingPatch(gpa: std.mem.Allocator) !void {
    // --- README:patch-merge ---
    const text =
        \\--- a/notes.txt
        \\+++ b/notes.txt
        \\@@ -1,3 +1,3 @@
        \\ one
        \\-two
        \\+TWO
        \\ three
        \\
    ;
    var patch = try parallax.patch.parse(gpa, text, .{});
    defer patch.deinit();
    // The line the hunk changes was changed here too.
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const conflicts = try parallax.patch.merge(gpa, &out.writer, "one\n2\nthree\n", patch.files[0], .{}, null);
    std.debug.assert(conflicts == 1);
    std.debug.assert(std.mem.eql(u8, out.written(),
        \\one
        \\<<<<<<< ours
        \\2
        \\=======
        \\TWO
        \\>>>>>>> theirs
        \\three
        \\
    ));
    // --- README:patch-merge ---
}

fn reversing(gpa: std.mem.Allocator) !void {
    // --- README:git-patch ---
    const text =
        \\diff --git a/notes.txt b/log.txt
        \\similarity index 50%
        \\rename from notes.txt
        \\rename to log.txt
        \\--- a/notes.txt
        \\+++ b/log.txt
        \\@@ -1,2 +1,2 @@
        \\ one
        \\-two
        \\+TWO
        \\
    ;
    var patch = try parallax.patch.parse(gpa, text, .{});
    defer patch.deinit();
    // What git's lines before the hunks say.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const header = (try parallax.patch.gitHeader(arena.allocator(), patch.files[0], .{})).?;
    std.debug.assert(header.kind == .rename);
    std.debug.assert(std.mem.eql(u8, header.new_name.?, "log.txt"));
    // The patch as it was, and as `git diff -R` prints it.
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try parallax.patch.write(&out.writer, patch, .{});
    std.debug.assert(std.mem.eql(u8, out.written(), text));
    out.clearRetainingCapacity();
    try parallax.patch.write(&out.writer, patch, .{ .reverse = true });
    std.debug.assert(std.mem.startsWith(u8, out.written(), "diff --git b/log.txt a/notes.txt\n"));
    std.debug.assert(std.mem.endsWith(u8, out.written(), " one\n-TWO\n+two\n"));
    // --- README:git-patch ---
}
