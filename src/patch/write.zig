//! Writing a patch: what `parse` read, byte for byte, what a caller changed
//! or built, and either of them reversed. A part is copied from the text it
//! was parsed from for as long as that text says what the fields say, and is
//! written from the fields otherwise.

const std = @import("std");
const Io = std.Io;
const types = @import("types.zig");
const Line = types.Line;
const Hunk = types.Hunk;
const File = types.File;
const Patch = types.Patch;
const hunk_mod = @import("hunk.zig");
const lineLength = hunk_mod.lineLength;
const chomp = hunk_mod.chomp;
const name_mod = @import("name.zig");
const git = @import("git.zig");

pub const WriteOptions = struct {
    /// Write the patch that takes back what this one does, as `git diff -R`
    /// prints it.
    reverse: bool = false,
};

/// Why a patch is not written. All but `WriteFailed` are found before the
/// first byte is written.
pub const WriteError = error{
    WriteFailed,
    /// A file has one name and not the other, or a name holds a newline or a
    /// tab or ends in a carriage return: `writeName` writes such a name so
    /// that a patch can hold it.
    InvalidName,
    /// A header line holds a newline or would be read as something else, or
    /// a file with neither names nor hunks has no `diff` line to be known by,
    /// or a file would be read as part of the one before it.
    InvalidHeader,
    /// A heading holds a newline or ends in a carriage return.
    InvalidHeading,
    /// A line of a hunk holds a newline before its end, or has none there and
    /// is not marked `no_newline`, or has both.
    InvalidLine,
    /// A hunk's counts are not those of its lines.
    HunkLengthMismatch,
    /// What git's header says has no way back: a copy, a binary patch with one
    /// half, a combined diff, a line whose two names cannot be told apart, or
    /// a header that says half of a change or one thing twice.
    IrreversibleHeader,
};

/// Write a patch. One that `parse` read is written as it was, byte for byte.
pub fn write(w: *Io.Writer, patch: Patch, options: WriteOptions) WriteError!void {
    var before: ?File = null;
    for (patch.files) |file| {
        try check(file, options);
        if (before) |last| if (!standsApart(last, file)) return error.InvalidHeader;
        before = file;
    }
    var out: Out = .{ .w = w };
    for (patch.files) |file| try out.file(file, options);
    try out.text(patch.trailer);
}

/// Whether `file` written after `last` is read as a file of its own.
fn standsApart(last: File, file: File) bool {
    const first = if (file.header.len != 0) file.header[0] else "";
    // A file of header lines alone goes on to the next `diff`.
    if (last.old_name == null and last.hunks.len == 0) return std.mem.startsWith(u8, first, "diff ");
    // One with hunks takes the hunks and the markers that follow.
    const lined = last.hunks.len != 0 and last.hunks[last.hunks.len - 1].lines.len != 0;
    if (lined and std.mem.startsWith(u8, first, "\\")) return false;
    return file.header.len != 0 or file.old_name != null;
}

/// Write one file of a patch.
pub fn writeFile(w: *Io.Writer, file: File, options: WriteOptions) WriteError!void {
    try check(file, options);
    var out: Out = .{ .w = w };
    try out.file(file, options);
}

/// The names of a file whose `raw` says what its fields say, each with
/// everything after its marker, line ending included; empty for a file
/// without them.
const Names = struct { old: []const u8 = "", new: []const u8 = "" };

fn readNames(file: File) ?Names {
    var rest = file.raw;
    if (rest.len == 0) return null;
    for (file.header) |line| {
        if (rest.len == 0) return null;
        const len = lineLength(rest);
        if (!std.mem.eql(u8, chomp(rest[0..len]), line)) return null;
        rest = rest[len..];
    }
    var names: Names = .{};
    if (file.old_name) |old| {
        const new = file.new_name orelse return null;
        inline for (.{ "--- ", "+++ " }, .{ old, new }, .{ "old", "new" }) |marker, name, field| {
            if (!std.mem.startsWith(u8, rest, marker)) return null;
            const line = rest[marker.len..lineLength(rest)];
            if (!std.mem.eql(u8, name_mod.onLine(chomp(line)), name)) return null;
            @field(names, field) = line;
            rest = rest[marker.len + line.len ..];
        }
    } else if (file.new_name != null) return null;
    return if (rest.len == 0) names else null;
}

/// The heading of a hunk whose `raw` says what its fields say, with
/// everything after the second `@@`.
fn readHeading(h: Hunk) ?[]const u8 {
    if (h.raw.len == 0) return null;
    const scanned = hunk_mod.scan(h.raw, .{ .dialect = .gnu }) catch |err| switch (err) {
        // A caller's text that is no hunk: the fields are what is written.
        error.InvalidHunkHeader, error.HunkLengthMismatch, error.UnexpectedLine, error.HunkWithoutChange => return null,
    };
    const header = scanned.header;
    if (scanned.consumed != h.raw.len or !std.mem.eql(u8, header.heading, h.heading)) return null;
    if (header.old_start != h.old_start or header.old_len != h.old_len) return null;
    if (header.new_start != h.new_start or header.new_len != h.new_len) return null;
    const head = h.raw[0..lineLength(h.raw)];
    var it: hunk_mod.HunkLines = .init(h.raw[head.len..], .gnu);
    for (h.lines) |line| {
        const was = it.next() orelse return null;
        if (was.kind != line.kind or was.no_newline != line.no_newline or !std.mem.eql(u8, was.text, line.text)) return null;
    }
    if (it.next() != null) return null;
    return head[(hunk_mod.headerAt(head, .gnu) orelse return null).end..];
}

fn check(file: File, options: WriteOptions) WriteError!void {
    if (readNames(file) == null) try checkHead(file);
    for (file.hunks) |h| if (readHeading(h) == null) try checkHunk(h);
    if (options.reverse) _ = try Turn.of(file);
}

fn checkHead(file: File) WriteError!void {
    if ((file.old_name == null) != (file.new_name == null)) return error.InvalidName;
    for ([_]?[]const u8{ file.old_name, file.new_name }) |maybe| {
        const name = maybe orelse continue;
        if (std.mem.findScalar(u8, name, '\n') != null or name_mod.onLine(name).len != name.len) return error.InvalidName;
    }
    var diffs: usize = 0;
    for (file.header, 0..) |line, i| {
        if (std.mem.findScalar(u8, line, '\n') != null or std.mem.startsWith(u8, line, "@@ -")) return error.InvalidHeader;
        diffs += @intFromBool(std.mem.startsWith(u8, line, "diff "));
        const next = if (i + 1 < file.header.len) file.header[i + 1] else "";
        if (std.mem.startsWith(u8, line, "--- ") and std.mem.startsWith(u8, next, "+++ ")) return error.InvalidHeader;
    }
    if (diffs > 1 or (diffs == 0 and file.old_name == null and file.hunks.len == 0)) return error.InvalidHeader;
}

fn checkHunk(h: Hunk) WriteError!void {
    if (std.mem.findScalar(u8, h.heading, '\n') != null) return error.InvalidHeading;
    if (h.heading.len != 0 and h.heading[h.heading.len - 1] == '\r') return error.InvalidHeading;
    var old: u64 = 0;
    var new: u64 = 0;
    for (h.lines) |line| {
        const newline = std.mem.findScalar(u8, line.text, '\n') orelse line.text.len;
        if (newline + @intFromBool(!line.no_newline) != line.text.len) return error.InvalidLine;
        old += @intFromBool(line.kind != .added);
        new += @intFromBool(line.kind != .removed);
    }
    if (old != h.old_len or new != h.new_len) return error.HunkLengthMismatch;
}

/// The writer, and whether the last line it wrote still lacks its newline:
/// the text a part was parsed from may have ended there, and what is written
/// after it starts a line.
const Out = struct {
    w: *Io.Writer,
    open: bool = false,

    fn text(o: *Out, bytes: []const u8) error{WriteFailed}!void {
        if (bytes.len == 0) return;
        if (o.open) try o.w.writeByte('\n');
        try o.w.writeAll(bytes);
        o.open = bytes[bytes.len - 1] != '\n';
    }

    /// One whole line of a header.
    fn line(o: *Out, parts: []const []const u8) error{WriteFailed}!void {
        if (o.open) try o.w.writeByte('\n');
        o.open = false;
        for (parts) |part| try o.w.writeAll(part);
        try o.w.writeByte('\n');
    }

    fn file(o: *Out, f: File, options: WriteOptions) WriteError!void {
        const read = readNames(f);
        if (read != null and !options.reverse) {
            try o.text(f.raw);
        } else {
            if (options.reverse) try o.turned(f, try Turn.of(f)) else for (f.header) |header| try o.line(&.{header});
            if (f.old_name) |old| {
                // check: a file has both names or neither
                const names: [2][]const u8 = if (read) |r| .{ chomp(r.old), chomp(r.new) } else .{ old, f.new_name.? };
                const order: [2]usize = if (options.reverse) .{ 1, 0 } else .{ 0, 1 };
                for ([_][]const u8{ "--- ", "+++ " }, order) |marker, side| {
                    // git ends a name with a space in it with a tab.
                    const tab = read == null and std.mem.findScalar(u8, names[side], ' ') != null;
                    try o.line(&.{ marker, names[side], if (tab) "\t" else "" });
                }
            }
        }
        for (f.hunks) |h| try o.hunk(h, options);
    }

    fn hunk(o: *Out, h: Hunk, options: WriteOptions) error{WriteFailed}!void {
        const read = readHeading(h);
        if (read != null and !options.reverse) return o.text(h.raw);
        const old: [2]u32 = .{ h.old_start, h.old_len };
        const new: [2]u32 = .{ h.new_start, h.new_len };
        if (o.open) try o.w.writeByte('\n');
        o.open = false;
        try o.w.writeAll("@@ -");
        try o.range(if (options.reverse) new else old);
        try o.w.writeAll(" +");
        try o.range(if (options.reverse) old else new);
        try o.w.writeAll(" @@");
        if (read) |heading| {
            try o.w.writeAll(chomp(heading));
        } else if (h.heading.len != 0) {
            try o.w.writeByte(' ');
            try o.w.writeAll(h.heading);
        }
        try o.w.writeByte('\n');
        if (!options.reverse) {
            for (h.lines) |l| try o.hunkLine(l, l.kind);
            return;
        }
        var at: usize = 0;
        while (at < h.lines.len) {
            const l = h.lines[at];
            if (l.kind == .context) {
                try o.hunkLine(l, .context);
                at += 1;
                continue;
            }
            const from = at;
            while (at < h.lines.len and h.lines[at].kind != .context) at += 1;
            // A diff has what it removes before what it adds.
            for (h.lines[from..at]) |c| if (c.kind == .added) try o.hunkLine(c, .removed);
            for (h.lines[from..at]) |c| if (c.kind == .removed) try o.hunkLine(c, .added);
        }
    }

    /// A count of one is not written.
    fn range(o: *Out, r: [2]u32) error{WriteFailed}!void {
        try o.w.print("{d}", .{r[0]});
        if (r[1] != 1) try o.w.print(",{d}", .{r[1]});
    }

    fn hunkLine(o: *Out, l: Line, kind: Line.Kind) error{WriteFailed}!void {
        try o.w.writeByte(switch (kind) {
            .context => ' ',
            .removed => '-',
            .added => '+',
        });
        try o.w.writeAll(l.text);
        if (l.no_newline) try o.w.writeAll("\n\\ No newline at end of file\n");
    }

    /// The header lines the other way round.
    fn turned(o: *Out, f: File, turn: ?Turn) error{WriteFailed}!void {
        const t = turn orelse {
            for (f.header) |header| try o.line(&.{header});
            return;
        };
        for (f.header[0..t.first]) |header| try o.line(&.{header});
        try o.line(&.{ git.intro, t.names[1], " ", t.names[0], t.line_end });
        for (f.header[t.first + 1 .. t.end]) |header| {
            const said = git.said(header).?; // Turn.of read it so
            switch (said.field) {
                .old_mode => try o.line(&.{ said.intro, t.get(.new_mode) }),
                .new_mode => try o.line(&.{ said.intro, t.get(.old_mode) }),
                .rename_from => try o.line(&.{ said.intro, t.get(.rename_to) }),
                .rename_to => try o.line(&.{ said.intro, t.get(.rename_from) }),
                .deleted_mode => try o.line(&.{ "new file mode ", said.value }),
                .created_mode => try o.line(&.{ "deleted file mode ", said.value }),
                .similarity, .dissimilarity => try o.line(&.{header}),
                .index => {
                    const ids = git.Index.of(said.value).?; // Turn.of read it so
                    try o.line(&.{ said.intro, ids.new, "..", ids.old, said.value[ids.old.len + 2 + ids.new.len ..] });
                },
                .old_name, .new_name, .copy_from, .copy_to => unreachable, // unreachable: Turn.of refuses them
            }
        }
        const rest = f.header[t.end..];
        switch (t.binary) {
            .none => for (rest) |header| try o.line(&.{header}),
            .differs => |d| {
                try o.line(&.{ d.intro, d.names[1], " and ", d.names[0], " differ" });
                for (rest[1..]) |header| try o.line(&.{header});
            },
            .patch => |halves| {
                const forward = rest[1..][0..halves[0]];
                const reverse = rest[1 + halves[0] ..][0..halves[1]];
                try o.line(&.{rest[0]});
                for (reverse) |header| try o.line(&.{header});
                for (forward) |header| try o.line(&.{header});
                for (rest[1 + halves[0] + halves[1] ..]) |header| try o.line(&.{header});
            },
        }
    }
};

/// What a header needs to be written the other way round.
const Turn = struct {
    /// The `diff --git` line among the header's, and the first after it that
    /// is none of git's.
    first: usize,
    end: usize,
    names: [2][]const u8 = .{ "", "" },
    /// A carriage return, where the lines of the header end in one.
    line_end: []const u8 = "",
    values: std.EnumArray(git.Field, ?[]const u8) = .initFill(null),
    binary: union(enum) {
        none,
        differs: struct { intro: []const u8, names: [2][]const u8 },
        /// How many lines each half has.
        patch: [2]usize,
    } = .none,

    fn get(t: *const Turn, field: git.Field) []const u8 {
        return t.values.get(field).?; // Turn.of found both of a pair or neither
    }

    /// Null for a header that is none of git's, whose lines stay.
    fn of(file: File) error{IrreversibleHeader}!?Turn {
        const header = file.header;
        for (header) |line| {
            for ([_][]const u8{ "diff --cc ", "diff --combined " }) |combined| {
                if (std.mem.startsWith(u8, line, combined)) return error.IrreversibleHeader;
            }
        }
        const first = git.start(header) orelse return null;
        var t: Turn = .{ .first = first, .end = first + 1 };
        while (t.end < header.len) : (t.end += 1) {
            const said = git.said(header[t.end]) orelse break;
            switch (said.field) {
                .old_name, .new_name, .copy_from, .copy_to => return error.IrreversibleHeader,
                .index => if (git.Index.of(said.value) == null) return error.IrreversibleHeader,
                else => {},
            }
            if (t.values.get(said.field) != null) return error.IrreversibleHeader;
            t.values.set(said.field, said.value);
        }
        for ([_][2]git.Field{ .{ .old_mode, .new_mode }, .{ .rename_from, .rename_to } }) |pair| {
            if ((t.values.get(pair[0]) == null) != (t.values.get(pair[1]) == null)) return error.IrreversibleHeader;
        }
        var names = header[first][git.intro.len..];
        if (names.len != 0 and names[names.len - 1] == '\r') {
            names = names[0 .. names.len - 1];
            t.line_end = "\r";
        }
        const moved: ?[2][]const u8 = if (t.values.get(.rename_from)) |from| .{ name_mod.onLine(from), name_mod.onLine(t.get(.rename_to)) } else null;
        t.names = git.split(names, file.old_name, file.new_name, moved) orelse return error.IrreversibleHeader;
        try t.readBinary(header[t.end..]);
        return t;
    }

    /// How many of `lines` the half of a binary patch at their start takes.
    fn binaryHalf(lines: []const []const u8) error{IrreversibleHeader}!usize {
        const half = git.binaryHunk(lines) catch |err| switch (err) {
            error.CorruptBinaryPatch => return error.IrreversibleHeader,
        };
        return if (half) |h| h.used else error.IrreversibleHeader;
    }

    fn readBinary(t: *Turn, rest: []const []const u8) error{IrreversibleHeader}!void {
        if (rest.len == 0) return;
        if (std.mem.eql(u8, rest[0], git.binary_intro)) {
            const forward = try binaryHalf(rest[1..]);
            const reverse = try binaryHalf(rest[1 + forward ..]);
            t.binary = .{ .patch = .{ forward, reverse } };
            return;
        }
        const line = git.differing(rest[0]) orelse return;
        const none = "/dev/null";
        for ([_][2][]const u8{ t.names, .{ none, t.names[1] }, .{ t.names[0], none } }) |names| {
            const between = " and ";
            if (line.names.len != names[0].len + between.len + names[1].len) continue;
            if (!std.mem.startsWith(u8, line.names, names[0]) or !std.mem.endsWith(u8, line.names, names[1])) continue;
            if (!std.mem.startsWith(u8, line.names[names[0].len..], between)) continue;
            t.binary = .{ .differs = .{ .intro = line.intro, .names = names } };
            return;
        }
        return error.IrreversibleHeader;
    }
};
