//! The hash a table falls back on. `compare.hash` is quick and spreads the
//! lines texts have, but it is one fixed function, and lines can be written
//! that all share its value. A table that has passed over more slots than
//! spread hashes make it pass over hashes its lines again under a key drawn
//! from the texts themselves: a line's value then depends on every byte of
//! the call's input, so no text can be written to share one, and the same
//! inputs still take the same steps on every machine.

const std = @import("std");
const expect = @import("shakedown").expect;
const compare_mod = @import("compare.zig");
const Compare = compare_mod.Compare;

const SipHash = std.crypto.auth.siphash.SipHash64(1, 3);
const Digest = std.crypto.hash.blake2.Blake2b128;

/// What `hash` is keyed with.
pub const Key = [SipHash.key_length]u8;

comptime {
    if (Digest.digest_length != SipHash.key_length) @compileError("a digest of the texts is the key");
}

/// The key of a call over `texts`, a digest of them and of where each ends.
pub fn keyOf(texts: []const []const u8) Key {
    var digest: Digest = .init(.{});
    for (texts) |text| {
        var len: [8]u8 = undefined;
        std.mem.writeInt(u64, &len, text.len, .little);
        digest.update(&len);
        digest.update(text);
    }
    return digest.finalResult();
}

/// The hash of a line's comparison form under `key`: lines of one form have
/// one value, as under `compare.hash`.
pub fn hash(line: []const u8, compare: Compare, key: *const Key) u64 {
    if (compare.exact()) return SipHash.toInt(line, key);
    var form: compare_mod.Form = .init(line, compare);
    var h: SipHash = .init(key);
    var buf: [256]u8 = undefined;
    while (true) {
        const chunk = form.fill(&buf);
        if (chunk.len == 0) return h.finalInt();
        h.update(chunk);
    }
}

/// Whether `steps` slots passed over in `lookups` lookups is more than
/// spread hashes give a table at most three quarters full, with room to
/// spare.
pub fn crowded(steps: u64, lookups: u64) bool {
    return steps > 16 * lookups + 1024;
}

test "a keyed hash is one value per form, and another under another key" {
    const key = keyOf(&.{ "a\n", "b\n" });
    const other = keyOf(&.{ "a\nb", "\n" });
    try std.testing.expect(!std.mem.eql(u8, &key, &other));
    const change: Compare = .{ .ignore_case = true, .whitespace = .{ .change = true } };
    try expect.equal(hash("one  Two\n", change, &key), hash("ONE two", change, &key));
    try std.testing.expect(hash("one two\n", .{}, &key) != hash("one two", .{}, &key));
    try std.testing.expect(hash("one two\n", .{}, &key) != hash("one two\n", .{}, &other));
}
