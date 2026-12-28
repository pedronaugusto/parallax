//! Unified patches: `parse` reads one, with any number of files, `write`
//! writes it, as it was or reversed, and `apply` applies one file's hunks to
//! a text with GNU patch's rules for offset and fuzz, `merge` doing the same with
//! conflict markers for what does not apply. The lines git writes
//! before a file's hunks are kept as they are, and `gitHeader` reads them in
//! fields; finding the files, checking them against the names of their
//! contents and moving them are the caller's.

const types = @import("patch/types.zig");
const hunk = @import("patch/hunk.zig");
const name = @import("patch/name.zig");
const git = @import("patch/git.zig");
const writer = @import("patch/write.zig");
const merger = @import("patch/merge.zig");

/// One line of a hunk: context, removed or added.
pub const Line = types.Line;
/// One `@@` hunk.
pub const Hunk = types.Hunk;
/// One file's section: header lines, names and hunks.
pub const File = types.File;
/// A parsed patch, borrowing its text.
pub const Patch = types.Patch;
/// Where a parse stopped, and why.
pub const Diagnostics = types.Diagnostics;
/// How `parse` reads.
pub const ParseOptions = types.ParseOptions;
/// Why `parse` stopped.
pub const ParseError = types.ParseError;
/// How `apply` applies.
pub const ApplyOptions = types.ApplyOptions;
/// Whose line endings `apply` compares and writes with.
pub const Endings = types.Endings;
/// What `apply` does with a hunk that does not apply.
pub const Rejects = types.Rejects;
/// Where a hunk applied.
pub const Applied = types.Applied;
/// What became of one hunk.
pub const HunkResult = types.HunkResult;
/// Why `apply` stopped.
pub const ApplyError = types.ApplyError;
/// Whose reading of a hunk: GNU patch's or `git apply`'s.
pub const Dialect = hunk.Dialect;
/// An `@@` line's ranges and heading.
pub const HunkHeader = hunk.Header;
/// A hunk's header line, or null when it is none.
pub const parseHunkHeader = hunk.parseHeader;
/// How `scanHunk` reads: the dialect, `--recount`, where a refusal stopped.
pub const HunkScanOptions = hunk.ScanOptions;
/// What `scanHunk` measured: the header, the extent, the context around the changes.
pub const HunkScan = hunk.Scan;
/// Why a hunk is refused.
pub const HunkScanError = types.ScanError;
/// Check the hunk at the start of a text and measure it, allocating nothing.
pub const scanHunk = hunk.scan;
/// The lines of a scanned hunk, one at a time, allocating nothing.
pub const HunkLines = hunk.HunkLines;
/// Read a unified patch. The result borrows the text.
pub const parse = @import("patch/parse.zig").parse;
/// Write a patch, the bytes it was parsed from or what a caller made of it,
/// forwards or reversed.
pub const write = writer.write;
/// Write one file of a patch.
pub const writeFile = writer.writeFile;
/// How `write` writes.
pub const WriteOptions = writer.WriteOptions;
/// Why `write` refuses a patch.
pub const WriteError = writer.WriteError;
/// git's header lines of a file in fields, null when it has none.
pub const gitHeader = git.read;
/// git's header in fields.
pub const GitHeader = git.Header;
/// Created, deleted, renamed, copied or none of them.
pub const GitHeaderKind = git.HeaderKind;
/// How `gitHeader` reads names.
pub const GitHeaderOptions = git.HeaderOptions;
/// Why `gitHeader` refuses a header.
pub const GitHeaderError = git.HeaderError;
/// What a header says of a binary file.
pub const Binary = git.Binary;
/// One half of a binary patch.
pub const BinaryHunk = git.BinaryHunk;
/// Write a file name as git does, between quotes when it needs them.
pub const writeName = name.write;
/// Read a name between quotes.
pub const readName = name.read;
/// What `readName` read.
pub const QuotedName = name.Quoted;
/// Which names `writeName` quotes.
pub const NameOptions = name.NameOptions;
/// Write a text with one file's hunks applied.
pub const apply = @import("patch/apply.zig").apply;
/// The same, with the hunks that do not apply merged into the text and
/// conflict markers where they disagree with it.
pub const merge = merger.merge;
/// How `merge` applies, merges and writes.
pub const MergeOptions = merger.MergeOptions;
/// What became of one hunk in a `merge`.
pub const MergeResult = merger.MergeResult;
/// Why `merge` stopped.
pub const MergeError = merger.MergeError;

test {
    _ = name;
    _ = @import("patch/hunk.zig");
    _ = git;
    _ = writer;
    _ = @import("patch/parse.zig");
    _ = @import("patch/apply.zig");
    _ = merger;
}
