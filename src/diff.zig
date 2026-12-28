//! parallax: line diff, three-way merge and patches.
//!
//! git's xdiff output byte for byte (Myers with git's heuristics, minimal,
//! patience, anchored, histogram, the slide and the indentation heuristic,
//! the whitespace flags, hunks and the unified body, the three-way merge in
//! the merge, diff3 and zdiff3 styles), on dense ids, with a reusable
//! workspace that allocates nothing once warm. No I/O: every function is
//! pure computation, and a caller's `Io`, when given, is asked only whether
//! the calling task is canceled.

const std = @import("std");
const Allocator = std.mem.Allocator;

const compare = @import("compare.zig");
const lines_mod = @import("lines.zig");
const change = @import("change.zig");
const script = @import("script.zig");
const hunks = @import("hunks.zig");
const unified = @import("unified.zig");
const interner = @import("interner.zig");
const threeway = @import("threeway.zig");

/// Which whitespace differences two lines may have and still be the same.
pub const Whitespace = compare.Whitespace;
/// What counts as the same line: whitespace and ASCII case.
pub const Compare = compare.Compare;
/// Myers, patience or histogram.
pub const Algorithm = change.Algorithm;
/// A text split at '\n', by end offsets.
pub const Lines = lines_mod.Lines;
/// One run of the script that differs.
pub const Change = change.Change;
/// Added and removed line counts.
pub const Stat = script.Stat;
/// One step of the script: equal, delete, insert or replace.
pub const Op = script.Op;
/// Steps over a diff's script, allocating nothing.
pub const OpIterator = script.OpIterator;
/// A finished line diff: the two sides and the script.
pub const Diff = script.Diff;
/// The reusable workspace every diff and merge goes through.
pub const Differ = @import("Differ.zig");
/// A count of Myers sweeps and of histogram and patience regions.
pub const Work = Differ.Work;
/// A caller's stop flag, which a diff reads while it runs.
pub const Stop = Differ.Stop;
/// Whether a stop flag is raised.
pub const Raised = Differ.Raised;
/// Retained storage byte count for `Differ.shrink`.
pub const Bytes = Differ.Bytes;
/// How a line diff is taken.
pub const Options = Differ.Options;
/// How a diff of two id sequences is taken.
pub const SequenceOptions = Differ.SequenceOptions;
/// How changes group into hunks.
pub const HunkOptions = hunks.HunkOptions;
/// One hunk and the changes inside it.
pub const Hunk = hunks.Hunk;
/// Hunks over a diff, allocating nothing.
pub const HunkIterator = hunks.HunkIterator;
/// git's default rule for which lines start a function.
pub const cFunction = hunks.cFunction;
/// The function line a caller's context, or git's default rule, finds.
pub const headingOf = hunks.headingOf;
/// How the unified writer writes.
pub const UnifiedOptions = unified.UnifiedOptions;
/// One line of a unified diff, what a caller's `paint` is handed.
pub const UnifiedLine = unified.UnifiedLine;
/// What `writeUnified` fails with for a context type.
pub const WriteError = unified.WriteError;
/// Write a diff as a unified diff body, as git prints it.
pub const writeUnified = unified.writeUnified;
/// Write one line of a unified diff plainly.
pub const writeLine = unified.writeLine;
const words = @import("words.zig");
/// Write a diff as a word diff, as git prints it.
pub const writeWords = words.writeWords;
/// How the word writer writes.
pub const WordOptions = words.WordOptions;
/// How a word difference is marked.
pub const WordStyle = words.WordStyle;
/// One piece of a word diff, what a caller's `paintWord` is handed.
pub const WordPiece = words.WordPiece;
/// What `writeWords` fails with for a context type.
pub const WordError = words.WordError;
/// Write one piece of a word diff plainly.
pub const writeWord = words.writeWord;
/// The lines that moved within a diff or between several, as git's
/// --color-moved finds them.
pub const Moved = @import("Moved.zig");
/// An equivalence class, distinct from a sequence position.
pub const ClassId = interner.ClassId;
/// The number of classes in an interning domain.
pub const ClassCount = interner.ClassCount;
/// Dense ids for any type with a hash and an equality.
pub const Interner = interner.Interner;
const tokens = @import("tokens.zig");
/// The cuts given here: words, characters, bytes, and git's words.
pub const Tokens = tokens.Tokens;
/// One token of a cut.
pub const Token = tokens.Token;
const refine = @import("refine.zig");
/// How `Differ.refine` and `Differ.tokens` diff tokens.
pub const RefineOptions = refine.RefineOptions;
/// What `Differ.refine` can fail with: memory, or the caller's task
/// canceled.
pub const RefineError = refine.Error;
/// What refinement does to the token script (`RefineOptions.cleanup`).
pub const Cleanup = refine.Cleanup;
/// Bytes of one side, changed or not.
pub const Span = refine.Span;
/// What differs in one change or two texts: spans per side, and edits.
pub const Refined = refine.Refined;
const rows = @import("rows.zig");
/// One row of `Differ.rows`: the lines beside each other and their spans.
pub const Row = rows.Row;
/// The rows of one hunk, side by side.
pub const RowIterator = rows.RowIterator;

/// Three-way merge regions returned by the workspace.
pub const Merge = threeway.Merge;
/// Three-way sequence regions returned by the workspace.
pub const SequenceMerge = threeway.SequenceMerge;
/// How the workspace merges lines.
pub const MergeOptions = threeway.Options;
/// How the workspace merges sequences.
pub const MergeSequenceOptions = threeway.SequenceOptions;
/// Merge rendering style used by the solver.
pub const MergeStyle = threeway.Style;
/// Conflict refinement level.
pub const MergeLevel = threeway.Level;
/// A range in one input of a merge.
pub const Range = threeway.Range;
/// One resolved or conflicting three-way region.
pub const Region = threeway.Region;

/// A one-shot line diff that owns its memory.
pub const OwnedDiff = struct {
    diff: Diff,
    /// Private: what `diff` borrows.
    gpa: Allocator,
    ends: [2][]u32,
    changes: []Change,

    pub fn deinit(o: *OwnedDiff) void {
        o.gpa.free(o.ends[0]);
        o.gpa.free(o.ends[1]);
        o.gpa.free(o.changes);
        o.* = undefined;
    }
};

/// One-shot form of `Differ.lines`. The result borrows `old` and `new`.
pub fn diffLines(gpa: Allocator, old: []const u8, new: []const u8, options: Options) Differ.Error!OwnedDiff {
    var d: Differ = .init(gpa);
    defer d.deinit();
    const diff = try d.lines(old, new, options);
    const ends_old = try gpa.dupe(u32, diff.old.ends);
    errdefer gpa.free(ends_old);
    const ends_new = try gpa.dupe(u32, diff.new.ends);
    errdefer gpa.free(ends_new);
    const changes = try gpa.dupe(Change, diff.changes);
    return .{
        .diff = .{
            .old = .{ .text = old, .ends = ends_old },
            .new = .{ .text = new, .ends = ends_new },
            .changes = changes,
            .compare = options.compare,
        },
        .gpa = gpa,
        .ends = .{ ends_old, ends_new },
        .changes = changes,
    };
}

test {
    _ = compare;
    _ = lines_mod;
    _ = @import("table.zig");
    _ = @import("keyed.zig");
    _ = @import("slide.zig");
    _ = @import("interner.zig");
    _ = tokens;
    _ = @import("refine.zig");
    _ = rows;
    _ = words;
    _ = Moved;
    _ = @import("cleanup.zig");
    _ = @import("flags.zig");
    _ = @import("myers.zig");
    _ = @import("fit.zig");
}
