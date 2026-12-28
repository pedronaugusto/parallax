//! git's header lines read in fields: over what git prints, and where `git
//! apply` refuses one.

const std = @import("std");
const expect = @import("shakedown").expect;
const parallax = @import("../parallax.zig");
const patch = parallax.patch;

/// What git 2.56.1 printed for `git diff --cached -M --binary`, with
/// GIT_CONFIG_GLOBAL and GIT_CONFIG_SYSTEM at /dev/null.
pub const there =
    "diff --git a/a b b/a b\n" ++
    "index bca70f3..73c52c3 100644\n" ++
    "--- a/a b\t\n" ++
    "+++ b/a b\t\n" ++
    "@@ -1 +1 @@\n" ++
    "-q\n" ++
    "+Q\n" ++
    "diff --git a/bin b/bin\n" ++
    "index 1a23e4be731d2f539deeea324686d000ccdfbfcd..659b72404b70ab54da8f878f31930baac622ca49 100644\n" ++
    "GIT binary patch\n" ++
    "literal 4\n" ++
    "LcmYdfNag|n0$2dg\n" ++
    "\n" ++
    "literal 4\n" ++
    "LcmYdfNa6wj0#*Rd\n" ++
    "\n" ++
    "diff --git \"a/caf\\303\\251\" \"b/caf\\303\\251\"\n" ++
    "index 4ae8ef0..e556b83 100644\n" ++
    "--- \"a/caf\\303\\251\"\n" ++
    "+++ \"b/caf\\303\\251\"\n" ++
    "@@ -1 +1 @@\n" ++
    "-u\n" ++
    "+w\n" ++
    "diff --git a/cp b/cp\n" ++
    "index e649d90..486707c 100644\n" ++
    "--- a/cp\n" ++
    "+++ b/cp\n" ++
    "@@ -2,3 +2,4 @@ c1\n" ++
    " c2\n" ++
    " c3\n" ++
    " c4\n" ++
    "+c5\n" ++
    "diff --git a/created b/created\n" ++
    "new file mode 100644\n" ++
    "index 0000000..3e5126c\n" ++
    "--- /dev/null\n" ++
    "+++ b/created\n" ++
    "@@ -0,0 +1 @@\n" ++
    "+new\n" ++
    "\\ No newline at end of file\n" ++
    "diff --git a/empty b/empty\n" ++
    "new file mode 100644\n" ++
    "index 0000000..e69de29\n" ++
    "diff --git a/gone b/gone\n" ++
    "deleted file mode 100644\n" ++
    "index 587be6b..0000000\n" ++
    "--- a/gone\n" ++
    "+++ /dev/null\n" ++
    "@@ -1 +0,0 @@\n" ++
    "-x\n" ++
    "diff --git a/m b/m\n" ++
    "old mode 100644\n" ++
    "new mode 100755\n" ++
    "index 17ab372..399d6fe\n" ++
    "--- a/m\n" ++
    "+++ b/m\n" ++
    "@@ -1 +1 @@\n" ++
    "-mode\n" ++
    "+mo\n" ++
    "diff --git a/old.txt b/new.txt\n" ++
    "similarity index 75%\n" ++
    "rename from old.txt\n" ++
    "rename to new.txt\n" ++
    "index b2f931a..b80f223 100644\n" ++
    "--- a/old.txt\n" ++
    "+++ b/new.txt\n" ++
    "@@ -1,5 +1,5 @@\n" ++
    " one\n" ++
    " two\n" ++
    "-three\n" ++
    "+THREE\n" ++
    " four\n" ++
    " five\n";

/// The header of the first file of `text`.
fn headerOf(arena: std.mem.Allocator, text: []const u8, strip: u32) !?patch.GitHeader {
    const p = try patch.parse(arena, text, .{});
    return patch.gitHeader(arena, p.files[0], .{ .strip = strip });
}

fn expectText(want: ?[]const u8, got: ?[]const u8) !void {
    if (want == null or got == null) return expect.equal(want == null, got == null);
    try std.testing.expectEqualStrings(want.?, got.?);
}

test "git's header in fields, over what git prints" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const p = try patch.parse(arena.allocator(), there, .{});
    const Want = struct { patch.GitHeaderKind, ?[]const u8, ?[]const u8, ?u32, ?u32, []const u8 };
    const wants = [_]Want{
        .{ .modify, "a b", "a b", 0o100644, 0o100644, "bca70f3" },
        .{ .modify, "bin", "bin", 0o100644, 0o100644, "1a23e4be731d2f539deeea324686d000ccdfbfcd" },
        .{ .modify, "caf\xc3\xa9", "caf\xc3\xa9", 0o100644, 0o100644, "4ae8ef0" },
        .{ .modify, "cp", "cp", 0o100644, 0o100644, "e649d90" },
        .{ .create, null, "created", null, 0o100644, "0000000" },
        .{ .create, null, "empty", null, 0o100644, "0000000" },
        .{ .delete, "gone", null, 0o100644, null, "587be6b" },
        .{ .modify, "m", "m", 0o100644, 0o100755, "17ab372" },
        .{ .rename, "old.txt", "new.txt", 0o100644, 0o100644, "b2f931a" },
    };
    try expect.equal(wants.len, p.files.len);
    for (wants, p.files) |want, file| {
        const got = (try patch.gitHeader(arena.allocator(), file, .{})).?;
        try expect.equal(want[0], got.kind);
        try expectText(want[1], got.old_name);
        try expectText(want[2], got.new_name);
        try expect.equal(want[3], got.old_mode);
        try expect.equal(want[4], got.new_mode);
        try expectText(want[5], got.old_id);
    }
    const binary = (try patch.gitHeader(arena.allocator(), p.files[1], .{})).?.binary.patch;
    try expect.equal(@as(u64, 4), binary.forward.size);
    try std.testing.expect(binary.forward.method == .literal);
    try std.testing.expectEqualStrings("LcmYdfNag|n0$2dg", binary.forward.lines[0]);
    try std.testing.expectEqualStrings("LcmYdfNa6wj0#*Rd", binary.reverse.?.lines[0]);
    const renamed = (try patch.gitHeader(arena.allocator(), p.files[8], .{})).?;
    try expect.equal(@as(?u8, 75), renamed.similarity);
    try expectText("b80f223", renamed.new_id);
    try std.testing.expect(renamed.binary == .none);
}

test "names lose the components asked for, and quoted ones their quotes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const deep = "diff --git a/x/y b/x/y\n--- a/x//y\n+++ b/x/y\n";
    try expectText("x/y", (try headerOf(a, deep, 1)).?.old_name);
    try expectText("a/x/y", (try headerOf(a, "diff --git a/x/y a/x/y\nold mode 1\nnew mode 2\n", 0)).?.old_name);
    try expectText("y", (try headerOf(a, "diff --git a/x/y b/x/y\nold mode 1\nnew mode 2\n", 2)).?.new_name);
    const copied = (try headerOf(a, "diff --git a/f b/g h\ncopy from f\ncopy to g h\n", 1)).?;
    try expect.equal(patch.GitHeaderKind.copy, copied.kind);
    try expectText("f", copied.old_name);
    try expectText("g h", copied.new_name);
    try expectText("q\tr", (try headerOf(a, "diff --git \"a/q\\tr\" \"b/q\\tr\"\nold mode 1\nnew mode 2\n", 1)).?.new_name);
    // A git line whose names differ says nothing by itself.
    try expectText("g", (try headerOf(a, "diff --git a/f b/g\n--- a/f\n+++ b/g\n", 1)).?.new_name);
    try expectText(null, (try headerOf(a, "diff --git a/f b/f\ndeleted file mode 100644\n--- a/f\n+++ /dev/null\n", 1)).?.new_name);
    try std.testing.expect(try headerOf(a, "--- a/f\n+++ b/f\n", 1) == null);
    try std.testing.expect(try headerOf(a, "diff --git a/f b/f\nwords\n", 1) == null);
    try std.testing.expect((try headerOf(a, "diff --git a/f b/f\nindex 1..2\nBinary files a/f and b/f differ\n", 1)).?.binary == .differs);
    // git does not read a line the patch's end cuts.
    try expect.equal(@as(?u32, 0o100644), (try headerOf(a, "diff --git a/f b/f\nold mode 100644\nnew mode 100755", 1)).?.new_mode);
}

test "a header git refuses is refused by name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, patch.GitHeaderError }{
        .{ "diff --git a/f b/f\nold mode 9\n", error.InvalidMode },
        .{ "diff --git a/f b/f\nold mode 100644x\n", error.InvalidMode },
        .{ "diff --git a/f b/f\nold mode 7777777777777\n", error.InvalidMode },
        .{ "diff --git a/f b/f\nnew file mode 100644\ndeleted file mode 100644\n", error.InconsistentHeader },
        .{ "diff --git a/f b/f\nrename from f\ncopy to g\n", error.InconsistentHeader },
        .{ "diff --git a/f b/g\nrename from f\nrename to g\n--- a/f\n+++ b/h\n", error.InconsistentFileName },
        .{ "diff --git a/f b/f\nnew file mode 100644\n--- a/f\n+++ b/f\n", error.InconsistentFileName },
        .{ "diff --git a/f b/g\nold mode 100644\nnew mode 100755\n", error.MissingFileName },
        .{ "diff --git a/f b/g\n--- f\n+++ f\n", error.MissingFileName },
        .{ "diff --git a/f b/f\nwords\n--- a/f\n+++ b/f\n", error.UnexpectedHeaderLine },
        .{ "diff --git a/f b/f\nindex 1..2\nGIT binary patch\n", error.CorruptBinaryPatch },
        .{ "diff --git a/f b/f\nindex 1..2\nGIT binary patch\nliteral 4\nLcmYdfNag|n0$2dg\n", error.CorruptBinaryPatch },
        .{ "diff --git a/f b/f\nindex 1..2\nGIT binary patch\nliteral 4\nZcmYdfNag|n0$2dg\n\n", error.CorruptBinaryPatch },
        .{ "diff --git a/f b/f\nindex 1..2\nGIT binary patch\nliteral 99999999999999999999\n\n", error.CorruptBinaryPatch },
    }) |case| {
        errdefer std.debug.print("{s}", .{case[0]});
        try expect.failure(case[1], headerOf(arena.allocator(), case[0], 1));
    }
}

fn readAndWrite(gpa: std.mem.Allocator, text: []const u8) !void {
    var p = try patch.parse(gpa, text, .{});
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (p.files) |file| _ = try patch.gitHeader(arena.allocator(), file, .{});
    const quoted = (try patch.readName(gpa, "\"a\\t\"")).?;
    gpa.free(quoted.name);
}

test "reading a header gives back what it took when memory runs out" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, readAndWrite, .{there});
}
