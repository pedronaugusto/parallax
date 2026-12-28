//! Patches written: what `parse` read comes back byte for byte, what is
//! reversed is what `git diff -R` prints, what a patch cannot hold is refused
//! by name.

const std = @import("std");
const expect = @import("shakedown").expect;
const shakedown = @import("shakedown");
const parallax = @import("../parallax.zig");
const patch = parallax.patch;
const support = @import("support.zig");
const there = @import("git_header_test.zig").there;

/// What git 2.56.1 printed for `there` with `-R` added to its command.
const back =
    "diff --git b/a b a/a b\n" ++
    "index 73c52c3..bca70f3 100644\n" ++
    "--- b/a b\t\n" ++
    "+++ a/a b\t\n" ++
    "@@ -1 +1 @@\n" ++
    "-Q\n" ++
    "+q\n" ++
    "diff --git b/bin a/bin\n" ++
    "index 659b72404b70ab54da8f878f31930baac622ca49..1a23e4be731d2f539deeea324686d000ccdfbfcd 100644\n" ++
    "GIT binary patch\n" ++
    "literal 4\n" ++
    "LcmYdfNa6wj0#*Rd\n" ++
    "\n" ++
    "literal 4\n" ++
    "LcmYdfNag|n0$2dg\n" ++
    "\n" ++
    "diff --git \"b/caf\\303\\251\" \"a/caf\\303\\251\"\n" ++
    "index e556b83..4ae8ef0 100644\n" ++
    "--- \"b/caf\\303\\251\"\n" ++
    "+++ \"a/caf\\303\\251\"\n" ++
    "@@ -1 +1 @@\n" ++
    "-w\n" ++
    "+u\n" ++
    "diff --git b/cp a/cp\n" ++
    "index 486707c..e649d90 100644\n" ++
    "--- b/cp\n" ++
    "+++ a/cp\n" ++
    "@@ -2,4 +2,3 @@ c1\n" ++
    " c2\n" ++
    " c3\n" ++
    " c4\n" ++
    "-c5\n" ++
    "diff --git b/created a/created\n" ++
    "deleted file mode 100644\n" ++
    "index 3e5126c..0000000\n" ++
    "--- b/created\n" ++
    "+++ /dev/null\n" ++
    "@@ -1 +0,0 @@\n" ++
    "-new\n" ++
    "\\ No newline at end of file\n" ++
    "diff --git b/empty a/empty\n" ++
    "deleted file mode 100644\n" ++
    "index e69de29..0000000\n" ++
    "diff --git b/gone a/gone\n" ++
    "new file mode 100644\n" ++
    "index 0000000..587be6b\n" ++
    "--- /dev/null\n" ++
    "+++ a/gone\n" ++
    "@@ -0,0 +1 @@\n" ++
    "+x\n" ++
    "diff --git b/m a/m\n" ++
    "old mode 100755\n" ++
    "new mode 100644\n" ++
    "index 399d6fe..17ab372\n" ++
    "--- b/m\n" ++
    "+++ a/m\n" ++
    "@@ -1 +1 @@\n" ++
    "-mo\n" ++
    "+mode\n" ++
    "diff --git b/new.txt a/old.txt\n" ++
    "similarity index 75%\n" ++
    "rename from new.txt\n" ++
    "rename to old.txt\n" ++
    "index b80f223..b2f931a 100644\n" ++
    "--- b/new.txt\n" ++
    "+++ a/old.txt\n" ++
    "@@ -1,5 +1,5 @@\n" ++
    " one\n" ++
    " two\n" ++
    "-THREE\n" ++
    "+three\n" ++
    " four\n" ++
    " five\n";

/// `text` parsed and written with `options`.
fn expectWrites(text: []const u8, options: patch.WriteOptions, want: []const u8) !void {
    const gpa = std.testing.allocator;
    var p = try patch.parse(gpa, text, .{});
    defer p.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try patch.write(&out.writer, p, options);
    try std.testing.expectEqualStrings(want, out.written());
}

/// `text` parsed, and refused by `write` before it writes a byte.
fn expectRefused(text: []const u8, options: patch.WriteOptions, want: patch.WriteError) !void {
    var p = try patch.parse(std.testing.allocator, text, .{});
    defer p.deinit();
    try expectFileRefused(p.files[0], options, want);
}

fn expectFileRefused(file: patch.File, options: patch.WriteOptions, want: patch.WriteError) !void {
    var buffer: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try expect.failure(want, patch.writeFile(&w, file, options));
    try expect.equal(@as(usize, 0), w.buffered().len);
}

test "what git prints is written as it was, and reversed as git reverses it" {
    try expectWrites(there, .{}, there);
    try expectWrites(back, .{}, back);
    try expectWrites(there, .{ .reverse = true }, back);
    try expectWrites(back, .{ .reverse = true }, there);
}

test "bytes no field holds are written as they were" {
    for ([_][]const u8{
        "",
        "no patch at all",
        "From: a mail\n\n---\n f | 2 +-\n\ndiff --git a/f b/f\n--- a/f\t2026-12-28 10:00\n+++ b/f\n@@ -1,1 +1,1 @@ fn x\r\n-a\n+b\n-- \n2.56.1\n",
        "--- a\r\n+++ b\r\n@@ -1,3 +1,3 @@\r\n\n-a\r\n+b\r\n\tc\n",
        "--- a\n+++ b\n@@ -1 +1 @@\n-a\n\\ Kein Zeilenumbruch\n+b\n\\ Kein Zeilenumbruch",
        "diff --git a/f b/f\nold mode 100644\nnew mode 100755",
        "--- a\n+++ b",
        "@@ -1 +1 @@\n-a\n+b\n",
    }) |text| try expectWrites(text, .{}, text);
}

test "a reversed patch keeps headings and times, and has what it removes first" {
    try expectWrites(
        "--- a\told\n+++ b\tnew\n@@ -1,3 +7,3 @@ fn x\r\n-a\n+A\n-b\n+B\n c\n\\ No newline at end of file\n",
        .{ .reverse = true },
        "--- b\tnew\n+++ a\told\n@@ -7,3 +1,3 @@ fn x\r\n-A\n-B\n+a\n+b\n c\n\\ No newline at end of file\n",
    );
    // What follows a text that ended without a newline starts a line.
    try expectWrites("--- a\n+++ b", .{ .reverse = true }, "--- b\n+++ a\n");
    // `git diff --cached` of two binary files prints this line, and with -R
    // the names the other way round.
    try expectWrites(
        "diff --git a/bin b/bin\nindex 1a23e4b..659b724 100644\nBinary files a/bin and b/bin differ\n",
        .{ .reverse = true },
        "diff --git b/bin a/bin\nindex 659b724..1a23e4b 100644\nBinary files b/bin and a/bin differ\n",
    );
    try expectWrites(
        "diff --git a/bin b/bin\nnew file mode 100644\nindex 0000000..659b724\nBinary files /dev/null and b/bin differ\n",
        .{ .reverse = true },
        "diff --git b/bin a/bin\ndeleted file mode 100644\nindex 659b724..0000000\nBinary files b/bin and /dev/null differ\n",
    );
}

test "the two names of a git line part where the other lines say, or where they are one name" {
    // Each as printed by git, without the lines that do not matter here.
    for ([_][2][]const u8{
        .{ "diff --git a b a b\n--- a b\t\n+++ a b\t\n", "diff --git a b a b\n--- a b\t\n+++ a b\t\n" },
        .{ "diff --git m m\nold mode 100644\nnew mode 100755\n", "diff --git m m\nold mode 100755\nnew mode 100644\n" },
        .{ "diff --git a/x b/a/y b/y\nrename from x b/a/y\nrename to y\n", "diff --git b/y a/x b/a/y\nrename from y\nrename to x b/a/y\n" },
        .{ "diff --git a/a b/b\nrename from a\nrename to b\n", "diff --git b/b a/a\nrename from b\nrename to a\n" },
        .{ "diff --git a a/b\nrename from a\nrename to a/b\n", "diff --git a/b a\nrename from a/b\nrename to a\n" },
        .{ "diff --git a/q \"b/q\\t\"\nrename from q\nrename to \"q\\t\"\n", "diff --git \"b/q\\t\" a/q\nrename from \"q\\t\"\nrename to q\n" },
    }) |pair| {
        try expectWrites(pair[0], .{ .reverse = true }, pair[1]);
        try expectWrites(pair[1], .{ .reverse = true }, pair[0]);
    }
}

test "a header with no way back is refused before a byte is written" {
    for ([_][]const u8{
        "diff --git a/f b/g\nsimilarity index 100%\ncopy from f\ncopy to g\n",
        "diff --git a/f b/f\nindex 1..2 100644\nGIT binary patch\nliteral 4\nLcmYdfNag|n0$2dg\n\n",
        "diff --git a/f b/f\nindex 1..2 100644\nGIT binary patch\nliteral 4\nLcmYdfNag|n0$2dg\n",
        "diff --git a/f b/g\nold mode 100644\nnew mode 100755\n",
        "diff --git a/f b/f\nold mode 100644\n",
        "diff --git a/f b/f\nindex 12\n",
        "diff --git a/f b/f\nnew file mode 100644\nnew file mode 100644\n",
        "diff --git a/f b/f\nBinary files a/f and b/g differ\n",
        "diff --git \n",
        "diff --cc f\nindex 1,2..3\n--- a/f\n+++ b/f\n@@@ -1,1 -1,1 +1,1 @@@\n",
    }) |text| {
        try expectWrites(text, .{}, text);
        try expectRefused(text, .{ .reverse = true }, error.IrreversibleHeader);
    }
}

const kept: patch.Line = .{ .kind = .context, .text = "k\n", .no_newline = false };

fn hunkOf(lines: []const patch.Line, old_len: u32, new_len: u32, heading: []const u8) patch.Hunk {
    return .{ .old_start = 1, .old_len = old_len, .new_start = 1, .new_len = new_len, .heading = heading, .lines = lines };
}

test "a built patch is written as git writes one, and reads back" {
    const lines = [_]patch.Line{
        .{ .kind = .removed, .text = "a\n", .no_newline = false },
        .{ .kind = .added, .text = "", .no_newline = true },
    };
    const files = [_]patch.File{
        .{
            .header = &.{"diff --git a/x y b/x y"},
            .old_name = "a/x y",
            .new_name = "b/x y",
            .hunks = &.{ hunkOf(&.{ kept, kept }, 2, 2, "fn x"), hunkOf(&lines, 1, 1, "") },
        },
        .{ .header = &.{}, .old_name = "c", .new_name = "/dev/null", .hunks = &.{} },
    };
    const want = "diff --git a/x y b/x y\n--- a/x y\t\n+++ b/x y\t\n@@ -1,2 +1,2 @@ fn x\n k\n k\n" ++
        "@@ -1 +1 @@\n-a\n+\n\\ No newline at end of file\n--- c\n+++ /dev/null\n";
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (files) |file| try patch.writeFile(&out.writer, file, .{});
    try std.testing.expectEqualStrings(want, out.written());
    try expectWrites(want, .{}, want);
}

test "a part that was changed is written from its fields, and its neighbours as they were" {
    const gpa = std.testing.allocator;
    const text = "--- a\ttime\n+++ b\n@@ -1,1 +1,1 @@\n-a\n+b\n@@ -9,1 +9,1 @@\n-c\n+d\n\\ marked\n";
    var p = try patch.parse(gpa, text, .{});
    defer p.deinit();
    var hunks = p.files[0].hunks[0..2].*;
    hunks[0].new_start = 2;
    var file = p.files[0];
    file.hunks = &hunks;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try patch.writeFile(&out.writer, file, .{});
    try std.testing.expectEqualStrings("--- a\ttime\n+++ b\n@@ -1 +2 @@\n-a\n+b\n@@ -9,1 +9,1 @@\n-c\n+d\n\\ marked\n", out.written());
    out.clearRetainingCapacity();
    file.old_name = "z";
    try patch.writeFile(&out.writer, file, .{});
    try std.testing.expectEqualStrings("--- z\n+++ b\n@@ -1 +2 @@\n-a\n+b\n@@ -9,1 +9,1 @@\n-c\n+d\n\\ marked\n", out.written());
    // A patch whose last file is gone has no text to end in the middle of.
    p.files = p.files[0..0];
    out.clearRetainingCapacity();
    try patch.write(&out.writer, p, .{});
    try std.testing.expectEqualStrings("", out.written());
}

test "what a patch cannot hold is refused by name" {
    const plain: patch.File = .{ .header = &.{}, .old_name = "a", .new_name = "b", .hunks = &.{} };
    for ([_]struct { patch.Hunk, patch.WriteError }{
        .{ hunkOf(&.{kept}, 1, 2, ""), error.HunkLengthMismatch },
        .{ hunkOf(&.{kept}, 1, 1, "x\ny"), error.InvalidHeading },
        .{ hunkOf(&.{kept}, 1, 1, "x\r"), error.InvalidHeading },
        .{ hunkOf(&.{.{ .kind = .context, .text = "k", .no_newline = false }}, 1, 1, ""), error.InvalidLine },
        .{ hunkOf(&.{.{ .kind = .context, .text = "k\n", .no_newline = true }}, 1, 1, ""), error.InvalidLine },
        .{ hunkOf(&.{.{ .kind = .context, .text = "k\nl\n", .no_newline = false }}, 1, 1, ""), error.InvalidLine },
    }) |case| {
        var file = plain;
        file.hunks = &.{case[0]};
        try expectFileRefused(file, .{}, case[1]);
    }
    for ([_][]const u8{ "x\ty", "x\ny", "x\r" }) |name| {
        var file = plain;
        file.new_name = name;
        try expectFileRefused(file, .{}, error.InvalidName);
    }
    var one = plain;
    one.new_name = null;
    try expectFileRefused(one, .{}, error.InvalidName);
    for ([_][]const []const u8{ &.{"x\ny"}, &.{"@@ -1 +1 @@"}, &.{ "--- a", "+++ b" }, &.{ "diff a", "diff b" } }) |header| {
        var file = plain;
        file.header = header;
        try expectFileRefused(file, .{}, error.InvalidHeader);
    }
    try expectFileRefused(.{ .header = &.{"x"}, .old_name = null, .new_name = null, .hunks = &.{} }, .{}, error.InvalidHeader);
    // Two files that would be read as one.
    var p = try patch.parse(std.testing.allocator, "", .{});
    defer p.deinit();
    p.files = &.{ .{ .header = &.{"diff --git a b"}, .old_name = null, .new_name = null, .hunks = &.{} }, plain };
    var buffer: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try expect.failure(error.InvalidHeader, patch.write(&w, p, .{}));
    var none: [3]u8 = undefined;
    w = .fixed(&none);
    try expect.failure(error.WriteFailed, patch.writeFile(&w, plain, .{}));
}

test "a long git line is split in one pass over it" {
    // As many places to part as bytes, each with a slash where its second
    // name would start: 60 thousand squared would not end.
    const gpa = std.testing.allocator;
    const half = 30_000;
    const text = try gpa.alloc(u8, "diff --git a/".len + 2 * half + 1);
    defer gpa.free(text);
    @memcpy(text[0.."diff --git a/".len], "diff --git a/");
    @memset(text["diff --git a/".len..][0..half], ' ');
    @memset(text["diff --git a/".len + half ..][0..half], '/');
    text[text.len - 1] = '\n';
    try expectRefused(text, .{ .reverse = true }, error.IrreversibleHeader);
}

test "any patch-shaped text is written as it was read" {
    try shakedown.check(std.testing.allocator, {}, support.parseOne, .{ .seed = 0x77726974, .cases = 3000 });
}
