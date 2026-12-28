//! Generic sequences, the interner, and inline refinement.

const std = @import("std");
const expect = @import("shakedown").expect;
const shakedown = @import("shakedown");
const parallax = @import("../parallax.zig");
const support = @import("support.zig");

const Span = parallax.Span;

test "a sequence of any type diffs through the interner as lines do" {
    const gpa = std.testing.allocator;
    var interner: parallax.Interner([]const u8, std.hash_map.StringContext) = .init(gpa, .{});
    defer interner.deinit();
    const old = [_][]const u8{ "the", "quick", "brown", "fox", "jumps" };
    const new = [_][]const u8{ "the", "slow", "brown", "fox", "jumps", "high" };
    var old_ids: [old.len]parallax.ClassId = undefined;
    var new_ids: [new.len]parallax.ClassId = undefined;
    try interner.internSlice(&old, &old_ids);
    try interner.internSlice(&new, &new_ids);
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    for ([_]parallax.Algorithm{ .myers, .patience, .histogram }) |algorithm| {
        const changes = try d.sequences(&old_ids, &new_ids, .{ .classes = interner.classes(), .algorithm = algorithm }, .{});
        try expect.equalSlices(parallax.Change, &.{
            .{ .old_start = 1, .old_len = 1, .new_start = 1, .new_len = 1 },
            .{ .old_start = 5, .old_len = 0, .new_start = 5, .new_len = 1 },
        }, changes);
    }
}

test "sequences take a caller's anchors and indentation" {
    const gpa = std.testing.allocator;
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    // The lines of the indentation-heuristic fixture, as ids: 0 "a {", 1
    // "  b", 2 "}", 3 "  c", 4 "  x".
    const old = [_]parallax.ClassId{ .fromRaw(0), .fromRaw(1), .fromRaw(2), .fromRaw(0), .fromRaw(3), .fromRaw(2) };
    const new = [_]parallax.ClassId{ .fromRaw(0), .fromRaw(1), .fromRaw(2), .fromRaw(0), .fromRaw(4), .fromRaw(2), .fromRaw(0), .fromRaw(3), .fromRaw(2) };
    const indents = [_]i32{ 0, 2, 0, 2, 2 };
    const Ctx = struct {
        fn of(ids: []const parallax.ClassId, i: u32) i32 {
            return indents[ids[i].raw()];
        }
        pub fn indentOld(_: @This(), i: u32) i32 {
            return of(&old, i);
        }
        pub fn indentNew(_: @This(), i: u32) i32 {
            return of(&new, i);
        }
    };
    const heuristic = try d.sequences(&old, &new, .{ .classes = .fromRaw(5) }, Ctx{});
    try expect.equalSlices(parallax.Change, &.{.{ .old_start = 3, .old_len = 0, .new_start = 3, .new_len = 3 }}, heuristic);
    const plain = try d.sequences(&old, &new, .{ .classes = .fromRaw(5) }, .{});
    try expect.equalSlices(parallax.Change, &.{.{ .old_start = 4, .old_len = 0, .new_start = 4, .new_len = 3 }}, plain);
}

fn expectSpans(text: []const u8, spans: []const Span, want: []const struct { []const u8, bool }) !void {
    try expect.equal(want.len, spans.len);
    for (spans, want) |s, w| {
        try std.testing.expectEqualStrings(w[0], text[s.start..][0..s.len]);
        try expect.equal(w[1], s.changed);
    }
}

test "refinement marks the words that changed, line by line" {
    const gpa = std.testing.allocator;
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const old = "keep\nlet x = compute(a, b);\nreturn x;\nkeep\n";
    const new = "keep\nlet y = compute(a, c);\nreturn y;\nkeep\n";
    const diff = try d.lines(old, new, .{});
    try expect.equal(@as(usize, 1), diff.changes.len);
    const r = try d.refine(diff, diff.changes[0], .{}, parallax.Tokens.words);
    try expectSpans(old, r.old, &.{
        .{ "let ", false },    .{ "x", true }, .{ " = compute(a, ", false }, .{ "b", true }, .{ ");\n", false },
        .{ "return ", false }, .{ "x", true }, .{ ";\n", false },
    });
    try expectSpans(new, r.new, &.{
        .{ "let ", false },    .{ "y", true }, .{ " = compute(a, ", false }, .{ "c", true }, .{ ");\n", false },
        .{ "return ", false }, .{ "y", true }, .{ ";\n", false },
    });
    // The diff the refinement came from is undisturbed.
    try expect.equal(@as(u32, 1), diff.changes[0].old_start);
}

test "refinement by characters, under a comparison, and of a pure insertion" {
    const gpa = std.testing.allocator;
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const diff = try d.lines("colour\n", "color\n", .{});
    const chars = try d.refine(diff, diff.changes[0], .{}, parallax.Tokens.chars);
    try expectSpans("colour\n", chars.old, &.{ .{ "colo", false }, .{ "u", true }, .{ "r\n", false } });
    try expectSpans("color\n", chars.new, &.{.{ "color\n", false }});

    const loose = try d.lines("Hello  World\n", "hello world!\n", .{});
    const folded = try d.refine(loose, loose.changes[0], .{ .compare = .{ .ignore_case = true, .whitespace = .{ .change = true } } }, parallax.Tokens.words);
    try expectSpans("hello world!\n", folded.new, &.{ .{ "hello world", false }, .{ "!", true }, .{ "\n", false } });

    const added = try d.lines("a\n", "a\nb\nc", .{});
    const r = try d.refine(added, added.changes[0], .{}, parallax.Tokens.words);
    try expect.equal(@as(usize, 0), r.old.len);
    try expectSpans("a\nb\nc", r.new, &.{ .{ "b\n", true }, .{ "c", true } });
}

/// A diff by tokens of two texts: which edits, each as what it takes out and
/// puts in.
fn expectEdits(d: *parallax.Differ, old: []const u8, new: []const u8, cut: anytype, want: []const [2][]const u8) !void {
    const r = try d.tokens(old, new, .{}, cut);
    try expect.equal(want.len, r.changes.len);
    for (r.changes, want) |c, w| {
        try std.testing.expectEqualStrings(w[0], old[c.old_start..][0..c.old_len]);
        try std.testing.expectEqualStrings(w[1], new[c.new_start..][0..c.new_len]);
    }
}

test "two whole texts diff by word and by character in one call" {
    const gpa = std.testing.allocator;
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const old = "The cat sat.\nAnd slept.\n";
    const new = "The dog sat.\nAnd dreamt.\n";
    try expectEdits(&d, old, new, parallax.Tokens.words, &.{ .{ "cat", "dog" }, .{ "slept", "dreamt" } });
    const r = try d.tokens(old, new, .{}, parallax.Tokens.words);
    try expectSpans(new, r.new, &.{ .{ "The ", false }, .{ "dog", true }, .{ " sat.\n", false }, .{ "And ", false }, .{ "dreamt", true }, .{ ".\n", false } });
    try expectEdits(&d, "stop", "step", parallax.Tokens.chars, &.{.{ "o", "e" }});
    try expectEdits(&d, "same", "same", parallax.Tokens.words, &.{});
    try expectEdits(&d, "", "", parallax.Tokens.words, &.{});
    try expectEdits(&d, "", "a\nb", parallax.Tokens.words, &.{.{ "", "a\nb" }});
    try expectEdits(&d, "a\nb", "", parallax.Tokens.words, &.{.{ "a\nb", "" }});
    // One side of nothing but what the cut leaves out has no token.
    try expectEdits(&d, " \n ", " a\n", parallax.Tokens.spaced, &.{.{ "", "a" }});
}

/// Fields between commas, the commas left out: a cut of the caller's own.
const Fields = struct {
    pub fn next(_: Fields, text: []const u8, from: usize) ?parallax.Token {
        var start = from;
        while (start < text.len and text[start] == ',') start += 1;
        if (start == text.len) return null;
        return .{ .start = start, .end = std.mem.findScalarPos(u8, text, start, ',') orelse text.len };
    }
};

test "a caller's own cut is used as the given ones are" {
    const gpa = std.testing.allocator;
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const old = "1,New York,2,,x\n";
    const new = "1,New Haven,,2,x\n";
    try expectEdits(&d, old, new, Fields{}, &.{.{ "New York", "New Haven" }});
    const fields: Fields = .{};
    const diff = try d.lines(old, new, .{});
    const r = try d.refine(diff, diff.changes[0], .{}, &fields);
    try expectSpans(old, r.old, &.{ .{ "1,", false }, .{ "New York", true }, .{ ",2,,x\n", false } });
    try expectSpans(new, r.new, &.{ .{ "1,", false }, .{ "New Haven", true }, .{ ",,2,x\n", false } });
}

test "what a cut leaves out is changed between two tokens of one edit alone, and spans break at its newlines" {
    const gpa = std.testing.allocator;
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const old = "  a b\n\n c  d \n";
    const new = "  a x\n y  d\n";
    const r = try d.tokens(old, new, .{}, parallax.Tokens.spaced);
    try expectSpans(old, r.old, &.{ .{ "  a ", false }, .{ "b\n", true }, .{ "\n", true }, .{ " c", true }, .{ "  d \n", false } });
    try expectSpans(new, r.new, &.{ .{ "  a ", false }, .{ "x\n", true }, .{ " y", true }, .{ "  d\n", false } });
}

test "beside an empty text all of the other is changed, what the cut leaves out too" {
    const gpa = std.testing.allocator;
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const text = " a b \n \n";
    try expectEdits(&d, "", text, parallax.Tokens.spaced, &.{.{ "", text }});
    try expectEdits(&d, text, "", parallax.Tokens.spaced, &.{.{ text, "" }});
    const r = try d.tokens("", text, .{}, parallax.Tokens.spaced);
    try expect.equal(@as(usize, 0), r.old.len);
    try expectSpans(text, r.new, &.{ .{ " a b \n", true }, .{ " \n", true } });
}

test "a cleanup joins the edits of one long line, a word apart each, into one" {
    const gpa = std.testing.allocator;
    var old: std.ArrayList(u8) = .empty;
    defer old.deinit(gpa);
    var new: std.ArrayList(u8) = .empty;
    defer new.deinit(gpa);
    try old.appendSlice(gpa, "first");
    try new.appendSlice(gpa, "first");
    for (0..20_000) |i| {
        try old.print(gpa, "${d}", .{i});
        try new.print(gpa, "#{d}", .{i});
    }
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const diff = try d.lines(old.items, new.items, .{});
    for ([_]parallax.Cleanup{ .semantic, .efficiency }) |cleanup| {
        const r = try d.refine(diff, diff.changes[0], .{ .algorithm = .myers, .cleanup = cleanup }, parallax.Tokens.words);
        const last = "19999";
        try expectSpans(old.items, r.old, &.{ .{ "first", false }, .{ old.items[5 .. old.items.len - last.len], true }, .{ last, false } });
        try expectSpans(new.items, r.new, &.{ .{ "first", false }, .{ new.items[5 .. new.items.len - last.len], true }, .{ last, false } });
    }
}

test "tokens that share one hash cost a few slots each" {
    const gpa = std.testing.allocator;
    const tokens = 2000;
    // The eight bytes in the middle cancel a constant of Wyhash's, and the
    // eight after them then have no part in the value.
    const middle = "\xe3\xc6\x88\x9c\xf0\x6a\xbc\x8e";
    var old: std.ArrayList(u8) = .empty;
    defer old.deinit(gpa);
    for (0..tokens) |i| try old.print(gpa, "a_token_that_is_{s}{d:0>8}the_same_in_each_. ", .{ middle, i });
    const token = old.items[0..std.mem.findScalar(u8, old.items, '.').?];
    const next = old.items[token.len + 2 ..][0..token.len];
    try std.testing.expect(!std.mem.eql(u8, token, next));
    try expect.equal(parallax.compare.hash(token, .{}), parallax.compare.hash(next, .{}));
    const new = try std.mem.concat(gpa, u8, &.{ old.items, "more" });
    defer gpa.free(new);
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    const diff = try d.lines(old.items, new, .{});
    const r = try d.refine(diff, diff.changes[0], .{}, parallax.Tokens.words);
    try expectSpans(old.items, r.old, &.{.{ old.items, false }});
    try expectSpans(new, r.new, &.{ .{ old.items, false }, .{ "more", true } });
    try std.testing.expect(d.refine_buffers.interner.?.steps < 32 * tokens);
}

test "refined spans tile each line and change only where the tokens differ" {
    try shakedown.check(std.testing.allocator, {}, support.refineOne, .{ .seed = 0x72656669, .cases = 2000 });
}

test "fuzz: refinement tiles every change" {
    try shakedown.check(std.testing.allocator, {}, support.refineOne, .{ .seed = 0x72656669, .cases = 1 });
}

test "sequences under every algorithm apply" {
    try shakedown.check(std.testing.allocator, {}, support.sequenceOne, .{ .seed = 0x73657175, .cases = 2000 });
}

test "the semantic cleanup puts an edit on a word, and the efficiency cleanup joins close edits" {
    const gpa = std.testing.allocator;
    var d: parallax.Differ = .init(gpa);
    defer d.deinit();
    // An insertion that starts and ends inside a word: The c<ins>at c</ins>ame.
    const new = "The cat cat came.\n";
    const diff = try d.lines("The cat came.\n", new, .{});
    const plain = try d.refine(diff, diff.changes[0], .{}, parallax.Tokens.chars);
    try expectSpans(new, plain.new, &.{ .{ "The cat ca", false }, .{ "t ca", true }, .{ "me.\n", false } });
    const semantic = try d.refine(diff, diff.changes[0], .{ .cleanup = .semantic }, parallax.Tokens.chars);
    try expectSpans(new, semantic.new, &.{ .{ "The cat ", false }, .{ "cat ", true }, .{ "came.\n", false } });
    // Two one-letter edits four letters apart: kept apart at an edit cost
    // of 4, one edit at 8.
    const close = try d.lines("The quick fox.\n", "The quack fix.\n", .{});
    const apart = try d.refine(close, close.changes[0], .{ .cleanup = .efficiency }, parallax.Tokens.chars);
    try expectSpans("The quack fix.\n", apart.new, &.{ .{ "The qu", false }, .{ "a", true }, .{ "ck f", false }, .{ "i", true }, .{ "x.\n", false } });
    const joined = try d.refine(close, close.changes[0], .{ .cleanup = .efficiency, .edit_cost = 8 }, parallax.Tokens.chars);
    try expectSpans("The quick fox.\n", joined.old, &.{ .{ "The qu", false }, .{ "ick fo", true }, .{ "x.\n", false } });
    try expectSpans("The quack fix.\n", joined.new, &.{ .{ "The qu", false }, .{ "ack fi", true }, .{ "x.\n", false } });
}
