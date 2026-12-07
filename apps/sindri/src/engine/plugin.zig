const std = @import("std");
const Allocator = std.mem.Allocator;
const diagnostic = @import("diagnostic.zig");
const wasm_host = @import("../roc_host/wasm_host.zig");

pub const Diagnostic = diagnostic.Diagnostic;

pub const protocol_version = 1;
pub const entry = "sindri_plugin";
pub const max_capability_version = 0xFFFF;
pub const sync_protocol_version = 1;
pub const store_protocol_version = 1;

pub const Capability = enum {
    sync,
    store,

    pub fn entryPoint(self: Capability) []const u8 {
        return switch (self) {
            .sync => "sindri_resolve",
            .store => "sindri_store",
        };
    }
};

pub const Capabilities = struct {
    sync: ?u32 = null,
    store: ?u32 = null,

    pub const legacy_resolver: Capabilities = .{ .sync = 1 };

    pub fn get(self: Capabilities, cap: Capability) ?u32 {
        return switch (cap) {
            .sync => self.sync,
            .store => self.store,
        };
    }
};

pub const PluginError = error{ PluginProtocol, PluginCapabilityMissing };

pub fn requestJson(a: Allocator) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{{\"protocol\":{d},\"request\":\"plugin\"}}", .{protocol_version});
}

pub fn query(a: Allocator, host: *wasm_host.WasmHost, module: *wasm_host.Module, name: []const u8, diag: ?*Diagnostic) !Capabilities {
    var local = Diagnostic.init(a);
    defer local.deinit();
    const out = host.callEntry(a, module, entry, try requestJson(a), &local) catch |err| {
        if (err == error.WasmMissingExport and missesEntry(local.get())) {
            if (host.exportsFunc(module, Capability.sync.entryPoint())) return Capabilities.legacy_resolver;
            diagnostic.report(diag, "plugin \"{s}\" exports neither `{s}` nor `{s}`", .{ name, entry, Capability.sync.entryPoint() });
            return error.PluginCapabilityMissing;
        }
        diagnostic.report(diag, "plugin \"{s}\": {s} failed: {s}", .{ name, entry, local.get() orelse @errorName(err) });
        return err;
    };
    return parseResponse(a, name, out, diag);
}

fn missesEntry(message: ?[]const u8) bool {
    const m = message orelse return false;
    return std.mem.endsWith(u8, m, "`" ++ entry ++ "`");
}

pub fn parseResponse(a: Allocator, name: []const u8, json: []const u8, diag: ?*Diagnostic) PluginError!Capabilities {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) catch
        return invalid(diag, name, "reply is not JSON", .{});
    if (parsed != .object) return invalid(diag, name, "reply is not a JSON object", .{});
    const version = parsed.object.get("protocol") orelse return invalid(diag, name, "reply has no \"protocol\"", .{});
    if (version != .integer or version.integer != protocol_version)
        return invalid(diag, name, "reply protocol is not {d}", .{protocol_version});
    const caps_val = parsed.object.get("capabilities") orelse return invalid(diag, name, "reply has no \"capabilities\"", .{});
    if (caps_val != .object) return invalid(diag, name, "\"capabilities\" is not an object", .{});
    var caps: Capabilities = .{};
    var it = caps_val.object.iterator();
    while (it.next()) |kv| {
        const v = kv.value_ptr.*;
        if (v != .integer or v.integer < 1 or v.integer > max_capability_version)
            return invalid(diag, name, "capability \"{s}\" has no positive protocol number", .{kv.key_ptr.*});
        const n: u32 = @intCast(v.integer);
        if (std.mem.eql(u8, kv.key_ptr.*, "sync")) caps.sync = n else if (std.mem.eql(u8, kv.key_ptr.*, "store")) caps.store = n;
    }
    return caps;
}

pub fn require(caps: Capabilities, name: []const u8, cap: Capability, speaks: u32, diag: ?*Diagnostic) PluginError!void {
    const has = caps.get(cap) orelse {
        diagnostic.report(diag, "plugin \"{s}\" has no `{s}` capability, which this Sindri needs at protocol {d}", .{ name, @tagName(cap), speaks });
        return error.PluginCapabilityMissing;
    };
    if (has != speaks) {
        diagnostic.report(diag, "plugin \"{s}\" offers `{s}` protocol {d}, but this Sindri speaks {s} protocol {d}; update {s}", .{ name, @tagName(cap), has, @tagName(cap), speaks, if (has > speaks) "Sindri" else "the plugin" });
        return error.PluginCapabilityMissing;
    }
}

fn invalid(diag: ?*Diagnostic, name: []const u8, comptime fmt: []const u8, args: anytype) PluginError {
    if (diag) |d| {
        var buf: [512]u8 = undefined;
        const detail = std.fmt.bufPrint(&buf, fmt, args) catch fmt;
        d.set("plugin \"{s}\" broke the {s} protocol {d}: {s}", .{ name, entry, protocol_version, detail });
    }
    return error.PluginProtocol;
}

test "parseResponse reads each capability's protocol and ignores capabilities this Sindri does not know" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const caps = try parseResponse(a, "p", "{\"protocol\":1,\"capabilities\":{\"sync\":1,\"store\":2,\"later\":7}}", null);
    try std.testing.expectEqual(@as(?u32, 1), caps.sync);
    try std.testing.expectEqual(@as(?u32, 2), caps.store);
    const store_only = try parseResponse(a, "p", "{\"protocol\":1,\"capabilities\":{\"store\":1}}", null);
    try std.testing.expectEqual(@as(?u32, null), store_only.sync);

    var diag = Diagnostic.init(std.testing.allocator);
    defer diag.deinit();
    for ([_][]const u8{ "[]", "{\"capabilities\":{}}", "{\"protocol\":2,\"capabilities\":{}}", "{\"protocol\":1}", "{\"protocol\":1,\"capabilities\":{\"sync\":0}}", "{\"protocol\":1,\"capabilities\":{\"sync\":\"1\"}}" }) |json| {
        try std.testing.expectError(error.PluginProtocol, parseResponse(a, "p", json, &diag));
    }
    try std.testing.expectEqualStrings("plugin \"p\" broke the sindri_plugin protocol 1: capability \"sync\" has no positive protocol number", diag.get().?);
}

test "require names the plugin, the capability and both protocol numbers" {
    var diag = Diagnostic.init(std.testing.allocator);
    defer diag.deinit();
    try require(.{ .sync = 1 }, "ts", .sync, 1, &diag);
    try std.testing.expectError(error.PluginCapabilityMissing, require(.{ .sync = 1 }, "ts", .store, 1, &diag));
    try std.testing.expectEqualStrings("plugin \"ts\" has no `store` capability, which this Sindri needs at protocol 1", diag.get().?);
    try std.testing.expectError(error.PluginCapabilityMissing, require(.{ .store = 2 }, "tf", .store, 1, &diag));
    try std.testing.expectEqualStrings("plugin \"tf\" offers `store` protocol 2, but this Sindri speaks store protocol 1; update Sindri", diag.get().?);
}

test "query reads a module without sindri_plugin as a sync resolver, but not one missing its memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host = try wasm_host.WasmHost.init(std.testing.allocator);
    defer host.deinit();
    const resolver = try wasm_host.wat2wasm(a,
        \\(module (memory (export "memory") 1)
        \\  (func (export "sindri_alloc") (param i32) (result i32) (i32.const 1024))
        \\  (func (export "sindri_resolve") (param i32 i32) (result i64) (i64.const 0)))
    );
    const caps = try query(a, &host, try host.moduleFor(resolver, null), "legacy", null);
    try std.testing.expectEqual(@as(?u32, 1), caps.sync);
    try std.testing.expectEqual(@as(?u32, null), caps.store);

    const bare = try wasm_host.wat2wasm(a, "(module (func (export \"sindri_resolve\") (param i32 i32) (result i64) (i64.const 0)))");
    var diag = Diagnostic.init(std.testing.allocator);
    defer diag.deinit();
    try std.testing.expectError(error.WasmMissingExport, query(a, &host, try host.moduleFor(bare, null), "bare", &diag));
    try std.testing.expectEqualStrings("plugin \"bare\": sindri_plugin failed: rule Wasm module does not export `memory`", diag.get().?);

    const rule = try wasm_host.wat2wasm(a,
        \\(module (memory (export "memory") 1)
        \\  (func (export "sindri_alloc") (param i32) (result i32) (i32.const 1024))
        \\  (func (export "sindri_eval") (param i32 i32) (result i64) (i64.const 0)))
    );
    try std.testing.expectError(error.PluginCapabilityMissing, query(a, &host, try host.moduleFor(rule, null), "rule", &diag));
    try std.testing.expectEqualStrings("plugin \"rule\" exports neither `sindri_plugin` nor `sindri_resolve`", diag.get().?);
}
