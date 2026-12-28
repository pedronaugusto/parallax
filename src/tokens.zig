//! Ways to cut a text into tokens. A cut is any value with a method
//! `next(text: []const u8, from: usize) ?Token`: the first token that starts
//! at `from` or after it, or null when there is none left. `Tokens` holds
//! the cuts given here, and a caller's own is used in the same place in the
//! same way: whatever says where a token ends, graphemes and words by
//! Unicode's rules or the matches of a pattern among them, is a cut.
//!
//! A cut may leave bytes out. They are compared with nothing.

const std = @import("std");
const aegis = @import("aegis");
const expect = @import("shakedown").expect;
const compare = @import("compare.zig");

/// One token: bytes `start .. end` of the text its cut was given.
pub const Token = struct { start: usize, end: usize };

/// The cuts given here.
pub const Tokens = enum {
    /// A run of [A-Za-z0-9_] and bytes >= 0x80; a run of spaces, tabs and
    /// carriage returns; any other byte alone. A newline is always a token
    /// of its own.
    words,
    /// UTF-8 scalar values; a byte that starts no valid one is one token.
    chars,
    /// Single bytes.
    bytes,
    /// Runs of bytes that are not whitespace, the whitespace between them
    /// left out: git's words where no --word-diff-regex says otherwise
    /// (`find_word_boundaries` in its diff.c).
    spaced,

    /// The first token of `text` at or after `from`, null for none.
    pub fn next(t: Tokens, text: []const u8, from: usize) ?Token {
        if (from >= text.len) return null;
        var end = from + 1;
        switch (t) {
            .bytes => {},
            .chars => {
                const n = std.unicode.utf8ByteSequenceLength(text[from]) catch 1;
                if (n > 1 and n <= text.len - from and std.unicode.utf8ValidateSlice(text[from..][0..n])) end = from + n;
            },
            .words => {
                const class = word_class[text[from]];
                if (class == .word or class == .space) {
                    while (end < text.len and word_class[text[end]] == class) end += 1;
                }
            },
            .spaced => {
                var start = from;
                while (compare.isSpace(text[start])) {
                    start += 1;
                    if (start == text.len) return null;
                }
                end = start + 1;
                while (end < text.len and !compare.isSpace(text[end])) end += 1;
                return .{ .start = start, .end = end };
            },
        }
        return .{ .start = from, .end = end };
    }
};

const WordClass = enum(u8) { alone, word, space };

const word_class: [256]WordClass = blk: {
    var t: [256]WordClass = @splat(.alone);
    for ('a'..'z' + 1) |c| t[c] = .word;
    for ('A'..'Z' + 1) |c| t[c] = .word;
    for ('0'..'9' + 1) |c| t[c] = .word;
    t['_'] = .word;
    for (0x80..0x100) |c| t[c] = .word;
    t[' '] = .space;
    t['\t'] = .space;
    t['\r'] = .space;
    break :blk t;
};

/// Whether `c` is one of the bytes `Tokens.words` makes words of.
pub fn isWord(c: u8) bool {
    return word_class[c] == .word;
}

/// The tokens a cut makes of `text`, in order, held to what the diff needs:
/// each lies in the text, after the one before it, and holds a byte, which
/// is an assertion about the caller's cut; and none holds a newline and
/// something else, so one that goes past a newline is cut there, as git
/// cuts the match of a word regex.
pub fn Cursor(comptime Cut: type) type {
    if (!std.meta.hasMethod(Cut, "next")) @compileError("a cut has a method next(text: []const u8, from: usize) ?Token");
    return struct {
        cut: Cut,
        text: []const u8,
        at: usize = 0,

        /// The next token, null after the last.
        pub fn next(c: *@This()) ?Token {
            var t: Token = c.cut.next(c.text, c.at) orelse return null;
            if (Cut != Tokens) {
                aegis.assert.invariant(t.start >= c.at, "a cut's token starts where the cut was told to, or after");
                aegis.assert.invariant(t.start < t.end, "a cut's token holds a byte");
                aegis.assert.invariant(t.end <= c.text.len, "a cut's token lies in the text");
                if (std.mem.findScalar(u8, c.text[t.start..t.end], '\n')) |nl| t.end = t.start + @max(nl, 1);
            }
            c.at = t.end;
            return t;
        }
    };
}

fn expectCut(cut: anytype, text: []const u8, want: []const []const u8) !void {
    var it: Cursor(@TypeOf(cut)) = .{ .cut = cut, .text = text };
    for (want) |token| {
        const t = it.next() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(token, text[t.start..t.end]);
    }
    try expect.equal(@as(?Token, null), it.next());
}

test "words split at punctuation and keep runs of letters and of spaces" {
    try expectCut(Tokens.words, "foo_1(bar,  baz)\n\x0bé", &.{ "foo_1", "(", "bar", ",", "  ", "baz", ")", "\n", "\x0b", "é" });
    try expectCut(Tokens.words, "\n\n", &.{ "\n", "\n" });
}

test "characters are whole scalars, and a byte that starts none is one token" {
    try expectCut(Tokens.chars, "\x0bé", &.{ "\x0b", "é" });
    try expectCut(Tokens.chars, "a\xffb\xc3", &.{ "a", "\xff", "b", "\xc3" });
    try expectCut(Tokens.bytes, "é", &.{ "\xc3", "\xa9" });
}

test "spaced words leave out git's whitespace and nothing else" {
    try expectCut(Tokens.spaced, "  a(b)\t\r\n\x0b c\n", &.{ "a(b)", "\x0b", "c" });
    try expectCut(Tokens.spaced, " \n\t", &.{});
    try expectCut(Tokens.spaced, "", &.{});
}

test "a caller's token is cut at a newline, before it or right after" {
    // Two bytes at a time, whatever they are.
    const Pairs = struct {
        fn end(text: []const u8, from: usize) usize {
            return @min(from + 2, text.len);
        }
        pub fn next(_: @This(), text: []const u8, from: usize) ?Token {
            return if (from == text.len) null else .{ .start = from, .end = end(text, from) };
        }
    };
    try expectCut(Pairs{}, "abc\nd\n\ne", &.{ "ab", "c", "\n", "d", "\n", "\n", "e" });
}
