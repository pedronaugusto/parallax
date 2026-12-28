# Architecture

parallax computes line and sequence differences, three-way merges, inline
refinement and unified-patch parsing and application. Production code depends
on aegis and std. Computation takes borrowed input and never waits on an Io or
calls an OS; writers use the caller's `std.Io.Writer`. Binary classification,
filesystem operations, syntax trees and application policy belong to callers.

This describes the implementation in this repository. Change it with the code
whenever an owner, invariant or decision changes.

## Layers and owners

[ci/layers.zig](../ci/layers.zig) checks the production import graph. Its layers
are ordered from lowest to highest; imports stay in their layer or go downward.
The public facade exports supported types without becoming their state owner.

| Layer | Files and responsibility |
|---|---|
| Comparison, lines and flags | `fit.zig` sizes retained arrays; `compare.zig` owns comparison forms, hashing and equality; `keyed.zig` owns the keyed hash a crowded table turns to; `lines.zig` owns borrowed line views and splitting; `tokens.zig` owns what a cut of a text into tokens is, and the cuts given here; `flags.zig` owns change flags; `interner.zig` owns generic value-to-id mapping; `stop.zig` owns the caller's stop flag. |
| Changes | `change.zig` builds ordered replacement runs from the two flag sets. |
| Line table | `table.zig` assigns dense ids to equal line forms across all inputs. |
| Myers | `myers.zig` owns pruning, the middle-snake search, work accounting and its explicit box stack. |
| Histogram | `histogram.zig` owns occurrence chains and region splitting, falling back to Myers. |
| Patience and slide | `patience.zig` owns unique anchors and their ordered backbone; `slide.zig` compacts flagged changes and scores indentation. |
| One diff | `core.zig` selects an algorithm, slides both sides and builds the script. Lines and generic sequences share this path. |
| Token cleanup | `cleanup.zig` transforms token scripts for semantic or efficiency cleanup. |
| Refinement | `refine.zig` owns token interning, the token diff and mapping its changes to bytes. |
| Hunks | `hunks.zig` groups changes, filters ignorable changes and widens function context. |
| Script | `script.zig` owns the borrowed `Diff` view, statistics and operation iteration. |
| Three-way regions | `threeway.zig` solves overlapping side changes and refines or joins conflicts. |
| Rows | `rows.zig` pairs the lines of a change and walks a hunk side by side. |
| Workspace | `Differ.zig` owns the allocator and retained buffers for all diff, merge and refinement calls. |
| Unified writer | `unified.zig` renders hunks. |
| Word writer and moved lines | `words.zig` renders hunks as a word diff; `Moved.zig` owns the lines of one or more diffs, and `moving.zig` finds the blocks of them that moved. |
| Diff facade | `diff.zig` exports diff/refinement and workspace merge types and owns the one-shot diff convenience owner. |
| Patch types | `patch/types.zig` owns parsed patch records, options, diagnostics and results. |
| Patch names | `patch/name.zig` owns git's quoting of file names. |
| Patch hunks | `patch/hunk.zig` owns the grammar of one hunk, checked and measured in place, in both dialects. |
| Patch parse, apply, write and git's header | `patch/parse.zig` owns a patch's files and arena-backed records; `patch/git.zig` owns the grammar of git's header lines and their fields; `patch/apply.zig` owns offset/fuzz search and writes applied text; `patch/write.zig` writes parsed or built patches, forwards or reversed. |
| Merge writer | `merge.zig` renders regions and iterates marked text. |
| Patch merge | `patch/merge.zig` applies a patch and merges the hunks that do not apply. |
| Patches and root facade | `patch.zig` exports patch contracts; `parallax.zig` names the concerns as namespaces and reexports the types most callers want. |

Paths in the table are under [src](../src). Tests and fixture readers are
separate from the production graph. aegis owns scalar safety types. shakedown and
reactor are the tests' dependencies and preflight is the gate's tool: none is in what
a consumer builds.

## Representation and lifetime

`Lines` borrows the original text and locates lines with `u32` end offsets. A
line includes its terminating newline; a final unterminated line is still a
line. A lone carriage return and NUL are ordinary bytes. Each text must be under
4 GiB and the total line count across one call must fit `u32`; oversized inputs
return `InputTooLarge`. The sequence calls likewise bound their combined length
and require every supplied id to be below `classes`. This keeps offsets and
four-field `Change` records compact without copying input text.

`Differ` owns line ends, ids, scripts, the line table, algorithm scratch, merge
regions and refinement buffers. Results borrow inputs and workspace storage and
are valid until the next workspace call, with one useful exception:
`refine` preserves the line diff it reads, keeping its spans in separate
buffers. Keep inputs alive and use separate workspaces for simultaneous
operations. `deinit` releases the buffers. Capacity
is retained for reuse: warm calls fitting the retained capacities avoid new
allocations. `shrink(keep)` releases all scratch if its total capacity exceeds
`keep`, so the next call may allocate again; it is not a partial trim to a
fixed-size budget.

`diffLines` makes a temporary workspace and copies ends and changes into an
`OwnedDiff`; it still borrows input text. `mergeAlloc` owns rendered output,
measured first and allocated once at its length.
`Interner(T, Context)` owns its lookup storage and stored values, using the
caller's hash/equality contract; values containing slices still require those
slices to remain valid. These convenience owners each store their allocator
and have a non-failing `deinit`.

## Comparison and the diff pipeline

Comparison has one owner: the line table's hash and collision check both use
`compare.zig`. Flags support ignoring all whitespace, changes in whitespace,
end-of-line whitespace or a carriage return at line end, plus ASCII case.
Whitespace means space, tab, newline and carriage return; vertical tab and form
feed stay ordinary. With no whitespace flag, an unterminated final line differs
from the same text with a newline. Hash equality alone never establishes line
equality: the comparison form is checked on collisions.

`compare.hash` is Wyhash with a fixed seed, quick and open to lines written to
share its value. The line table and the refinement's token interner count the
slots their lookups pass over. Past a fixed multiple of the lookups,
`keyed.crowded`, the forms seen so far are hashed again, and those to come, with
SipHash under a BLAKE2 digest of the call's texts. No text can be written to
collide under a key that is its own digest, no entropy is asked of the caller,
and ids are given in first-seen order under either hash, so results never depend
on which was used. `Interner` with a caller's context has the caller's hash.

The splitter has vector and scalar paths. The open-addressed line table packs a
hash tag and id into a `u64` slot, with a separate first-line index for collision
checks. It hashes comparison forms without a normalized copy, prefetches slots
for batches of lines and reuses the preceding id for consecutive identical
lines. Whole lines a side shares with the first (the old text, or a merge's base)
in their common byte prefix and suffix reuse the first side's ids. Every line of
the first side is still interned: this optimization does not change the
whole-file counts used by pruning.

Myers counts both whole inputs, the common ends it trims included; where the trim
leaves nothing on one side, the rest of the other is the change and nothing is
counted. Its per-id `u32` count packs two saturating 16-bit counts; touched ids
are cleared on each run.
Pruning sets aside unmatched and excessively common lines, while minimal mode
keeps lines with a counterpart and disables the give-up shortcuts. The linear
space search uses `i32` diagonals when their range fits, and `i64` otherwise.
Its explicit stack preserves traversal order without recursive stack growth.

Histogram uses occurrence chains with a 64-entry limit and generation-stamped
arrays. Patience uses unique matching lines, optionally constrained by anchors,
and an ordered backbone; its slots are cleared per region. Unanchorable regions
fall back to Myers using that region's counts. A histogram region reads all its
lines and is split at one run, so many runs of one length cost a region each, and
the time is quadratic in them, as git's is. `core.Run.histogram_reads` bounds what the
regions read, and Myers takes those left; only refinement, which has no git output
to match, sets it. These are distinct buffer
strategies, not a shared promise that every algorithm uses stamped arrays.

`core.diff` runs the selected algorithm, compacts both sets of flags and builds
ordered `Change` runs. Sliding chooses placement using indentation when enabled;
histogram can re-diff a region during compaction. Generic sequences use this
same machinery with caller-provided anchors and indentation rather than text
callbacks. Minimal and anchored behavior are options on these algorithms, not
additional public algorithm variants.

`max_work` on line and sequence diffs counts Myers forward/backward sweeps
and the regions histogram and patience take up, each one unit; zero adds no cap.
Remaining work becomes a coarse deletion/insertion when the cap is exhausted,
preserving a valid script. This bounds search reproducibly
without a wall-clock deadline; it is not a count of every scanning or rendering
operation. A caller-raised atomic `stop` is read at work units and regions and
also produces a coarse valid answer. Its timing is caller-controlled, so it
does not promise a reproducible stopping point. Merge and refinement accept
`stop`; their public options do not expose `max_work`.

## Views, hunks and rendering

`Diff.ops`, statistics and hunk iteration read the script without allocating.
Algorithm options decide equality and edit placement. `HunkOptions` separately
decides context, inter-hunk context, ignorable lines and function context:
presentation does not change the script.

Changes join across at most `2 * context + inter_hunk_context` common lines.
An all-ignorable change does not open or extend a hunk by itself but can print
inside another hunk. Context is clamped at file boundaries. Function context
uses the caller's `heading` to include whole functions and preceding comment
lines; its resulting hunks may overlap. The unified writer owns range syntax,
heading search/truncation, context from the new side and missing-newline
markers. Optional file names produce plain unified headers. Application-specific
header formats and function-name rules stay outside the solver.

## Side by side, word diffs and moved lines

Rows say which old line stands beside which new one, and carry the changed spans of
both; drawing them is the caller's. A row walks one hunk, and `Diff.whole` is the hunk
that holds everything, so a whole file and a hunk with context are one iterator. Lines
that did not change pair with themselves. In a change the refinement has already said
which text the two sides keep, in order, so that decides: of all ways to pair lines
that keep the order, the one whose pairs share the most bytes of words. The kept
tokens give the candidates already sorted on both sides, which makes the choice one
pass. What shares nothing is put beside each other in order between the pairs, as GNU
diff's `-y` does with every change. Each change is refined when the walk reaches it,
so a caller that shows one screen pays for one.

A word diff is the unified walk with another painter: `words.zig` hands `writeUnified`
a painter that gathers the numbers of removed and added lines and, at the next
context line, hunk or end, refines the two stretches and writes what they keep and
what they do not. That is the shape of git's `fn_out_consume` and `diff_words_show`
(diff.c), and the reason hunks, headings and ignored lines need no second loop. git
diffs words by Myers with no heuristics and no flags, after taking off common blocks
of 1024 bytes at the end (`trim_common_tail`, xdiff-interface.c), which can move an
edit; the refinement does the same when this writer asks. Words come from the same cut
as anywhere else. The marks belong to a style, `plain` or `porcelain`, and a caller's
`paintWord` colours or replaces them, so git's `--color-words` is a painter and no third
style. Differ and script are the caller's, as for any refinement.

`Moved` finds the lines `--color-moved` finds: git's `add_lines_to_move_detection`,
`mark_color_as_moved`, `adjust_last_block` and `dim_moved_lines` (diff.c), decision for
decision, the rewind after a short block included. git looks over every file of a
diff together and over the lines as they are printed, so a `Moved` is filled with any
number of diffs, through the same writer the caller prints with, and its marks are in
the order the `-` and `+` lines are written. One mark holds what git's modes tell apart:
`zebra` is `alternative`, `dimmed-zebra` is `dimmed`, `blocks` is the mark without either,
and only `plain`, which takes every line by itself, is another search (`every_line`). What git does not
say, where a line came from, is known once a block ends and is in the mark as well.
Which lines count as the same is a comparison or an indentation moved as a whole, never
both, as git refuses the two together. A short block is searched again from its second
line and every place a line might come from is followed at once, so the time is not
linear in all inputs, as git's is not; `max_work`, `stop` and `io` bound it, and past them
the lines left are not marked.

## Refinement and three-way merge

A cut is a way to divide a text into tokens: any value with a method
`next(text, from)` that gives the first token at or after a place. The words,
characters, bytes and spaced words given here are values of one enum with that
method, and a caller's segmenter or pattern is another value used in the same
place, so there is one entry for all of them and no table of Unicode's in the
library. A cut may leave bytes out, which are then compared with nothing: git's
own word diff leaves out the whitespace between words. `Cursor` holds every cut to
what the diff needs, a token in the text, after the last one and not empty, and
cuts a token at a newline, as git cuts the match of a word regex. The starts of
tokens are kept only for a cut that leaves something out.

Refinement cuts the whole old and new runs of a change, so matches can move
across line breaks; `Differ.tokens` is the same refinement over two whole texts.
The answer is given twice, as spans for painting each side by itself and as edits
in byte offsets for whoever writes both at once; the edits are the token script
rewritten in place. Words group letters, digits, underscore and bytes at least
0x80, or runs of space/tab/carriage return; newlines are separate tokens.
Characters are UTF-8 scalars with each invalid byte a separate token; bytes are
individual bytes. Token comparison uses the chosen comparison form. Histogram's
regions read a change's tokens a fixed number of times over and Myers does the rest,
so a long change whose lines each keep a key and change a value costs no more a line
than a short one. Cleanup
runs in tokens before spans are emitted: semantic cleanup favors readable
boundaries and common overlaps; efficiency cleanup removes short equalities
according to `edit_cost`. Each pass over the script is linear: where the
reference scans back over what it has read, `cleanup.zig` keeps the sums it would
find beside each equality. `stop` and `io` are read before each pass; a raised
flag leaves the token diff's script. Spans tile each side's changed lines and never
cross a line end.

A merge interns all three texts in one table, diffs each side against base and
passes both scripts to the region solver. Equal sides or a side with base's own
bytes have whole-side shortcuts, taken before anything is interned; only an
unchanged theirs under a comparison that ignores something first needs ours
diffed. Refinement compares existing ids, avoiding repeated
splitting and hashing. Regions cover our side in order and distinguish
unchanged, ours, theirs, same and conflict. Generic three-way merge uses the
same solver; its `content` callback determines which tokens count as content
when joining conflicts.

Style and level affect regions and belong to merge options. The default level
is `zealous_alnum`: conflicts are narrowed and joined across short gaps or gaps
without letters/digits. `zealous` joins short gaps, `eager` accepts identical
side changes, and `minimal` can conflict on identical changes. `diff3` caps the
level at eager; `zdiff3` moves shared conflict ends into surrounding regions.
Labels, `u32` marker size and resolution (`markers`, `ours`, `theirs`, `both`)
belong to the writer because they change rendered text rather than the solver's
answer. Marker size zero means seven, empty labels add no space, and markers
follow the implementation's CRLF rule. Marker parsing borrows text and allocates
nothing; nested conflicts remain part of the containing side's bytes.

## Unified patches

Parsing owns arena-backed file, hunk and line records and borrows their text
from the caller. It retains extended headers verbatim for callers to interpret,
including header-only sections. Hunk counts are checked, omitted counts mean
one, and missing-newline markers annotate the preceding line. Diagnostics name
the failing input line, which for a patch that ends inside a hunk is the one that
should have followed; malformed syntax returns a named parse error.

The grammar of one hunk, `patch/hunk.zig`, is the owner of every hunk read here and
of any a caller reads with `scanHunk` and `HunkLines`: the header's ranges, the
lines the counts bound, and the markers. A scan walks the hunk once, allocating
nothing, and measures it; the lines are read back on demand, so a caller that keeps
a large patch's text pays nothing per line. Two dialects share it. Both refuse a
text that ends inside a hunk's line: a lost newline and a lost half of the line look
the same, and only a marker says a line has no newline. GNU patch goes on past one
with a warning, which a parse has no way to give. GNU patch's reading is otherwise
lenient where mail and editors damage a patch (a line led by a tab or a newline is
context, any `\` line marks the line before it, a hunk may be context alone). git's
is `git apply`'s rule for rule: the counts decide where a hunk ends, a marker is the
one line right after a line, a hunk that changes nothing is refused, and `recount`
takes the counts from the lines. The two differ at those points only; the ranges,
counts and markers are read once.

Application owns temporary line/hash/search storage and streams to the caller's
writer. Hunks apply in order without overlap. Search starts at the stated line
plus the accumulated offset, then takes the nearest place, the later of two as
near, between the end of the previous hunk and the end of the base; `max_offset`
bounds that range both ways. One pass over the base's lines finds it, so a search
is linear in the base and the hunk, whatever line the hunk states, and `io` is asked
before each whether the calling task is canceled. The base's lines are hashed
once, when a hunk first has to be searched for; a hunk at its stated line is
compared with the lines there. If needed, increasing fuzz ignores context at the
ends.
Asymmetric context constrains a hunk to the appropriate file boundary. Kept
context comes from the base, preserving the text ignored by fuzz. Reverse swaps
added and removed lines; per-hunk results report position, offset, fuzz or
rejection. A reversed hint probes the first failed hunk without silently
changing the requested direction. Fail mode can leave partial writer output;
skip mode continues after rejected hunks. Filesystem edits, binary patch rules
and application-specific three-way patch policy stay with the caller.

Applying over other line endings is one option and no guess: with
`endings = .base` a carriage return before a newline is not compared, and a line the
hunk adds ends as the base's line before it does, by the rule the merge has for its
markers (git's `is_eol_crlf`, xdiff/xmerge.c). For a base in one style that is what
`git apply` leaves of a file it converts to LF, patches and converts back. A last line
without a newline still differs from one with it.

A patch is read without loss and written from what was read. `Patch.trailer`,
`File.raw` and `Hunk.raw` are the stretches of the text each came from, which together
are the whole of it. The writer reads a stretch again and copies it when it says what
the fields say; where a caller changed the fields, or built them, the part is written
from them, a hunk's header without counts of one and a marker in git's words. So an
unread byte (a time after a name, a heading's carriage return, a lost space, a marker
in another language) costs no field, an edited hunk leaves its neighbours as they were,
and no flag says which is which. What the format has no way to say is refused before
anything is written: a name with a newline or a tab in it, a line with none at its end
and no marker, counts that are not the lines'.

Reversing is the same writer. Names, ranges and signs change sides, the lines a change
removes come first again, and of a git header each line becomes what `git diff -R`
prints: modes, object names and rename lines trade places, a created file is a deleted
one. A copy backwards is no copy, a binary patch without its second half has no way
back, and a header line whose two names cannot be told apart cannot be turned; all
three are `IrreversibleHeader`.

A git header's fields are read from the kept lines when asked for, by `git apply`'s
rules (`parse_git_diff_header`, `git_header_name`, `gitdiff_verify_name`, `parse_binary` in
apply.c): the header lines stay the one owner, and a caller that reads none pays
nothing. Quoted names are unquoted into the caller's arena, other names are borrowed.
Modes and object names are given as written. A binary patch's hunks are checked for the
shape of their lines and given as those lines; base 85, zlib and deltas belong to the
caller. Writing a header from fields belongs to who knows the repository.

`patch.merge` is `patch.apply` with one more answer to a hunk that does not apply: a
three-way merge of the hunk's old lines, the lines of the base where it would go and
the hunk's new lines, written by the merge's writer in its styles. `patch --merge` of
GNU patch is the same idea; the merge here is git's. Where the hunk goes is looked for
once more, by the lines it changes, then by the context before them, then by the context
after, each nearest to where it was stated, and is where it was stated when none is
there. It is a function of its own so that a program that only applies does not hold a
merge. A new file's patch over a text that exists merges as two files added under one
name, with an empty base. What the merge takes from the text at either end stays the
text's, so the hunks after it still find the lines there. Lines put where there are none,
by a hunk refused for its order, are a conflict with nothing on the other side: a merge
would have no reason to refuse them, and the patch was refused.

A hunk is not looked for by likeness, by the share of characters it has in common with a
place. Such a search always has a best place, and says of a wrong one only a number;
people take a patch tool that works as git's does for being right or refusing. What fuzz
and a merge do not settle is refused, or shown as a conflict.

## Validation contract

Committed fixture corpora check scripts, unified output, merge text, marker
parsing, patch application and cleanup. Seeded shakedown properties check script
application, span/region coverage, round trips and failure handling. Allocation
failure tests and warm-workspace allocation counts protect ownership; recorded
work-unit bounds and the 64 KiB deep-stack test protect algorithm behavior.
Every local test run smoke-runs the benchmarks and CI compiles them; timings are
measured separately and never used as correctness thresholds.

## Numeric boundaries

The public equivalence-class vocabulary is `ClassId` and `ClassCount` from
aegis id/units. It is shared across line, token and caller interning,
so equal classes deliberately compare across both inputs; the type separates
classes from positions, byte offsets and counts, not one interner instance
from another. Callers still supply one shared interning domain and IDs below
`classes`; `fromRaw` establishes representation, not membership. Runtime-safety
builds check this existing sequence precondition before kernel entry.

`Work` counts Myers sweeps and histogram and patience regions; zero retains the
unlimited policy. Core extracts the cap once and keeps the validated one-unit search
loop raw. The internal cap widens in the same domain to u64, preserving the original
run layout. `Bytes` counts retained storage, and `shrink` compares byte counts. Array
capacity converts at the storage owner by actual element width. The allocator checks
each extent before publishing capacity; disjoint live allocations cannot exceed the
address space. Byte-only accounting therefore retains raw multiplication and addition
inside this owner, wrapped at its declarations. Patch header numbers use checked
multiply/add, and one past a u32 in GNU patch's reading, or past a u64 in git's, is a
malformed header. The line a parse reports stops at u32's maximum. Arena cleanup and
borrowed text remain with the parser.

Raw forms retained at their sites have these reasons:

- Measured boundary: algorithm class arrays, positions, change ranges, packed
  counts, byte/token ends and work counters operate on inputs bounded by the
  workspace/splitter and the sequence contract. Typed class slices are viewed
  as u32 without copying; size/alignment are checked at compile time. The line
  table and interner probe kernels deliberately use the same class domain.
- No danger: `fit.resize` receives the element count of one array only. Single
  workspace owners need no lock or secret guard; atomics only read the caller's
  cancellation flag, whose lifetime remains the caller's contract.
- Design removes the bug class: Reader offsets come from bounded slices and
  patch decimal parsing uses checked arithmetic. Allocated extents and their
  disjoint storage totals cannot overflow the address space; redundant
  arithmetic checks in byte accounting would slow retention without adding
  protection. Public patch ranges retain their u32 representation; signed application offsets and
  counts are widened to i64 before offset/fuzz arithmetic.

No secrets, shared lock/data owners, OS boundaries or protocol state machines
exist in the package.

## Build shape

There is one build module, `parallax`, with one dependency, aegis. Its concerns
are namespaces of the root: `parallax.diff`, `parallax.merge`, `parallax.patch`,
`parallax.interner`, `parallax.lines` and `parallax.compare`, and the root also
declares the types most callers want, the same declarations. A separate module
buys something only where a part's dependencies should not be fetched by users
of the others, or where a part must not link something. No part here has either:
all of them need the same aegis and nothing else, and Zig's lazy analysis already
compiles only what a program's references reach, so a program that names only
`parallax.patch` builds the patch code and what it imports, not the diff
algorithms, unless it calls `patch.merge`.

The layering that separate modules would have enforced is enforced on files.
Merge rendering depends on the diff workspace and its region types; patch
parsing, writing and application depend only on lines, comparison and aegis, and
the merge of a patch on the diff workspace and the merge's writer too; diff depends
on lines, comparison, interning, aegis and the algorithm layers below it. The
source layer graph in [ci/layers.zig](../ci/layers.zig) places every production
file and permits no upward edge. `check-consumer` builds a project that depends
on parallax with aegis alone beside it, and proves the namespaces and the root name
the same declarations. `check-freestanding` builds the library for
wasm32-freestanding, a target with no OS.

[glint.json](../glint.json) takes glint's strict profile, which gates Z026 for a
discarded error, and makes two more of its rules gates: A004 for the adopted IDs, units
and checked integers and P003 for a function's length. They hold over production, tests, benchmarks, examples, the CI
drivers and the build script. A site that keeps a raw form says why in a comment that
points to Numeric boundaries above.
