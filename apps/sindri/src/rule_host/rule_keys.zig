const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const digest_mod = @import("../cas/digest.zig");

const Digest = digest_mod.Digest;

pub const remote_rule_output = "rule.wasm";

pub fn remoteRuleKey(compile_key: [32]u8) Digest {
    const hex = std.fmt.bytesToHex(compile_key, .lower);
    return Digest.fromBytes("sindri-rule-wasm\x00v1\x00" ++ hex);
}

pub fn updateLenPrefixed(hasher: *Sha256, bytes: []const u8) void {
    var len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_buf, @intCast(bytes.len), .little);
    hasher.update(&len_buf);
    hasher.update(bytes);
}

pub fn computeCompileCacheKey(rule_source: []const u8, context_digest: [32]u8) [32]u8 {
    var hasher = Sha256.init(.{});
    hasher.update(rule_source);
    hasher.update(&context_digest);
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

pub fn computeEvalCacheKey(rule_wasm_digest: Digest, input_json: []const u8) [32]u8 {
    var hasher = Sha256.init(.{});
    hasher.update("sindri-eval-v3");
    hasher.update(&rule_wasm_digest.hash);
    var size_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &size_buf, rule_wasm_digest.size_bytes, .little);
    hasher.update(&size_buf);
    hasher.update(input_json);
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

pub fn computeModuleCacheKey(wasm_digest: Digest, tag: []const u8) [32]u8 {
    var hasher = Sha256.init(.{});
    hasher.update("sindri-module-v1");
    hasher.update(&wasm_digest.hash);
    var size_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &size_buf, wasm_digest.size_bytes, .little);
    hasher.update(&size_buf);
    updateLenPrefixed(&hasher, tag);
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

test "rule cache keys change with every input they cover and with nothing else" {
    const a = Digest.fromBytes("rule a");
    const b = Digest.fromBytes("rule b");
    const ctx_a: [32]u8 = @splat(1);
    const ctx_b: [32]u8 = @splat(2);
    try std.testing.expectEqual(computeCompileCacheKey("src", ctx_a), computeCompileCacheKey("src", ctx_a));
    try std.testing.expect(!std.mem.eql(u8, &computeCompileCacheKey("src", ctx_a), &computeCompileCacheKey("src2", ctx_a)));
    try std.testing.expect(!std.mem.eql(u8, &computeCompileCacheKey("src", ctx_a), &computeCompileCacheKey("src", ctx_b)));
    try std.testing.expectEqual(computeEvalCacheKey(a, "{}"), computeEvalCacheKey(a, "{}"));
    try std.testing.expect(!std.mem.eql(u8, &computeEvalCacheKey(a, "{}"), &computeEvalCacheKey(b, "{}")));
    try std.testing.expect(!std.mem.eql(u8, &computeEvalCacheKey(a, "{}"), &computeEvalCacheKey(a, "{\"x\":1}")));
    try std.testing.expect(!std.mem.eql(u8, &computeModuleCacheKey(a, "ab"), &computeModuleCacheKey(a, "a")));
    try std.testing.expect(!std.mem.eql(u8, &computeModuleCacheKey(a, "t"), &computeModuleCacheKey(b, "t")));
    try std.testing.expect(!std.mem.eql(u8, &computeModuleCacheKey(a, "t"), &computeEvalCacheKey(a, "t")));
    try std.testing.expect(!std.meta.eql(remoteRuleKey(ctx_a), remoteRuleKey(ctx_b)));
}
