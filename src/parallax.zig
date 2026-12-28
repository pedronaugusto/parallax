//! Line and sequence differences, three-way merges and unified patches.
//! One module; its parts are namespaces, and the types most callers want
//! are also declared here.

/// Line diffs and refinement: the workspace, options, scripts and hunks.
pub const diff = @import("diff.zig");
/// Comparison forms: what counts as the same line.
pub const compare = @import("compare.zig");
/// Dense ids for any type with a hash and an equality.
pub const interner = @import("interner.zig");
/// Borrowed line views of a text.
pub const lines = @import("lines.zig");
/// Three-way merge rendering and marker parsing.
pub const merge = @import("merge.zig");
/// Unified patch parsing and application.
pub const patch = @import("patch.zig");

/// Which whitespace differences two lines may have and still be the same.
pub const Whitespace = diff.Whitespace;
/// What counts as the same line: whitespace and ASCII case.
pub const Compare = diff.Compare;
/// Myers, patience or histogram.
pub const Algorithm = diff.Algorithm;
/// A text split at '\n', by end offsets.
pub const Lines = diff.Lines;
/// One run of the script that differs.
pub const Change = diff.Change;
/// Added and removed line counts.
pub const Stat = diff.Stat;
/// One step of the script: equal, delete, insert or replace.
pub const Op = diff.Op;
/// Steps over a diff's script, allocating nothing.
pub const OpIterator = diff.OpIterator;
/// A finished line diff: the two sides and the script.
pub const Diff = diff.Diff;
/// The reusable workspace every diff and merge goes through.
pub const Differ = diff.Differ;
/// A count of Myers sweeps and of histogram and patience regions.
pub const Work = diff.Work;
/// A caller's stop flag (`Options.stop`).
pub const Stop = diff.Stop;
/// Whether a stop flag is raised.
pub const Raised = diff.Raised;
/// Retained storage byte count for `Differ.shrink`.
pub const Bytes = diff.Bytes;
/// How a line diff is taken.
pub const Options = diff.Options;
/// How a diff of two id sequences is taken.
pub const SequenceOptions = diff.SequenceOptions;
/// How changes group into hunks.
pub const HunkOptions = diff.HunkOptions;
/// One hunk and the changes inside it.
pub const Hunk = diff.Hunk;
/// Hunks over a diff, allocating nothing.
pub const HunkIterator = diff.HunkIterator;
/// git's default rule for which lines start a function, and GNU diff -p's.
pub const cFunction = diff.cFunction;
/// The function line a caller's context, or git's default rule, finds.
pub const headingOf = diff.headingOf;
/// How the unified writer writes.
pub const UnifiedOptions = diff.UnifiedOptions;
/// One line of a unified diff, what a caller's `paint` is handed: colour.
pub const UnifiedLine = diff.UnifiedLine;
/// What `writeUnified` fails with for a context type.
pub const WriteError = diff.WriteError;
/// Write a diff as a unified diff body, as git prints it.
pub const writeUnified = diff.writeUnified;
/// Write one line of a unified diff plainly, as a painter does uncoloured.
pub const writeLine = diff.writeLine;
/// Write a diff as a word diff, as git prints it.
pub const writeWords = diff.writeWords;
/// How the word writer writes.
pub const WordOptions = diff.WordOptions;
/// How a word difference is marked.
pub const WordStyle = diff.WordStyle;
/// One piece of a word diff, what a caller's `paintWord` is handed.
pub const WordPiece = diff.WordPiece;
/// What `writeWords` fails with for a context type.
pub const WordError = diff.WordError;
/// Write one piece of a word diff plainly.
pub const writeWord = diff.writeWord;
/// The lines that moved within a diff or between several, as git's
/// --color-moved finds them.
pub const Moved = diff.Moved;
/// An equivalence class, distinct from a sequence position.
pub const ClassId = diff.ClassId;
/// The number of classes in an interning domain.
pub const ClassCount = diff.ClassCount;
/// Dense ids for any type with a hash and an equality.
pub const Interner = diff.Interner;
/// The cuts given here: words, characters, bytes, and git's words.
pub const Tokens = diff.Tokens;
/// One token of a cut, a caller's own among them.
pub const Token = diff.Token;
/// How `Differ.refine` and `Differ.tokens` diff tokens.
pub const RefineOptions = diff.RefineOptions;
/// What `Differ.refine` can fail with.
pub const RefineError = diff.RefineError;
/// What refinement does to the token script (`RefineOptions.cleanup`).
pub const Cleanup = diff.Cleanup;
/// Bytes of one side, changed or not.
pub const Span = diff.Span;
/// What differs in one change or two texts: spans per side, and edits.
pub const Refined = diff.Refined;
/// One row of `Differ.rows`: the lines beside each other and their spans.
pub const Row = diff.Row;
/// The rows of one hunk, side by side.
pub const RowIterator = diff.RowIterator;
/// A one-shot diff that owns its workspace memory.
pub const OwnedDiff = diff.OwnedDiff;
/// One-shot line diff, borrowing the input text.
pub const diffLines = diff.diffLines;

test {
    _ = diff;
    _ = merge;
    _ = patch;
}
