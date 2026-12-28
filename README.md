# parallax

Work in progress.

parallax is a line diff and a three-way line merge in Zig. Its output is git's,
byte for byte: the same edit scripts under Myers, minimal, patience, anchored and
histogram, the same hunks and unified body, and the same merged text in the
merge, diff3 and zdiff3 styles. The same algorithms diff and merge any sequence
and refine a changed line down to the words or characters that differ, conflict
markers read back as git's rerere reads them, and unified patches parse and apply
with GNU patch's offset and fuzz rules. It does no I/O: every call is pure
computation, a caller's `Io`, when given, is asked only whether the task is
canceled, and a reusable workspace makes no allocation once it is warm.

## Install

Requires Zig 0.17.1. Fetch with
`zig fetch --save "git+https://github.com/pedronaugusto/parallax#v0.5.0"`, then
obtain the `parallax` module through `b.dependency` and add it to your
executable's imports. Computation uses published aegis and std and makes no OS
calls; it builds for every target, wasm32-freestanding included.

## Stability

parallax is 0.x and tracks Zig 0.17.x. A breaking change comes only in a minor release
(0.3 to 0.4), with a CHANGELOG entry saying what changed and what to write instead; a
patch release never breaks.

## Usage

A `Differ` is the workspace every diff goes through; a diff borrows it until the
next call:

<!-- BEGIN GENERATED zig build docs -- usage -->
```zig
const parallax = @import("parallax");

// One workspace for many diffs: once warm it allocates nothing.
var differ: parallax.Differ = .init(gpa);
defer differ.deinit();
const diff = try differ.lines("a\nb\nc\n", "a\nB\nc\nd\n", .{ .algorithm = .histogram });
std.debug.assert(diff.changes.len == 2);
std.debug.assert(diff.stat().added == 2);
// The unified body, as `git diff` prints it.
var out: std.Io.Writer.Allocating = .init(gpa);
defer out.deinit();
try parallax.writeUnified(&out.writer, diff, .{ .function_names = true }, .{});
std.debug.assert(std.mem.eql(u8, out.written(), "@@ -1,3 +1,4 @@\n a\n-b\n+B\n c\n+d\n"));
```
<!-- END GENERATED -->

A merge gives regions in the order of our side, and `merge.write` renders them as
`git merge-file` does:

<!-- BEGIN GENERATED zig build docs -- merge -->
```zig
const parallax = @import("parallax");

var differ: parallax.Differ = .init(gpa);
defer differ.deinit();
const m = try differ.merge("one\nbase\nend\n", "one\nours\nend\n", "one\ntheirs\nend\n", .{ .style = .diff3 });
std.debug.assert(m.conflicts == 1);
for (m.regions) |region| switch (region.kind) {
    .conflict => std.debug.assert(region.ours.start == 1),
    else => {},
};
// The text `git merge-file --diff3` writes.
var out: std.Io.Writer.Allocating = .init(gpa);
defer out.deinit();
try parallax.merge.write(&out.writer, m, .{ .labels = .{ .ours = "HEAD", .base = "base", .theirs = "topic" } });
std.debug.assert(std.mem.startsWith(u8, out.written(), "one\n<<<<<<< HEAD\nours\n||||||| base\nbase\n=======\ntheirs\n>>>>>>> topic\n"));
```
<!-- END GENERATED -->

Refinement, a diff by the caller's own tokens, and generic sequences:

<!-- BEGIN GENERATED zig build docs -- refine -->
```zig
const parallax = @import("parallax");

var differ: parallax.Differ = .init(gpa);
defer differ.deinit();
const old = "let total = sum(a, b);\n";
const new = "let total = sum(a, c);\n";
const diff = try differ.lines(old, new, .{});
// Which words of a changed line differ, as spans that never cross a line.
const refined = try differ.refine(diff, diff.changes[0], .{}, parallax.Tokens.words);
for (refined.new) |span| {
    if (span.changed) std.debug.assert(std.mem.eql(u8, new[span.start..][0..span.len], "c"));
}
// Two whole texts by tokens of one's own: here, the fields between commas.
const Fields = struct {
    pub fn next(_: @This(), text: []const u8, from: usize) ?parallax.Token {
        const start = std.mem.findNonePos(u8, text, from, ",") orelse return null;
        return .{ .start = start, .end = std.mem.findScalarPos(u8, text, start, ',') orelse text.len };
    }
};
const record = "1,New York,2";
const edits = (try differ.tokens(record, "1,New Haven,2", .{}, Fields{})).changes;
std.debug.assert(edits.len == 1);
std.debug.assert(std.mem.eql(u8, record[edits[0].old_start..][0..edits[0].old_len], "New York"));
// Any sequence diffs once interned: here, words.
var interner: parallax.Interner([]const u8, std.hash_map.StringContext) = .init(gpa, .{});
defer interner.deinit();
var a: [3]parallax.ClassId = undefined;
var b: [3]parallax.ClassId = undefined;
try interner.internSlice(&.{ "red", "green", "blue" }, &a);
try interner.internSlice(&.{ "red", "yellow", "blue" }, &b);
const changes = try differ.sequences(&a, &b, .{ .classes = interner.classes() }, .{});
std.debug.assert(changes.len == 1);
std.debug.assert(changes[0].old_start == 1);
```
<!-- END GENERATED -->

Two versions side by side:

<!-- BEGIN GENERATED zig build docs -- rows -->
```zig
const parallax = @import("parallax");

var differ: parallax.Differ = .init(gpa);
defer differ.deinit();
const old = "sum(a, b)\nend\n";
const new = "// add\nsum(a, c)\nend\n";
const diff = try differ.lines(old, new, .{});
var rows = differ.rows(diff, diff.whole(), .{}, parallax.Tokens.words);
while (try rows.next()) |row| {
    // The note stands alone, and the edited line beside what it was.
    if (row.new == 0) std.debug.assert(row.old == null);
    if (row.new == 1) std.debug.assert(row.old == 0);
    for (row.new_spans) |span| {
        if (span.changed and row.old != null) std.debug.assert(std.mem.eql(u8, new[span.start..][0..span.len], "c"));
    }
}
```
<!-- END GENERATED -->

A word diff:

<!-- BEGIN GENERATED zig build docs -- words -->
```zig
const parallax = @import("parallax");

var differ: parallax.Differ = .init(gpa);
defer differ.deinit();
const diff = try differ.lines("the cat sat\n", "the old dog sat\n", .{});
// As `git diff --word-diff` prints it.
var out: std.Io.Writer.Allocating = .init(gpa);
defer out.deinit();
try parallax.writeWords(&out.writer, &differ, diff, .{}, parallax.Tokens.spaced, .{});
std.debug.assert(std.mem.eql(u8, out.written(), "@@ -1 +1 @@\nthe [-cat-]{+old dog+} sat\n"));
```
<!-- END GENERATED -->

Lines that moved, marked in the order they are written:

<!-- BEGIN GENERATED zig build docs -- moved -->
```zig
const parallax = @import("parallax");

var differ: parallax.Differ = .init(gpa);
defer differ.deinit();
const diff = try differ.lines(
    "first(one, two, three, four);\nkept\n",
    "kept\nfirst(one, two, three, four);\n",
    .{},
);
var moved: parallax.Moved = .init(gpa);
defer moved.deinit();
// Every diff that is written, with the hunks it is written with.
try moved.addDiff(diff, .{}, .{});
const marks = try moved.find(.{});
// The first line written is the removed one, and it went to the second.
std.debug.assert(marks.len == 2);
std.debug.assert(marks[0].counterpart == 1);
```
<!-- END GENERATED -->

A patch parses into files and hunks, and applies where its text is found:

<!-- BEGIN GENERATED zig build docs -- patch -->
```zig
const parallax = @import("parallax");

const text =
    \\--- a/notes.txt
    \\+++ b/notes.txt
    \\@@ -2,3 +2,3 @@
    \\ two
    \\-three
    \\+THREE
    \\ four
    \\
;
var patch = try parallax.patch.parse(gpa, text, .{});
defer patch.deinit();
// The base has gained a line at the top: the hunk applies one line on.
var out: std.Io.Writer.Allocating = .init(gpa);
defer out.deinit();
var results: [1]parallax.patch.HunkResult = undefined;
try parallax.patch.apply(gpa, &out.writer, "zero\none\ntwo\nthree\nfour\n", patch.files[0], .{ .fuzz = 2 }, &results);
std.debug.assert(std.mem.eql(u8, out.written(), "zero\none\ntwo\nTHREE\nfour\n"));
std.debug.assert(results[0].applied.offset == 1);
```
<!-- END GENERATED -->

A hunk that does not apply can be merged instead of left out:

<!-- BEGIN GENERATED zig build docs -- patch-merge -->
```zig
const parallax = @import("parallax");

const text =
    \\--- a/notes.txt
    \\+++ b/notes.txt
    \\@@ -1,3 +1,3 @@
    \\ one
    \\-two
    \\+TWO
    \\ three
    \\
;
var patch = try parallax.patch.parse(gpa, text, .{});
defer patch.deinit();
// The line the hunk changes was changed here too.
var out: std.Io.Writer.Allocating = .init(gpa);
defer out.deinit();
const conflicts = try parallax.patch.merge(gpa, &out.writer, "one\n2\nthree\n", patch.files[0], .{}, null);
std.debug.assert(conflicts == 1);
std.debug.assert(std.mem.eql(u8, out.written(),
    \\one
    \\<<<<<<< ours
    \\2
    \\=======
    \\TWO
    \\>>>>>>> theirs
    \\three
    \\
));
```
<!-- END GENERATED -->

A patch of git's reads in fields, and any patch is written back, or reversed:

<!-- BEGIN GENERATED zig build docs -- git-patch -->
```zig
const parallax = @import("parallax");

const text =
    \\diff --git a/notes.txt b/log.txt
    \\similarity index 50%
    \\rename from notes.txt
    \\rename to log.txt
    \\--- a/notes.txt
    \\+++ b/log.txt
    \\@@ -1,2 +1,2 @@
    \\ one
    \\-two
    \\+TWO
    \\
;
var patch = try parallax.patch.parse(gpa, text, .{});
defer patch.deinit();
// What git's lines before the hunks say.
var arena: std.heap.ArenaAllocator = .init(gpa);
defer arena.deinit();
const header = (try parallax.patch.gitHeader(arena.allocator(), patch.files[0], .{})).?;
std.debug.assert(header.kind == .rename);
std.debug.assert(std.mem.eql(u8, header.new_name.?, "log.txt"));
// The patch as it was, and as `git diff -R` prints it.
var out: std.Io.Writer.Allocating = .init(gpa);
defer out.deinit();
try parallax.patch.write(&out.writer, patch, .{});
std.debug.assert(std.mem.eql(u8, out.written(), text));
out.clearRetainingCapacity();
try parallax.patch.write(&out.writer, patch, .{ .reverse = true });
std.debug.assert(std.mem.startsWith(u8, out.written(), "diff --git b/log.txt a/notes.txt\n"));
std.debug.assert(std.mem.endsWith(u8, out.written(), " one\n-TWO\n+two\n"));
```
<!-- END GENERATED -->

## Design

[Architecture](docs/design.md) records the layers, ownership and invariants.

Every line becomes a dense `u32` id. The texts are split at `\n` without copying
them; each line is hashed once while it is scanned, the comparison form under the
whitespace flags streamed into the hash with no copy, and bytes are compared only
when two hashes meet. Lines that crowd the table, many sharing one hash, are
hashed again under a key taken from the texts themselves, so interning is linear
in any input. The algorithms then work on ids alone: arrays indexed by id
replace every hash map, and making one ready for a region costs the size of the
region, not of the file.

Myers has git's shape: the common ends trimmed, lines with no counterpart and
lines too common to matter set aside, the linear-space middle-snake split, and
git's give-up rules, which change the answer on large or noisy input and so are
kept exactly. Patience and histogram are git's decision for decision, including
the regions they hand to Myers. Every run of changes is then slid where git puts
it, by the indentation heuristic or to line up with a change on the other side.
Every recursion in git is an explicit work stack here, taken in the same order,
so stack use is constant: the deep inputs diff on a 64 KiB stack.

`Options.max_work = .fromRaw(n)` caps the work a diff may do, in Myers sweeps and
histogram or patience regions; past it each stretch left is described as one
deletion and one insertion. The cap is a count, not a clock, so the answer is the
same on every machine. `Options.stop` is the flag a caller
raises instead, from any thread, when it no longer wants the answer: it is read
once per sweep and once per region, and from then on the rest is described the
same way, so the call returns soon with a script that is still correct. Merges
and refinements take it too; a refinement's cleanup reads it before each of its
passes and, once it is raised, leaves the token script as it is.

A merge interns its three texts into one table, diffs both sides against the
base, and walks the two scripts as git does. The style and level decide whether a
conflict is narrowed to the lines that really differ, joined with a close
neighbour, or (zdiff3) trimmed of the lines both sides share at its ends. The
result is regions; labels, marker size and how a conflict resolves are the
writer's.

### Comparison

| `Compare` field | git | Lines that are the same |
|---|---|---|
| `whitespace.all` | `-w` | ignoring every whitespace byte |
| `whitespace.change` | `-b` | ignoring how much whitespace, not whether |
| `whitespace.at_eol` | `--ignore-space-at-eol` | ignoring whitespace at the end |
| `whitespace.cr_at_eol` | `--ignore-cr-at-eol` | ignoring a carriage return before the newline |
| `ignore_case` | none | ignoring ASCII case |

Whitespace is git's class: space, tab, newline and carriage return. Vertical tab
and form feed are ordinary bytes. With no flag a final line without a newline
never equals the same text with one; under any whitespace flag the newline is
whitespace and the two can match.

### Hunks and the unified body

`HunkOptions` has git's `-U`, `--inter-hunk-context`, `--ignore-blank-lines`
and `-W`: `function_context` widens each hunk to the whole function around its
changes, from its function line, with the comment lines above it, to the next
one, and changes in one function share a hunk, as git's do (git's hunks then
sometimes overlap, and so do these). `writeUnified` writes the `@@` lines, the
function line under `function_names`, context taken from the new side as git
prints it, and `\ No newline at end of file`.

The caller's rules come as a context, `.{}` for none, as std's sort takes its
`lessThan`: each method it has is called, inlined. `heading` says which lines
start a function and what a hunk shows of one (without it, `cFunction`, git's
default rule); `ignore` is git's `-I`, a test of each line given with its
newline; `paint` is handed each line, what it is, its sign and its number, and
writes it instead of `writeLine`: how a caller colours the diff, as git's
`--color` does. Its errors pass through `writeUnified`.

### Sequences and refinement

`Interner(T, Context)` gives any type dense ids, with `Context` as std's hash maps
take it, and `Differ.sequences` diffs two id sequences with every algorithm, the
work cap, and the anchors and indentation of the caller's context when it has
them (`anchor`, `indentOld` and `indentNew`); `Differ.mergeSequences` reads the
context's `content`, as git's line merge reads letters and digits.

`Differ.refine` takes one change of a line diff and cuts its old lines and its
new lines into tokens; `Differ.tokens` does the same with two whole texts, which
is a diff by word or by character in one call. The last argument is the cut:

- `Tokens.words`: runs of letters, digits, `_` and bytes from 0x80; runs of
  spaces, tabs and carriage returns; any other byte alone;
- `Tokens.chars`: UTF-8 scalars, a byte that starts none on its own;
- `Tokens.bytes`;
- `Tokens.spaced`: runs of bytes that are not whitespace, which is left out:
  git's words;
- or a value of the caller's with a method
  `next(text: []const u8, from: usize) ?Token`, the first token at or after
  `from`: graphemes and words by Unicode's rules from a segmenter, the matches
  of a pattern, the fields of a record.

What a cut leaves out between tokens is not compared. A token that goes past a
newline is cut there. A cut of the caller's that can fail keeps its error and gives
null.

The whole runs are cut, not line by line, so a word that moved across a line
break is found. The token ids are diffed and slid, and come back as byte spans,
changed or not, that cover the lines and never cross a line end, and as
`changes`, the edits of the old text in bytes. Where one side is empty the
other is one changed span per line. Tokens compare under the
options' `Compare`, so case and whitespace can be overlooked inside a line too.
The tokens are diffed by histogram unless `algorithm` says otherwise; in a change of
many thousands of tokens Myers takes over once histogram has read them a fixed number
of times.

`RefineOptions.cleanup` runs one of two cleanups over the token script first,
measured in tokens. `.semantic` is for a reader: an equality no longer
than the edits on both sides of it goes, each edit between two equalities slides
to the best word or line boundary, and what a deletion ends with and the
insertion after it starts with becomes an equality. `.efficiency` is for a
machine: an equality shorter than `edit_cost` between edits goes.

### Word diffs

`writeWords` writes a line diff as `git diff --word-diff` prints it: the new text, with
what went and what came between `[-` `-]` and `{+` `+}`, or in `porcelain` a line for
each piece. `Tokens.spaced` makes the words git makes; any other cut stands for a
`--word-diff-regex`. git diffs words by Myers with no cleanup, so `RefineOptions` has no
say here. A context's `paint` is handed the file and hunk lines, and its `paintWord`
every piece with its marks, to colour or to replace.

### Moved lines

`Moved` finds what `git diff --color-moved` finds: removed lines that were added again
elsewhere. Add the diffs that are written, all files of them, and `find` gives a mark for
each `-` and `+` line in the order they are written: the line it went to or came from,
whether it is in the other of two blocks side by side (git's alternative colour), and
whether it is one git would dim. A block has to hold twenty letters and digits, as in
git; `every_line` is git's `plain`. Lines are the same under a comparison
(`--color-moved-ws`), or when a whole block was indented by one amount. A text of one
line over and over takes quadratic time, as in git: `max_work`, `stop` and `io` bound it.

### Side by side

`Differ.rows` walks a hunk of a line diff, or all of it (`diff.whole()`), as rows: the
number of the old line, of the new one, or of both when they stand beside each other,
and the spans that differ in the two. It draws nothing. A line the diff kept stands
beside itself. In a change, the lines that share words after the refinement are
paired, in order and so that the pairs share the most text, and what lies between
them stands beside each other from the top, as in GNU `diff -y`. A change is refined
when the walk reaches it.

### Patches

`patch.parse` reads a unified patch with any number of files. The lines before a
file's `---` are its header, kept verbatim; a section with a git header and no `---`,
such as a mode change, is a file with no names and no hunks. A hunk must hold the
lines its header counts, or the parse stops with `error.HunkLengthMismatch` and
`Diagnostics` says on which line; a text that ends inside a hunk's line was cut, and
stops it too. `\ No newline at end of file` marks the line before it; a carriage
return stays in a line's text.

`patch.gitHeader` reads git's lines of a header in fields: created, deleted, renamed
or copied, both names, modes, object names, similarity, and the halves of a binary
patch. Names are unquoted and lose their `a/` and `b/` (`strip`). Lines `git apply`
refuses are refused, by name. Base 85, zlib and binary deltas are the caller's, and so
is what to do with the files. `patch.readName` and `patch.writeName` are git's quoting
of names by itself.

`patch.write` writes a parsed patch as it was, byte for byte: what no field holds,
such as a time after a name or the text of a mail around the patch, is kept in `raw`
and `trailer`. A file or a hunk whose fields a caller changed is written from the
fields, and one built from nothing is too. `reverse` writes the patch that takes this
one back, header included, as `git diff -R` prints it. What a patch cannot hold, and a
header that has no way back (a copy, a binary patch with one half), is refused before a
byte is written.

A caller that keeps the patch text and reads its own file headers, as `git apply`
does, takes the hunks alone. `patch.scanHunk` checks the hunk at the start of a text
and measures it without allocating (its counts, the bytes it holds, the context lines
around its changes), and `patch.HunkLines` reads its lines back one at a time. Both
read either dialect: `.gnu` is the reading `parse` uses, and `.git` is `git apply`'s,
which ends a hunk where its counts do, takes a `\ No newline` marker only right after
a line, refuses a line that begins with a tab and a hunk that changes nothing, and with
`recount` takes the counts from the lines instead.

`patch.apply` writes the base with one file's hunks applied, by GNU patch's
rules. Hunks apply in order, each after the end of the one before. A hunk is
looked for at its stated line plus the offset the hunks before it found, then
at the nearest line it matches at, the later of two as near, within `max_offset`;
failing that, again with up to `fuzz` context lines ignored at each end. A search
takes time linear in the base's lines and the hunk's, and `io` is asked before
each whether the calling task is canceled. A hunk stated at the first line with
less context at its start than at its end only applies there, and one with less at
its end only at the end of the file, until the fuzz makes up the difference.
Context lines are taken from the base,
never from the patch, so ignored context is kept. `reverse` applies the patch
backwards. Each hunk reports where in the base it applied, its offset and the fuzz it
took, or that it was rejected; lines a hunk adds past the base's end go to its end.
`rejects = .skip` goes on past a rejected hunk, as GNU patch does, and `.fail` stops
at it. With `reversed_hint`, a first hunk that
does not apply is looked for the other way round too, and the hint says whether
it was found there: GNU patch's "Reversed (or previously applied) patch
detected!". The patch still applies as given; applying it again with `reverse`
flipped is what GNU patch's `-t` does.

A base with `\r\n` at its line ends and a patch without, or the other way round, need
`endings = .base`: both endings compare as one, and a line a hunk adds ends as the
base's line before it does. In a file of one style that is what `git apply` leaves
where git converts line endings.

`patch.merge` applies the same way, and merges a hunk that does not apply: its old
lines, the text's lines where it would go and its new lines are a three-way merge, with
the merge's styles, levels, labels and marker size. The place is where the lines it
changes are, else where the context before or after them is, each the nearest to where
it was stated, else that line. A text that already has the change is left as it is, and
a patch that creates a file that is there conflicts with all of it. It returns the
number of conflicts, and `results` says of each hunk whether it applied or was merged.
GNU patch has this as `--merge`; the merge here is git's.

### Merge styles and levels

| `Level` | git | |
|---|---|---|
| `minimal` | `XDL_MERGE_MINIMAL` | the same change on both sides is still a conflict |
| `eager` | `XDL_MERGE_EAGER` | the same change on both sides is taken once |
| `zealous` | the merge machinery | conflicts narrowed; three lines or fewer apart joined |
| `zealous_alnum` | `git merge-file`, the default | and joined across lines with no letter or digit |

diff3 is capped at eager, as in git. `Resolve` is `markers`, `ours`, `theirs` or
`both` (git's union).

Under a whitespace flag a last line without a newline can match one with it. The
merge then keeps ours, and lines theirs adds after it are written on the same line,
byte for byte as git writes them.

`Differ.mergeSequences` merges any three interned sequences the same way, in
every style and level; `content` tells `.zealous_alnum` which tokens count as
having a letter or digit. `merge.parseMarkers` reads marked text back, one part
at a time and allocating nothing: plain text, or a conflict with our side, the
base when there is one, their side and the labels. It reads markers as git's
rerere does, a conflict nested in a side staying in that side, and also takes a
marker alone on its line, which `write` writes for an empty label.

## API

| Call | Does |
|---|---|
| `Differ.init(gpa)`, `deinit`, `shrink(keep)` | The workspace; `shrink` releases its scratch when it holds more than `keep` bytes |
| `differ.lines(old, new, options)` | The line diff of two texts, as a `Diff` borrowing the inputs and the workspace |
| `differ.sequences(old, new, options, context)` | The diff of two sequences of ids below `options.classes` |
| `differ.merge(base, ours, theirs, options)` | The three-way merge, as regions |
| `differ.mergeSequences(base, ours, theirs, options, context)` | The three-way merge of id sequences below `options.classes` |
| `differ.refine(diff, change, options, cut)` | The changed and unchanged spans inside one change |
| `differ.tokens(old, new, options, cut)` | The same for two whole texts: a diff by word, character or the caller's tokens |
| `differ.rows(diff, hunk, options, cut)` | A hunk or a whole diff side by side, row by row, with the spans of both lines |
| `Moved` | The removed lines that were added elsewhere: `addDiff`, `addLine`, `addBreak`, then `find(options)` for a mark a line |
| `Interner(T, Context)` | Dense ids for any type: `intern`, `internSlice`, `classes`, `get`, `rehash`, `clear` |
| `diffLines(gpa, old, new, options)` | A one-shot diff that owns its memory |
| `diff.stat()`, `diff.ratio()` | Lines added and removed; the matched share of both sides |
| `diff.ops()`, `diff.hunks(options)`, `diff.whole()` | The script as steps, as hunks (`next(context)`), and as one hunk of every line; none allocates |
| `writeUnified(w, diff, options, context)` | The unified body, optionally with `---`/`+++` lines, each line through the context's `paint` where it has one |
| `writeWords(w, differ, diff, options, cut, context)` | The same with its changes word by word, as `git diff --word-diff`, each piece through the context's `paintWord` where it has one |
| `writeLine(w, line)` | One line of the body, plain, as a painter writes the lines it leaves uncoloured |
| `merge.write(w, merge, options)` | The merged text with labels, marker size and resolution |
| `merge.mergeAlloc(gpa, base, ours, theirs, .{ .merge, .write })` | Merge and write in one call |
| `merge.parseMarkers(text, options)` | The text and conflicts of marked text, one part at a time |
| `patch.parse(gpa, text, options)` | The files and hunks of a unified patch, borrowing the text |
| `patch.gitHeader(arena, file, options)` | What git's lines before a file's hunks say, in fields |
| `patch.write(w, patch, options)`, `patch.writeFile` | A patch as it was read, or as it was changed, forwards or reversed |
| `patch.writeName(w, name, options)`, `patch.readName` | A file name in git's quoting |
| `patch.apply(gpa, w, base, file, options, results)` | The base with one file's hunks applied, and each hunk's result |
| `patch.merge(gpa, w, base, file, options, results)` | The same with the hunks that do not apply merged, and the number of conflicts left as markers |
| `patch.scanHunk(text, options)` | One hunk checked and measured in place, in either dialect |
| `patch.HunkLines` | The lines of a scanned hunk, one at a time, allocating nothing |

Every text given to a diff or a merge, and the base given to `patch.apply`, is under
4 GiB, and the texts of one call hold fewer than 2^32 lines between them; anything
larger is `error.InputTooLarge`. Past that, a diff, merge or refinement fails only
with `error.OutOfMemory`, or with `error.Canceled` when it was given an `io`;
the calls in `patch` have errors of their own, named in their error sets.

There is one module, `parallax`, and its concerns are namespaces of it:
`parallax.diff`, `parallax.merge`, `parallax.patch`, `parallax.interner`,
`parallax.lines` and `parallax.compare`. The root also declares the types most
callers want (`parallax.Differ`, `parallax.Lines`, ...), the same declarations.
None of the parts has a dependency or a link of its own, so a program that names
only `parallax.patch` compiles only what the patch code reaches.
`ClassId` distinguishes an equivalence class from a position; `ClassCount`,
`Work` and `Bytes` distinguish counts in public options and scratch retention.
Use `fromRaw` when importing a raw value, and `raw()` only at an explicit
representation boundary. `Differ.shrink(.fromRaw(n))` retains scratch up to
n bytes before releasing it all. The library depends on aegis and std; preflight,
shakedown and reactor are development's, through
[bay](https://github.com/pedronaugusto/bay), and a project that depends on parallax
never sees them.

## Scope

- No header written from a repository's state, no funcname drivers and no colour:
  those are git's policy, built on top.
- No binary rule: any bytes diff and merge, NUL included. Deciding that a file is
  binary is the caller's.
- No rename or copy similarity, no directory diff and no binary deltas.
- No wall-clock deadline: `max_work` is the reproducible cap.
- No files: `patch.apply` applies hunks to a text. Moving and creating files, checking
  object names, binary data and whitespace fixing are git's, layered on what
  `patch.gitHeader` reads.
- No place guessed by likeness for a hunk: one is found by its lines, less the context
  `fuzz` lets go, or it is refused or merged.
- No structural (syntax-tree) diff or merge.

## Platforms

Every target Zig supports, wasm32-freestanding included. parallax only computes, over
an `Allocator` and a `std.Io.Writer` the caller gives. Nothing is serialised, so byte
order never matters; the byte scans that use vectors have a scalar twin,
and a test holds the two to the same answer.

## Built with

**tycho**, every coding agent in one folder (in development), and the Zig packages it
is built from.

## Testing

`bay test` runs the suite and the usage example. git's own output is the
reference: a corpus captured once from git 2.55 and committed as data
(`testdata/git-2.55/`, 2.4 MB) holds edit scripts for 600 pairs under every
algorithm, 1,483 unified bodies across context, inter-hunk context, headings, the
whitespace flags, `--ignore-blank-lines` and `-I`, and 3,015 merges in every style,
algorithm, label, marker size and resolution, with `merge-tree`'s blobs for the
merge machinery's level and whitespace options, and 282 whole-function bodies
(`-W`). parallax must reproduce every byte, and the merges again over interned
lines. git's rerere is the reference for reading markers back: 680 marked texts
(git merge-file's in every style and three marker sizes, malformed, nested and
random ones) must parse, or fail, as rerere parses them, conflict for conflict.
360 word diffs from git 2.56 (`testdata/git-2.56/`), plain and porcelain, by git's words
and by a regex's, must come out byte for byte, and in 400 more diffs, of one file and of
two, the moved lines must be marked as its `--color-moved` colours them, in three modes
and under its whitespace flags.
GNU patch 2.8 is the reference for applying: 488 applications captured from it
(`testdata/gnu-patch-2.8/`) cover offsets, fuzz, reverse and rejected hunks, and
400 more in its batch mode the patches it takes for reversed or already applied;
parallax must write the same text and report the same fuzz and offset for every
hunk. A reference implementation of the cleanups (version 20241021) is their
reference: its diffs of 609 text pairs, cleaned up by parallax's passes, must come out as its own
semantic and efficiency cleanups leave them.

Properties run through shakedown on over 26,000 seeded cases in every `bay test`,
with failures shrunk and printed as replayable tapes. Select a property with
`-Dtest-filter` and set `SHAKEDOWN_TAPE` to replay it, or `SHAKEDOWN_SEED` to
choose another seed. The same properties run under the fuzzer
with `bay test --fuzz`: every script applies, under every algorithm,
comparison, work cap and a raised stop flag, for lines and for id sequences; a
minimal script is never longer; hunks hold their changes, with whole functions
too; lines of one form always match; refined spans tile every changed line under
every cleanup and the unchanged ones read the same on both sides; side by side, every
line has its row; a merge's
regions cover our side in order, an unchanged side gives the other, the markers
read back give each side's lines and resolution, and the merge over interned
lines gives the same regions. A written patch parses back to its hunks and
applies forwards and backwards with no reversed hint, the parse takes any bytes,
failing only with its own errors, what it reads is written back byte for byte, and
marked text of any shape reads back as parts that tile it. A patch merged into any
text leaves as many conflicts as its markers read back. Every line said to have moved
has its counterpart on the other side. A warm workspace is counted to make no
allocation, every allocation failure is survived without a leak, the adversarial workloads are
held to recorded work units and scripts, a stop flag raised before or during a
diff ends it with a script that applies, and the deep inputs run on a 64 KiB
stack.

`bay bench` builds the programs into `zig-out/bench` and times parallax's
own workloads in ReleaseFast: large files with few and many edits, the
adversarial shapes, many small diffs through one workspace with their latency and
allocations, the whitespace flags, merges with many conflicts, the refinement of
every replaced line, patches parsed and applied as they are, shifted and with their
context changed, and hunks widened to whole functions. `bay
bench-corpus -- --repo <git repository> --out <directory>` collects the
changed files of a range of real history (Linux v6.11..v6.12 unless `--range`
says otherwise) into a directory outside this repository, checked against
`bench/linux-v6.11-v6.12.manifest`; `zig-out/bench/bench --corpus <directory>`
then also times every changed file of the range, the large ones apart, and the
merges of its merge commits. `bay cli -Doptimize=ReleaseFast` builds
`bench/cli`, a small command that diffs, merges and applies files, for timing
parallax end to end against other tools. Run `zig-out/bench/bench` with `--json`,
`--runs N`, `--only W1,W5` or `--smoke` for smaller inputs. Every `bay test`
smoke-runs all three programs, including a tiny Git history for the corpus writer.

## Licence

MIT. See [LICENSE](LICENSE).
