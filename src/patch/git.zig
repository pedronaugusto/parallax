//! git's header, the lines from `diff --git` to the hunks: what each line is,
//! and what they say together, by the rules `git apply` reads them with
//! (apply.c: `parse_git_diff_header`, `git_header_name`,
//! `gitdiff_verify_name`, `parse_binary`). The lines stay where the parse put
//! them, in `File.header`; this reads them when it is asked to.

const std = @import("std");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const File = types.File;
const name_mod = @import("name.zig");
const isSpace = @import("../compare.zig").isSpace;

/// The line that starts a header, up to the names.
pub const intro = "diff --git ";
/// The line a binary patch's hunks follow.
pub const binary_intro = "GIT binary patch";

/// What a line of a header gives.
pub const Field = enum {
    old_name,
    new_name,
    old_mode,
    new_mode,
    deleted_mode,
    created_mode,
    copy_from,
    copy_to,
    rename_from,
    rename_to,
    similarity,
    dissimilarity,
    index,
};

const field_intros = [_]struct { []const u8, Field }{
    .{ "--- ", .old_name },
    .{ "+++ ", .new_name },
    .{ "old mode ", .old_mode },
    .{ "new mode ", .new_mode },
    .{ "deleted file mode ", .deleted_mode },
    .{ "new file mode ", .created_mode },
    .{ "copy from ", .copy_from },
    .{ "copy to ", .copy_to },
    .{ "rename old ", .rename_from },
    .{ "rename new ", .rename_to },
    .{ "rename from ", .rename_from },
    .{ "rename to ", .rename_to },
    .{ "similarity index ", .similarity },
    .{ "dissimilarity index ", .dissimilarity },
    .{ "index ", .index },
};

/// One line of a header taken apart.
pub const Said = struct { field: Field, intro: []const u8, value: []const u8 };

/// What `line` says, or null when it is no line of a header, which ends one.
pub fn said(line: []const u8) ?Said {
    for (field_intros) |entry| {
        if (std.mem.startsWith(u8, line, entry[0])) return .{ .field = entry[1], .intro = entry[0], .value = line[entry[0].len..] };
    }
    return null;
}

/// Where in a file's header lines git's header starts.
pub fn start(header: []const []const u8) ?usize {
    for (header, 0..) |line, i| if (std.mem.startsWith(u8, line, intro)) return i;
    return null;
}

/// What a file's patch does to the file.
pub const HeaderKind = enum { modify, create, delete, rename, copy };

/// One half of a binary patch.
pub const BinaryHunk = struct {
    method: enum {
        /// The data is the file.
        literal,
        /// The data is a delta over the other side's file.
        delta,
    },
    /// Bytes of the data once it is inflated, as the patch says.
    size: u64,
    /// The data's lines as written: a letter for the line's length, then
    /// base 85 of a zlib stream. Their lengths have been checked against the
    /// letters, their digits have not.
    lines: []const []const u8,
};

/// What a header says of a file whose lines are not shown.
pub const Binary = union(enum) {
    /// It says nothing: the patch is one of lines, or of the header alone.
    none,
    /// "Binary files ... differ", with nothing to apply.
    differs,
    /// `git diff --binary`.
    patch: struct {
        /// Makes the new file.
        forward: BinaryHunk,
        /// Makes the old file again.
        reverse: ?BinaryHunk,
    },
};

/// git's header in fields.
pub const Header = struct {
    kind: HeaderKind,
    /// The file before and after, unquoted and without `strip` components:
    /// null for the old name of a file that is created and the new name of
    /// one that is deleted.
    old_name: ?[]const u8,
    new_name: ?[]const u8,
    /// The mode as the octal number written, null where none is. The mode at
    /// the end of an `index` line is that of both sides. git takes any mode
    /// of a regular file for 100755 when its owner may execute it and for
    /// 100644 when not.
    old_mode: ?u32,
    new_mode: ?u32,
    /// Percent.
    similarity: ?u8,
    dissimilarity: ?u8,
    /// The names of the two contents in the object database, as short as they
    /// are written.
    old_id: ?[]const u8,
    new_id: ?[]const u8,
    binary: Binary,
};

pub const HeaderOptions = struct {
    /// How many leading components to take off a name: git's `-p`. The
    /// names after `rename` and `copy` have one fewer to lose.
    strip: u32 = 1,
};

/// Why a header is refused, where `git apply` refuses it.
pub const HeaderError = error{
    OutOfMemory,
    /// A mode that is no octal number.
    InvalidMode,
    /// More than one of created, deleted, renamed and copied.
    InconsistentHeader,
    /// Two lines that name one side name it differently, or a created or
    /// deleted file has a name where /dev/null belongs.
    InconsistentFileName,
    /// No line names a side that exists, or the name has fewer components
    /// than are to be taken off.
    MissingFileName,
    /// A line that is none of a header's stands between it and the hunks, so
    /// git would not read them as one patch.
    UnexpectedHeaderLine,
    /// The lines after "GIT binary patch" are no binary patch.
    CorruptBinaryPatch,
};

/// The longest object name, in hexadecimal digits.
const longest_id = 64;

const Reader = struct {
    arena: Allocator,
    strip: u32,
    /// The name both halves of the `diff --git` line agree on.
    common: ?[]const u8,
    out: Header = .{
        .kind = .modify,
        .old_name = null,
        .new_name = null,
        .old_mode = null,
        .new_mode = null,
        .similarity = null,
        .dissimilarity = null,
        .old_id = null,
        .new_id = null,
        .binary = .none,
    },

    fn become(r: *Reader, kind: HeaderKind) error{InconsistentHeader}!void {
        if (r.out.kind != .modify and r.out.kind != kind) return error.InconsistentHeader;
        r.out.kind = kind;
    }

    fn take(r: *Reader, field: Field, value: []const u8) HeaderError!void {
        const out = &r.out;
        switch (field) {
            .old_name => try r.verify(value, out.kind == .create, &out.old_name),
            .new_name => try r.verify(value, out.kind == .delete, &out.new_name),
            .old_mode => out.old_mode = try modeOf(value),
            .new_mode => out.new_mode = try modeOf(value),
            .deleted_mode => {
                try r.become(.delete);
                out.old_name = r.common;
                out.old_mode = try modeOf(value);
            },
            .created_mode => {
                try r.become(.create);
                out.new_name = r.common;
                out.new_mode = try modeOf(value);
            },
            .copy_from, .rename_from => {
                try r.become(if (field == .copy_from) .copy else .rename);
                out.old_name = try nameOf(r.arena, value, r.strip -| 1, false);
            },
            .copy_to, .rename_to => {
                try r.become(if (field == .copy_to) .copy else .rename);
                out.new_name = try nameOf(r.arena, value, r.strip -| 1, false);
            },
            .similarity => out.similarity = percent(value) orelse out.similarity,
            .dissimilarity => out.dissimilarity = percent(value) orelse out.dissimilarity,
            .index => {
                const ids = Index.of(value) orelse return;
                if (ids.old.len > longest_id or ids.new.len > longest_id) return;
                out.old_id = ids.old;
                out.new_id = ids.new;
                if (ids.mode) |mode| out.old_mode = try modeOf(mode);
            },
        }
    }

    /// A name line, against what the lines before it said: git's
    /// `gitdiff_verify_name`.
    fn verify(r: *Reader, value: []const u8, absent: bool, name: *?[]const u8) HeaderError!void {
        if (name.*) |before| {
            if (absent) return error.InconsistentFileName;
            const again = try nameOf(r.arena, value, r.strip, true) orelse return error.InconsistentFileName;
            if (!std.mem.eql(u8, before, again)) return error.InconsistentFileName;
        } else if (!absent) {
            name.* = try nameOf(r.arena, value, r.strip, true);
        } else if (!isNull(value)) return error.InconsistentFileName;
    }
};

/// The fields of the git header a parsed file has among its lines, or null
/// when it has none. Names that were quoted or that held `//` are allocated
/// in `arena`, one by one and never freed; everything else is borrowed from
/// the patch's text.
pub fn read(arena: Allocator, file: File, options: HeaderOptions) HeaderError!?Header {
    const first = start(file.header) orelse return null;
    // git reads no header line that the patch's end has cut.
    const cut = file.old_name == null and file.hunks.len == 0 and file.raw.len != 0 and file.raw[file.raw.len - 1] != '\n';
    const lines = file.header[first + 1 .. @max(first + 1, file.header.len - @intFromBool(cut))];
    var r: Reader = .{
        .arena = arena,
        .strip = options.strip,
        .common = try commonName(arena, file.header[first][intro.len..], options.strip),
    };
    var n: usize = 0;
    while (n < lines.len) : (n += 1) {
        const line = said(lines[n]) orelse break;
        try r.take(line.field, line.value);
    }
    const out = &r.out;
    if (file.old_name != null or file.hunks.len != 0) {
        if (n != lines.len) return error.UnexpectedHeaderLine;
        if (file.old_name) |name| try r.take(.old_name, name);
        if (file.new_name) |name| try r.take(.new_name, name);
    }
    if (out.old_name == null and out.new_name == null) {
        out.old_name = r.common orelse return error.MissingFileName;
        out.new_name = r.common;
    }
    if (out.old_name == null and out.kind != .create) return error.MissingFileName;
    if (out.new_name == null and out.kind != .delete) return error.MissingFileName;
    if (n == 0 and file.old_name == null and file.hunks.len == 0) return null;
    if (out.kind != .delete and out.kind != .create and out.new_mode == null) out.new_mode = out.old_mode;
    if (n == lines.len) return out.*;
    if (std.mem.eql(u8, lines[n], binary_intro)) {
        const forward = try binaryHunk(lines[n + 1 ..]) orelse return error.CorruptBinaryPatch;
        const reverse = try binaryHunk(lines[n + 1 + forward.used ..]);
        out.binary = .{ .patch = .{ .forward = forward.hunk, .reverse = if (reverse) |half| half.hunk else null } };
    } else if (differing(lines[n]) != null) out.binary = .differs;
    return out.*;
}

/// A "Binary files ... differ" line taken apart: how it begins, and the two
/// names with " and " between them.
pub const Differing = struct { intro: []const u8, names: []const u8 };

/// `line` as one that says two files differ, null when it is none.
pub fn differing(line: []const u8) ?Differing {
    const end = " differ";
    for ([_][]const u8{ "Binary files ", "Files " }) |head| {
        if (line.len < head.len + end.len) continue;
        if (!std.mem.startsWith(u8, line, head) or !std.mem.endsWith(u8, line, end)) continue;
        return .{ .intro = head, .names = line[head.len .. line.len - end.len] };
    }
    return null;
}

/// One half of a binary patch, and how many of `lines` it took with its empty
/// line; null when none starts there.
pub fn binaryHunk(lines: []const []const u8) error{CorruptBinaryPatch}!?struct { hunk: BinaryHunk, used: usize } {
    if (lines.len == 0) return null;
    var hunk: BinaryHunk = .{ .method = .literal, .size = 0, .lines = &.{} };
    var digits = lines[0];
    if (std.mem.startsWith(u8, digits, "literal ")) {
        digits = digits["literal ".len..];
    } else if (std.mem.startsWith(u8, digits, "delta ")) {
        hunk.method = .delta;
        digits = digits["delta ".len..];
    } else return null;
    if (digits.len == 0) return error.CorruptBinaryPatch;
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return error.CorruptBinaryPatch;
        const more = std.math.mul(u64, hunk.size, 10) catch return error.CorruptBinaryPatch;
        hunk.size = std.math.add(u64, more, c - '0') catch return error.CorruptBinaryPatch;
    }
    for (lines[1..], 1..) |line, i| {
        if (line.len == 0) {
            hunk.lines = lines[1..i];
            return .{ .hunk = hunk, .used = i + 1 };
        }
        const bytes: usize = switch (line[0]) {
            'A'...'Z' => line[0] - 'A' + 1,
            'a'...'z' => @as(usize, line[0] - 'a') + 27,
            else => return error.CorruptBinaryPatch,
        };
        // Five digits hold four bytes, and the last five may hold fewer.
        if (line.len - 1 != (bytes + 3) / 4 * 5) return error.CorruptBinaryPatch;
    }
    return error.CorruptBinaryPatch;
}

/// An `index` line's value: two object names, and the mode where neither side
/// changes it.
pub const Index = struct {
    old: []const u8,
    new: []const u8,
    mode: ?[]const u8,

    pub fn of(value: []const u8) ?Index {
        const dots = std.mem.find(u8, value, "..") orelse return null;
        const rest = value[dots + 2 ..];
        const end = std.mem.findAny(u8, rest, " \r") orelse rest.len;
        return .{
            .old = value[0..dots],
            .new = rest[0..end],
            .mode = if (end < rest.len and rest[end] == ' ') rest[end + 1 ..] else null,
        };
    }
};

fn modeOf(value: []const u8) error{InvalidMode}!u32 {
    var mode: u32 = 0;
    var n: usize = 0;
    while (n < value.len and value[n] >= '0' and value[n] <= '7') : (n += 1) {
        if (mode > std.math.maxInt(u32) / 8) return error.InvalidMode;
        mode = mode * 8 + (value[n] - '0');
    }
    if (n == 0 or (n < value.len and !isSpace(value[n]))) return error.InvalidMode;
    return mode;
}

fn percent(value: []const u8) ?u8 {
    var n: u16 = 0;
    for (value, 0..) |c, i| {
        if (!std.ascii.isDigit(c)) return if (i == 0) null else @intCast(n); // safe: at most 100
        n = n * 10 + (c - '0');
        if (n > 100) return null;
    }
    return if (value.len == 0) null else @intCast(n); // safe: at most 100
}

/// Whether a name line has /dev/null for its name.
pub fn isNull(value: []const u8) bool {
    const none = "/dev/null";
    return std.mem.startsWith(u8, value, none) and (value.len == none.len or isSpace(value[none.len]));
}

/// The name a line gives without its first `strip` components, or null when
/// it has no more than those: git's `find_name`. A bare name ends at a
/// carriage return, and at a tab where `tab_ends`.
fn nameOf(arena: Allocator, value: []const u8, strip: u32, tab_ends: bool) Allocator.Error!?[]const u8 {
    if (try name_mod.read(arena, value)) |quoted| {
        var name: []const u8 = beforeNul(quoted.name);
        var left = strip;
        while (left != 0) : (left -= 1) {
            const slash = std.mem.findScalar(u8, name, '/') orelse break;
            name = name[slash + 1 ..];
        }
        if (left == 0) return try single(arena, name);
    }
    var end: usize = 0;
    var from: ?usize = if (strip == 0) 0 else null;
    var left = strip;
    while (end < value.len) {
        const c = value[end];
        if (c == '\r' or c == '\n' or (c == '\t' and tab_ends)) break;
        end += 1;
        if (c == '/' and left != 0) {
            left -= 1;
            if (left == 0) from = end;
        }
    }
    const begin = from orelse return null;
    return if (begin == end) null else try single(arena, value[begin..end]);
}

/// git keeps names as C strings.
fn beforeNul(name: []const u8) []const u8 {
    return name[0 .. std.mem.findScalar(u8, name, 0) orelse name.len];
}

/// `name` with every run of slashes made one: git's `squash_slash`.
fn single(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    if (std.mem.find(u8, name, "//") == null) return name;
    const out = try arena.alloc(u8, name.len);
    var len: usize = 0;
    for (name, 0..) |c, i| {
        if (c == '/' and i != 0 and name[i - 1] == '/') continue;
        out[len] = c;
        len += 1;
    }
    return out[0..len];
}

/// `name` without its first `strip` components, null for an absolute one or
/// one with fewer: git's `skip_tree_prefix`.
fn withoutPrefix(name: []const u8, strip: u32) ?[]const u8 {
    if (strip == 0) return if (name.len != 0 and name[0] == '/') null else name;
    var left = strip;
    for (name, 0..) |c, i| {
        if (c != '/') continue;
        left -= 1;
        if (left == 0) return if (i == 0) null else name[i + 1 ..];
    }
    return null;
}

/// The name on a `diff --git` line whose halves are one file under two
/// prefixes: git's `git_header_name`. `names` is the line after `intro`.
fn commonName(arena: Allocator, names: []const u8, strip: u32) Allocator.Error!?[]const u8 {
    if (names.len != 0 and names[0] == '"') {
        const first = try name_mod.read(arena, names) orelse return null;
        var second = first.consumed;
        while (second < names.len and isSpace(names[second])) second += 1;
        // git never takes a bare second name for the same as a quoted first.
        const other = try name_mod.read(arena, names[second..]) orelse return null;
        const old = beforeNul(withoutPrefix(first.name, strip) orelse return null);
        const new = beforeNul(withoutPrefix(other.name, strip) orelse return null);
        return if (std.mem.eql(u8, old, new)) old else null;
    }
    // A quote in a bare first name begins the second.
    if (std.mem.findScalar(u8, names, '"')) |quote| {
        const old = withoutPrefix(names, strip) orelse return null;
        const lead = names.len - old.len;
        if (quote < lead) return null;
        const other = try name_mod.read(arena, names[quote..]) orelse return null;
        const new = withoutPrefix(other.name, strip) orelse return null;
        const same = new.len < quote - lead and std.mem.startsWith(u8, old, new) and isSpace(old[new.len]);
        return if (same) new else null;
    }
    return (halves(names, strip) orelse return null).name;
}

/// Where two bare names that are one under two prefixes part: the length of
/// the first, and the name without its prefix. The second name's length
/// falls as the first one's grows, so one place at most has them equal, and
/// the search is one pass.
fn halves(names: []const u8, strip: u32) ?struct { first: usize, name: []const u8 } {
    const name = withoutPrefix(names, strip) orelse return null;
    const lead = names.len - name.len;
    // `name[len + 1 .. end]` is the second name's prefix: `strip` slashes,
    // the last of them its last byte.
    var end: usize = 0;
    var slashes: u32 = 0;
    for (name, 0..) |c, len| {
        if (len < end and c == '/') slashes -= 1;
        end = @max(end, len + 1);
        while (slashes < strip) : (end += 1) {
            if (end == name.len) return null;
            slashes += @intFromBool(name[end] == '/');
        }
        const second = name[end..];
        if (second.len < len) return null;
        if (second.len != len or len == 0 or (c != ' ' and c != '\t')) continue;
        // An absolute name has no prefix to lose.
        if (strip <= 1 and name[len + 1] == '/') return null;
        return if (std.mem.eql(u8, second, name[0..len])) .{ .first = lead + len, .name = second } else null;
    }
    return null;
}

/// The two names of a `diff --git` line as they are written, null when
/// nothing says where one ends and the other begins. `names` is the line
/// after `intro`, `old` and `new` what the file's name lines have and
/// `moved` what its rename lines have.
pub fn split(names: []const u8, old: ?[]const u8, new: ?[]const u8, moved: ?[2][]const u8) ?[2][]const u8 {
    if (names.len == 0) return null;
    if (names[0] == '"') return apart(names, name_mod.length(names) orelse return null);
    if (std.mem.findScalar(u8, names, '"')) |quote| return apart(names, quote -| 1);
    if (old) |name| if (!isNull(name) and name.len < names.len and std.mem.startsWith(u8, names, name)) {
        if (apart(names, name.len)) |both| return both;
    };
    if (new) |name| if (!isNull(name) and name.len < names.len and std.mem.endsWith(u8, names, name)) {
        if (apart(names, names.len - name.len - 1)) |both| return both;
    };
    if (moved) |to| {
        // The rename lines have the names with no prefix.
        const bare = withoutPrefix(names, 1) orelse names;
        for ([_][]const u8{ bare, names }) |rest| {
            if (!std.mem.startsWith(u8, rest, to[0])) continue;
            const both = apart(names, names.len - rest.len + to[0].len) orelse continue;
            if (std.mem.endsWith(u8, both[1], to[1])) return both;
        }
        return null;
    }
    const at = halves(names, 1) orelse halves(names, 0) orelse return null;
    return apart(names, at.first);
}

/// `names` as the `len` bytes before a space and what is after it, a name
/// each.
fn apart(names: []const u8, len: usize) ?[2][]const u8 {
    if (len == 0 or len + 1 >= names.len or names[len] != ' ') return null;
    const second = names[len + 1 ..];
    if (second[0] == '"' and (name_mod.length(second) orelse 0) != second.len) return null;
    return .{ names[0..len], second };
}
