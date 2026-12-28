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
const compare_mod = @import("compare.zig");
const Compare = compare_mod.Compare;
const keyed = @import("keyed.zig");
const Interner = @import("interner.zig").Interner;
const core = @import("core.zig");
const TokenContext = @import("refine.zig").TokenContext;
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
scratch: Scratch = .{},

/// Which side of its diff a line is on.
pub const Kind = enum { old, new };

/// What is known of one removed or added line.
pub const Mark = struct {
    /// The line it was moved to or from, as an index into the marks, null for
    /// a line that did not move. Where the block stands in several places,
    /// this is the last of them.
    counterpart: ?u32 = null,
    /// The line is in the second of two blocks that stand next to each other
    /// and come from different places, the fourth, and so on: git's
    /// alternative colours, under `zebra` and `dimmed-zebra`.
    alternative: bool = false,
    /// The line is inside a block and says nothing about where it borders on
    /// another: what git dims under `dimmed-zebra`.
    dimmed: bool = false,
};

/// Which lines count as one.
pub const Same = union(enum) {
    /// Lines of one comparison form: `--color-moved-ws` with its flags that
    /// ignore whitespace, exact by default.
    compare: Compare,
    /// Lines that differ in their indentation alone, by the same width all
    /// over a block: `--color-moved-ws=allow-indentation-change`, which git
    /// takes with no other flag. A tab goes to the next multiple of
    /// `tab_width`, 0 counting as 1.
    indentation: struct { tab_width: u32 = 8 },
};

/// How `find` looks.
pub const Options = struct {
    same: Same = .{ .compare = .{} },
    /// Mark every line that stands on the other side too, one by one: git's
    /// `plain`. Otherwise a block of lines moved when it holds twenty letters
    /// and digits, and `alternative` and `dimmed` are told as well.
    every_line: bool = false,
    /// Work units, one for each place a block may come from at each of its
    /// lines, before the rest of the lines is left unmarked. 0 is no cap: a
    /// text of one line many times over then takes time quadratic in it, as
    /// it does in git.
    max_work: core.Work = .fromRaw(0),
    /// A flag the caller may raise, from another thread, to end the search:
    /// what is left is not marked. It is read every few thousand units.
    stop: ?*const core.Stop = null,
    /// The caller's Io. When given, the call asks it every few thousand units
    /// whether the calling task is canceled, and returns `error.Canceled` if
    /// so.
    io: ?Io = null,
};

/// What adding lines can fail with: memory, or more lines than a u32 counts.
pub const AddError = error{ OutOfMemory, InputTooLarge };
/// What `find` can fail with: memory, or the caller's task canceled.
pub const FindError = error{ OutOfMemory, Canceled };

/// What a block has to hold to have moved: git's
/// `COLOR_MOVED_MIN_ALNUM_COUNT`.
const least_alnum = 20;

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
    var search: Search = .{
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

/// The indentation of a line. A blank line's is that of any other.
const Indent = union(enum) { blank, width: u64 };

/// How far a block's indentation moved, not known before its first line that
/// is not blank.
const Delta = ?i65;

/// One line as the search sees it.
const Entry = struct {
    class: u32,
    /// Letters and digits, no more than are asked for.
    alnum: u8,
    /// The line after it, where that is one of its own kind and nothing
    /// stands between.
    next: ?u32,
    /// The line of its class and kind before it.
    same: ?u32,
};

/// The last line of a class on each side.
const Head = struct { old: ?u32 = null, new: ?u32 = null };

/// A place the current block may come from: its line there.
const Place = struct { line: u32, delta: Delta };

const Scratch = struct {
    entries: std.ArrayList(Entry) = .empty,
    indents: std.ArrayList(Indent) = .empty,
    heads: std.ArrayList(Head) = .empty,
    places: std.ArrayList(Place) = .empty,
    interner: ?Interner([]const u8, TokenContext) = null,

    fn deinit(s: *Scratch, gpa: Allocator) void {
        s.entries.deinit(gpa);
        s.indents.deinit(gpa);
        s.heads.deinit(gpa);
        s.places.deinit(gpa);
        if (s.interner) |*i| i.deinit();
    }

    /// Give every line its class, and its indentation where that may change.
    fn classify(s: *Scratch, gpa: Allocator, texts: []const []const u8, same: Same) Allocator.Error!void {
        const compare: Compare = switch (same) {
            .compare => |c| c,
            .indentation => .{},
        };
        if (s.interner == null) s.interner = .init(gpa, .{ .compare = compare });
        const interner = &s.interner.?;
        interner.context = .{ .compare = compare };
        interner.clear();
        s.indents.clearRetainingCapacity();
        try s.entries.resize(gpa, texts.len);
        // The newline is off every line, and it is what a carriage return
        // stands before.
        const ws = compare.whitespace;
        const drops_cr = ws.cr_at_eol and !ws.all and !ws.change and !ws.at_eol;
        for (texts, s.entries.items, 0..) |text, *entry, i| {
            if (interner.context.key == null and keyed.crowded(interner.steps, i)) {
                interner.context.key = keyed.keyOf(texts);
                interner.rehash();
            }
            var body = text;
            if (same == .indentation) {
                const start, const indent = indentOf(text, same.indentation.tab_width);
                body = text[start..];
                try s.indents.append(gpa, indent);
            } else if (drops_cr and std.mem.endsWith(u8, text, "\r")) body = text[0 .. text.len - 1];
            // docs/design.md#numeric-boundaries; the class indexes `heads`, which has one entry for each.
            const class = (interner.intern(body) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooManyClasses => unreachable, // unreachable: a u32 counts the lines
            }).raw();
            entry.* = .{ .class = class, .alnum = alnumOf(text), .next = null, .same = null };
        }
    }

    /// Chain the lines of a class and the lines of a block.
    fn link(s: *Scratch, gpa: Allocator, kinds: []const Kind, symbols: []const ?u32) Allocator.Error!void {
        const entries = s.entries.items;
        try s.heads.resize(gpa, s.interner.?.classes().raw());
        @memset(s.heads.items, .{});
        var before: ?u32 = null;
        for (symbols) |symbol| {
            defer before = symbol;
            const i = symbol orelse continue;
            if (before) |b| if (kinds[b] == kinds[i]) {
                entries[b].next = i;
            };
            const head = &s.heads.items[entries[i].class];
            const last = if (kinds[i] == .old) &head.old else &head.new;
            entries[i].same = last.*;
            last.* = i;
        }
    }
};

/// Letters and digits of a line up to its first NUL, where git's count ends.
fn alnumOf(text: []const u8) u8 {
    var n: u8 = 0;
    for (text) |c| {
        if (c == 0 or n == least_alnum) break;
        n += @intFromBool(std.ascii.isAlphanumeric(c));
    }
    return n;
}

/// Where a line's indentation ends, and how wide it is: git's
/// `fill_es_indent_data`.
fn indentOf(line: []const u8, tab_width: u32) struct { usize, Indent } {
    const tab: u64 = @max(tab_width, 1);
    var at: usize = 0;
    while (at < line.len and (line[at] == '\x0c' or line[at] == '\x0b' or line[at] == '\r')) at += 1;
    var width: u64 = 0;
    while (at < line.len) : (at += 1) switch (line[at]) {
        ' ' => width +|= 1,
        '\t' => width +|= tab - (width % tab),
        else => break,
    };
    for (line[at..]) |c| {
        if (!compare_mod.isSpace(c)) return .{ at, .{ .width = width } };
    }
    return .{ line.len, .blank };
}

/// git's `mark_color_as_moved`, for one run over the lines.
const Search = struct {
    gpa: Allocator,
    options: Options,
    symbols: []const ?u32,
    kinds: []const Kind,
    marks: []Mark,
    scratch: *Scratch,
    /// Work units spent, and at how many the caller is asked again.
    work: u64 = 0,
    ask_at: u64 = 0,
    /// The place the block's last line has first among those it may come from.
    place: u32 = 0,

    fn run(s: *Search) FindError!void {
        const places = &s.scratch.places;
        places.clearRetainingCapacity();
        const entries = s.scratch.entries.items;
        var alternative = false;
        var length: usize = 0;
        // The kind of the block the last line was in.
        var moved: ?Kind = null;
        var n: usize = 0;
        while (n < s.symbols.len) : (n += 1) {
            if (try s.spent()) break;
            const line = s.symbols[n];
            var match: ?u32 = null;
            if (line) |i| {
                const head = s.scratch.heads.items[entries[i].class];
                match = if (s.kinds[i] == .new) head.old else head.new;
            } else alternative = false;
            if (places.items.len != 0 and (match == null or s.kinds[line.?] != moved)) {
                if (!s.close(n, length) and length > 1) {
                    // Another block may start at the second line of this one.
                    match = null;
                    n -= length;
                }
                places.clearRetainingCapacity();
                length = 0;
                alternative = false;
            }
            const first = match orelse {
                moved = null;
                continue;
            };
            const i = line.?;
            if (s.options.every_line) {
                s.marks[i].counterpart = first;
                continue;
            }
            s.advance(i);
            if (places.items.len == 0) {
                const closed = s.close(n, length);
                if (!closed and length > 1) {
                    n -= length;
                } else try s.open(i, first);
                alternative = closed and places.items.len != 0 and moved == s.kinds[i] and !alternative;
                moved = if (places.items.len != 0) s.kinds[i] else null;
                length = 0;
            }
            if (places.items.len != 0) {
                length += 1;
                s.place = places.items[0].line;
                s.marks[i].alternative = alternative;
            }
        }
        _ = s.close(n, length);
    }

    /// Whether the search ends here: the cap is reached or the caller says so.
    fn spent(s: *Search) error{Canceled}!bool {
        s.work += 1;
        // docs/design.md#numeric-boundaries; the cap is compared with the search's own 64-bit count.
        const cap = s.options.max_work.raw();
        if (cap != 0 and s.work > cap) return true;
        if (s.work < s.ask_at) return false;
        s.ask_at = s.work + 4096;
        if (s.options.io) |io| try io.checkCancel();
        const stop = s.options.stop orelse return false;
        return stop.load(.monotonic) == .yes;
    }

    /// Every place line `i` may have come from.
    fn open(s: *Search, i: u32, first: u32) Allocator.Error!void {
        var at: ?u32 = first;
        while (at) |line| : (at = s.scratch.entries.items[line].same) {
            const delta: Delta = if (s.options.same == .indentation) s.deltaOf(i, line) else null;
            try s.scratch.places.append(s.gpa, .{ .line = line, .delta = delta });
            s.work += 1;
        }
    }

    /// The places whose next line is line `i` too: git's
    /// `pmb_advance_or_null`.
    fn advance(s: *Search, i: u32) void {
        const entries = s.scratch.entries.items;
        const places = s.scratch.places.items;
        s.work += places.len;
        var kept: usize = 0;
        for (places) |place| {
            const line = entries[place.line].next orelse continue;
            if (entries[line].class != entries[i].class) continue;
            var delta = place.delta;
            if (s.options.same == .indentation) if (s.deltaOf(i, line)) |here| {
                if (delta != null and delta.? != here) continue;
                delta = here;
            };
            places[kept] = .{ .line = line, .delta = delta };
            kept += 1;
        }
        s.scratch.places.shrinkRetainingCapacity(kept);
    }

    /// How much wider line `i` is indented than `line`, null for two blank
    /// ones: lines of one class are both blank or neither.
    fn deltaOf(s: *const Search, i: u32, line: u32) Delta {
        const indents = s.scratch.indents.items;
        if (indents[i] == .blank or indents[line] == .blank) return null;
        return @as(i65, indents[i].width) - indents[line].width;
    }

    /// End the block of the `length` lines before `n`: they moved when they
    /// hold letters and digits enough. git's `adjust_last_block`.
    fn close(s: *Search, n: usize, length: usize) bool {
        s.work += length;
        var alnum: usize = 0;
        const block = s.symbols[n - length .. n];
        for (block) |symbol| {
            alnum += s.scratch.entries.items[symbol.?].alnum;
            if (alnum >= least_alnum) break;
        }
        const enough = alnum >= least_alnum;
        for (block, 1..) |symbol, i| {
            const mark = &s.marks[symbol.?];
            // The lines of a block follow one another on the other side too.
            mark.* = if (enough) .{ .counterpart = @intCast(s.place - (length - i)), .alternative = mark.alternative } else .{}; // safe: a line of the block that ends at `place`
        }
        return enough;
    }

    /// Dim the lines with no block of the other colour next to them: git's
    /// `dim_moved_lines`.
    fn dim(s: *Search) void {
        for (s.symbols, 0..) |symbol, n| {
            const mark = &s.marks[symbol orelse continue];
            if (mark.counterpart == null) continue;
            const before = n != 0 and s.borders(s.symbols[n - 1], mark.alternative);
            const after = n + 1 != s.symbols.len and s.borders(s.symbols[n + 1], mark.alternative);
            mark.dimmed = !before and !after;
        }
    }

    /// Whether `symbol` is a moved line of the other colour.
    fn borders(s: *const Search, symbol: ?u32, alternative: bool) bool {
        const mark = s.marks[symbol orelse return false];
        return mark.counterpart != null and mark.alternative != alternative;
    }
};
