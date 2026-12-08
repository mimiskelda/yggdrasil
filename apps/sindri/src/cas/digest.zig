const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const DigestError = error{
    InvalidHexDigest,
};

pub const Digest = struct {
    hash: [32]u8,
    size_bytes: u64,

    pub const hex_len = 64;

    pub const empty: Digest = .{
        .hash = parseHexHash("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855") catch unreachable,
        .size_bytes = 0,
    };

    pub fn fromBytes(bytes: []const u8) Digest {
        var hasher = Sha256.init(.{});
        hasher.update(bytes);
        var hash: [32]u8 = undefined;
        hasher.final(&hash);
        return .{
            .hash = hash,
            .size_bytes = bytes.len,
        };
    }

    pub fn toHex(self: Digest) [hex_len]u8 {
        return hashToHex(self.hash);
    }

    pub fn hashToHex(hash: [32]u8) [hex_len]u8 {
        return std.fmt.bytesToHex(hash, .lower);
    }

    pub fn parseHexHash(hex: []const u8) DigestError![32]u8 {
        if (hex.len != hex_len) return error.InvalidHexDigest;
        var out: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&out, hex) catch return error.InvalidHexDigest;
        return out;
    }

    pub fn eql(self: Digest, other: Digest) bool {
        return self.size_bytes == other.size_bytes and
            std.mem.eql(u8, &self.hash, &other.hash);
    }

    pub fn hashEql(a: [32]u8, b: [32]u8) bool {
        return std.mem.eql(u8, &a, &b);
    }
};

test "Digest.empty is the digest of no bytes" {
    try std.testing.expect(Digest.empty.eql(Digest.fromBytes("")));
}

test "Digest computes known SHA-256 vectors and round-trips hex" {
    const empty = Digest.fromBytes("");
    try std.testing.expectEqual(@as(u64, 0), empty.size_bytes);
    try std.testing.expectEqualStrings(
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        &empty.toHex(),
    );

    const hello = Digest.fromBytes("hello");
    try std.testing.expectEqual(@as(u64, 5), hello.size_bytes);
    try std.testing.expectEqualStrings(
        "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
        &hello.toHex(),
    );

    const parsed = try Digest.parseHexHash("2CF24DBA5FB0A30E26E83B2AC5B9E29E1B161E5C1FA7425E73043362938B9824");
    try std.testing.expect(Digest.hashEql(hello.hash, parsed));

    try std.testing.expectError(error.InvalidHexDigest, Digest.parseHexHash("abcd"));
    try std.testing.expectError(
        error.InvalidHexDigest,
        Digest.parseHexHash("zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"),
    );
}
