//! One diff of two id sequences: the algorithm, the slide on both sides, and
//! the script read off the flags. Lines and generic sequences both come
//! through here; they differ only in where indentation and anchors come
//! from.

const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Flags = @import("flags.zig").Flags;
const fit = @import("fit.zig");
const change = @import("change.zig");
const Change = change.Change;
const Algorithm = change.Algorithm;
const myers = @import("myers.zig");
const histogram = @import("histogram.zig");
const patience = @import("patience.zig");
const slide = @import("slide.zig");
const Lines = @import("lines.zig").Lines;

pub const Buffers = struct {
    myers: myers.Buffers = .{},
    histogram: histogram.Buffers = .{},
    patience: patience.Buffers = .{},
    flags_a: std.ArrayList(u8) = .empty,
    flags_b: std.ArrayList(u8) = .empty,
};

/// A count of Myers sweeps and of histogram and patience regions, distinct
/// from lines and bytes.
pub const Work = aegis.units.Count(struct {}, u32);
/// Whether a caller asked a diff to stop.
pub const Raised = @import("stop.zig").Raised;
/// A caller's stop flag (`stop.zig`).
pub const Stop = @import("stop.zig").Stop;
/// The same count in 64 bits, as the algorithms keep it.
pub const KernelWork = aegis.units.Count(Work.Domain, u64);
comptime {
    aegis.assert.invariant(@sizeOf(Work) == @sizeOf(u32), "@sizeOf(Work) == @sizeOf(u32)");
    aegis.assert.invariant(@sizeOf(KernelWork) == @sizeOf(u64), "@sizeOf(KernelWork) == @sizeOf(u64)");
}

/// What a diff can fail with: memory, or the caller's task canceled.
pub const Error = myers.Error;

pub const Run = struct {
    algorithm: Algorithm,
    minimal: bool,
    max_work: KernelWork,
    classes: u32,
    indent_heuristic: bool,
    /// What histogram's regions may read before Myers takes the rest. Git
    /// has no such bound, so a diff that is to be git's leaves it.
    histogram_reads: u64 = std.math.maxInt(u64),
    stop: ?*const Stop = null,
    io: ?std.Io = null,
};

/// `Source` has `fn anchor(Source, u32) bool` for old lines and
/// `fn indentOld(Source, u32) i32` and `fn indentNew(Source, u32) i32`.
/// The script is appended to `out`; the result is the Myers sweeps spent.
pub fn diff(
    comptime Source: type,
    gpa: Allocator,
    source: Source,
    bufs: *Buffers,
    a: []const u32,
    b: []const u32,
    run: Run,
    out: *std.ArrayList(Change),
) Error!u64 {
    try fit.resize(gpa, &bufs.flags_a, a.len + 2);
    try fit.resize(gpa, &bufs.flags_b, b.len + 2);
    const fa: Flags = .whole(bufs.flags_a.items, @intCast(a.len));
    const fb: Flags = .whole(bufs.flags_b.items, @intCast(b.len));
    var c: myers.Context = .{
        .gpa = gpa,
        .classes = run.classes,
        .minimal = run.minimal,
        // docs/design.md#numeric-boundaries; validated sweep cap enters the raw one-unit search kernel.
        .max_work = run.max_work.raw(),
        .stop = run.stop,
        .io = run.io,
        .buffers = &bufs.myers,
    };

    switch (run.algorithm) {
        .myers => try myers.whole(&c, a, b, fa, fb),
        .histogram => try histogram.diff(&c, &bufs.histogram, a, b, fa, fb, run.histogram_reads),
        .patience => try patience.diff(Anchor(Source), .{ .source = source }, &c, &bufs.patience, a, b, fa, fb),
    }

    const rediff_a: ?slide.Rediff = if (run.algorithm == .histogram) .{ .context = &c, .other_ids = b } else null;
    const rediff_b: ?slide.Rediff = if (run.algorithm == .histogram) .{ .context = &c, .other_ids = a } else null;
    try slide.compact(IndentOld(Source), .{ .source = source }, run.indent_heuristic, fa, a, fb, rediff_a);
    try slide.compact(IndentNew(Source), .{ .source = source }, run.indent_heuristic, fb, b, fa, rediff_b);

    try change.build(gpa, out, fa, fb);
    return c.work;
}

fn Anchor(comptime Source: type) type {
    return struct {
        source: Source,
        const Self = @This();
        pub fn at(s: Self, i: u32) bool {
            return s.source.anchor(i);
        }
    };
}

fn IndentOld(comptime Source: type) type {
    return struct {
        source: Source,
        const Self = @This();
        pub fn of(s: Self, i: u32) i32 {
            return s.source.indentOld(i);
        }
    };
}

fn IndentNew(comptime Source: type) type {
    return struct {
        source: Source,
        const Self = @This();
        pub fn of(s: Self, i: u32) i32 {
            return s.source.indentNew(i);
        }
    };
}

/// Lines of a diff, where the slide finds indentation and patience finds
/// anchors.
pub const LineSource = struct {
    old: Lines,
    new: Lines,
    anchors: []const []const u8,

    pub fn anchor(s: LineSource, i: u32) bool {
        const line = s.old.get(i);
        for (s.anchors) |a| if (std.mem.startsWith(u8, line, a)) return true;
        return false;
    }
    pub fn indentOld(s: LineSource, i: u32) i32 {
        return slide.lineIndent(s.old.get(i));
    }
    pub fn indentNew(s: LineSource, i: u32) i32 {
        return slide.lineIndent(s.new.get(i));
    }
};

/// A caller's id sequences, with the anchors and indentation of the
/// caller's context where it has them: `anchor(i: u32) bool` for an old
/// position, and `indentOld(i: u32) i32` with `indentNew(i: u32) i32`, -1
/// for a blank token.
pub fn SequenceSource(comptime Context: type) type {
    const has_indent = std.meta.hasMethod(Context, "indentOld");
    if (has_indent != std.meta.hasMethod(Context, "indentNew")) @compileError("a sequence context has both indentOld and indentNew or neither");
    return struct {
        context: Context,
        const Self = @This();

        /// Whether the slide asks the indentation heuristic.
        pub const indent_heuristic = has_indent;

        pub fn anchor(s: Self, i: u32) bool {
            if (comptime std.meta.hasMethod(Context, "anchor")) return s.context.anchor(i);
            return false;
        }
        pub fn indentOld(s: Self, i: u32) i32 {
            if (comptime has_indent) return s.context.indentOld(i);
            return -1;
        }
        pub fn indentNew(s: Self, i: u32) i32 {
            if (comptime has_indent) return s.context.indentNew(i);
            return -1;
        }
    };
}

/// No anchors and no indentation: the merge machinery's diffs.
pub const Plain = struct {
    pub fn anchor(_: Plain, _: u32) bool {
        return false;
    }
    pub fn indentOld(_: Plain, _: u32) i32 {
        return -1;
    }
    pub fn indentNew(_: Plain, _: u32) i32 {
        return -1;
    }
};
