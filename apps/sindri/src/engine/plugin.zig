const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const diagnostic = @import("../diagnostic/diagnostic.zig");
const wasm_host = @import("../rule_host/wasm_host.zig");
const rule_cache = @import("../rule_host/rule_cache.zig");
const LocalCas = @import("../cas/local_cas.zig").LocalCas;
const Digest = @import("../cas/digest.zig").Digest;
const fetch_mod = @import("../cas/fetch.zig");
const workspace_mod = @import("../loader/workspace.zig");
const plugin_store_protocol = @import("plugin_store_protocol.zig");
const ir = @import("../ir/ir.zig");

pub const Diagnostic = diagnostic.Diagnostic;

pub const protocol_version = 1;
pub const entry = "sindri_plugin";
pub const max_capability_version = 0xFFFF;
pub const sync_protocol_version = 3;
pub const store_protocol_version = plugin_store_protocol.protocol_version;
pub const affected_protocol_version = 3;

pub const Capability = enum {
    sync,
    store,
    affected,

    pub fn entryPoint(self: Capability) []const u8 {
        return switch (self) {
            .sync => "sindri_resolve",
            .store => "sindri_store",
            .affected => "sindri_affected",
        };
    }
};

pub const Capabilities = struct {
    sync: ?u32 = null,
    store: ?u32 = null,
    affected: ?u32 = null,

    pub fn get(self: Capabilities, cap: Capability) ?u32 {
        return switch (cap) {
            .sync => self.sync,
            .store => self.store,
            .affected => self.affected,
        };
    }
};

pub const ModuleBuilder = struct {
    ctx: *anyopaque,
    buildFn: *const fn (ctx: *anyopaque, a: Allocator, labels: []const []const u8, diag: ?*Diagnostic) anyerror![]const []const u8,
};

pub const StoreAnalyzer = struct {
    ctx: *anyopaque,
    analyzeFn: *const fn (ctx: *anyopaque, a: Allocator, labels: []const []const u8, diag: ?*Diagnostic) anyerror![]const ?ir.StoreDef,
};

pub const PluginError = error{ PluginProtocol, PluginCapabilityMissing, PluginFailed };

pub const ModuleError = error{ PluginModuleMissing, PluginModuleChanged, PluginModuleCorrupt };

pub const Who = struct {
    plugin: []const u8,
    store: ?[]const u8 = null,

    pub fn report(w: Who, diag: ?*Diagnostic, comptime fmt: []const u8, args: anytype) void {
        const d = diag orelse return;
        const msg = std.fmt.allocPrint(d.allocator, fmt, args) catch return;
        defer d.allocator.free(msg);
        if (w.store) |store|
            d.set("store \"{s}\" (plugin \"{s}\"): {s}", .{ store, w.plugin, msg })
        else
            d.set("plugin \"{s}\": {s}", .{ w.plugin, msg });
    }
};

pub const ModuleSource = union(enum) {
    path: WorkspaceFile,
    http: workspace_mod.RulesArchive,

    pub const WorkspaceFile = struct {
        path: []const u8,
        sha256: ?[32]u8 = null,
    };
};

pub fn loadModule(
    io: Io,
    a: Allocator,
    ws_dir: Io.Dir,
    cas: *LocalCas,
    engine: *rule_cache.RuleEngine,
    who: Who,
    source: ModuleSource,
    diag: ?*Diagnostic,
) !*wasm_host.Module {
    const digest = switch (source) {
        .path => |file| try putWorkspaceFile(io, a, ws_dir, cas, who, file, diag),
        .http => |pin| try fetchPinned(io, a, cas, who, pin, diag),
    };
    return engine.loadModule(digest, diag) catch |err| {
        if (diag) |d| who.report(d, "{s}", .{d.get() orelse @errorName(err)});
        return err;
    };
}

fn putWorkspaceFile(io: Io, a: Allocator, ws_dir: Io.Dir, cas: *LocalCas, who: Who, file: ModuleSource.WorkspaceFile, diag: ?*Diagnostic) !Digest {
    const bytes = ws_dir.readFileAlloc(io, file.path, a, .unlimited) catch |err| {
        who.report(diag, "cannot read {s} ({s})", .{ file.path, @errorName(err) });
        return error.PluginModuleMissing;
    };
    defer a.free(bytes);
    if (file.sha256) |want| {
        var got: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &got, .{});
        if (!std.mem.eql(u8, &got, &want)) {
            who.report(diag, "the plugin module {s} changed during the build; run it again", .{file.path});
            return error.PluginModuleChanged;
        }
    }
    return cas.putBytes(io, bytes);
}

fn fetchPinned(io: Io, a: Allocator, cas: *LocalCas, who: Who, pin: workspace_mod.RulesArchive, diag: ?*Diagnostic) !Digest {
    var fetcher = fetch_mod.Fetcher.init(io, a, cas);
    const fetched = fetcher.fetchHttpArchive(.{ .name = who.plugin, .url = pin.url, .sha256 = pin.sha256 }) catch |err| {
        if (err == error.HashMismatch) if (fetcher.mismatch_actual) |actual| {
            who.report(diag, "{s} does not match its pinned sha256 (expected {s}, got {s}); the module was not used or cached", .{ pin.url, pin.sha256, &std.fmt.bytesToHex(actual, .lower) });
            return err;
        };
        who.report(diag, "failed to fetch {s}: {s}{f}", .{ pin.url, @errorName(err), fetcher.last_failure });
        return err;
    };
    const cached = cas.getBytesByHash(io, a, fetched.digest.hash) catch |err| {
        if (err != error.CorruptBlob) {
            who.report(diag, "cannot read the cached module of {s}: {s}", .{ pin.url, @errorName(err) });
            return err;
        }
        cas.blobs_dir.deleteFile(io, &fetched.digest.toHex()) catch {};
        who.report(diag, "the cached module of {s} does not match its pinned sha256; removed it from the CAS, rerun to download it again", .{pin.url});
        return error.PluginModuleCorrupt;
    };
    a.free(cached);
    return fetched.digest;
}

pub fn requestJson(a: Allocator) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{{\"protocol\":{d},\"request\":\"plugin\"}}", .{protocol_version});
}

pub fn query(a: Allocator, host: *wasm_host.WasmHost, module: *wasm_host.Module, name: []const u8, diag: ?*Diagnostic) !Capabilities {
    var local = Diagnostic.init(a);
    defer local.deinit();
    const out = host.callEntry(a, module, entry, try requestJson(a), &local) catch |err| {
        if (err == error.WasmMissingEntry) {
            diagnostic.report(diag, "plugin \"{s}\" does not export `{s}`, so it is not a Sindri plugin", .{ name, entry });
            return error.PluginCapabilityMissing;
        }
        diagnostic.report(diag, "plugin \"{s}\": {s} failed: {s}", .{ name, entry, local.get() orelse @errorName(err) });
        return err;
    };
    return parseResponse(a, name, out, diag);
}

pub fn parseResponse(a: Allocator, name: []const u8, json: []const u8, diag: ?*Diagnostic) PluginError!Capabilities {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) catch
        return invalid(diag, name, "reply is not JSON", .{});
    if (parsed != .object) return invalid(diag, name, "reply is not a JSON object", .{});
    const version = parsed.object.get("protocol") orelse return invalid(diag, name, "reply has no \"protocol\"", .{});
    if (version != .integer or version.integer != protocol_version)
        return invalid(diag, name, "reply protocol is not {d}", .{protocol_version});
    if (parsed.object.get("error")) |msg| {
        if (msg != .string) return invalid(diag, name, "\"error\" is not a string", .{});
        diagnostic.report(diag, "plugin \"{s}\": {s} failed: {s}", .{ name, entry, msg.string });
        return error.PluginFailed;
    }
    const caps_val = parsed.object.get("capabilities") orelse return invalid(diag, name, "reply has no \"capabilities\"", .{});
    if (caps_val != .object) return invalid(diag, name, "\"capabilities\" is not an object", .{});
    var caps: Capabilities = .{};
    var it = caps_val.object.iterator();
    while (it.next()) |kv| {
        const v = kv.value_ptr.*;
        if (v != .integer or v.integer < 1 or v.integer > max_capability_version)
            return invalid(diag, name, "capability \"{s}\" has no positive protocol number", .{kv.key_ptr.*});
        const n: u32 = @intCast(v.integer);
        inline for (comptime std.enums.values(Capability)) |cap| {
            if (std.mem.eql(u8, kv.key_ptr.*, @tagName(cap))) @field(caps, @tagName(cap)) = n;
        }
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
    const caps = try parseResponse(a, "p", "{\"protocol\":1,\"capabilities\":{\"sync\":1,\"store\":2,\"affected\":1,\"later\":7}}", null);
    try std.testing.expectEqual(@as(?u32, 1), caps.sync);
    try std.testing.expectEqual(@as(?u32, 2), caps.store);
    try std.testing.expectEqual(@as(?u32, 1), caps.affected);
    const store_only = try parseResponse(a, "p", "{\"protocol\":1,\"capabilities\":{\"store\":1}}", null);
    try std.testing.expectEqual(@as(?u32, null), store_only.sync);

    var diag = Diagnostic.init(std.testing.allocator);
    defer diag.deinit();
    for ([_][]const u8{ "[]", "{\"capabilities\":{}}", "{\"protocol\":2,\"capabilities\":{}}", "{\"protocol\":1}", "{\"protocol\":1,\"capabilities\":{\"sync\":0}}", "{\"protocol\":1,\"capabilities\":{\"sync\":\"1\"}}" }) |json| {
        try std.testing.expectError(error.PluginProtocol, parseResponse(a, "p", json, &diag));
    }
    try std.testing.expectEqualStrings("plugin \"p\" broke the sindri_plugin protocol 1: capability \"sync\" has no positive protocol number", diag.get().?);
}

test "parseResponse reports a plugin's error reply instead of a missing \"capabilities\"" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag = Diagnostic.init(std.testing.allocator);
    defer diag.deinit();
    try std.testing.expectError(error.PluginFailed, parseResponse(a, "ts", "{\"protocol\":1,\"error\":\"unsupported protocol\"}", &diag));
    try std.testing.expectEqualStrings("plugin \"ts\": sindri_plugin failed: unsupported protocol", diag.get().?);
    try std.testing.expectError(error.PluginProtocol, parseResponse(a, "ts", "{\"protocol\":1,\"error\":7}", &diag));
    try std.testing.expectEqualStrings("plugin \"ts\" broke the sindri_plugin protocol 1: \"error\" is not a string", diag.get().?);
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

test "query refuses a module without sindri_plugin, and one missing its memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host = try wasm_host.WasmHost.init(std.testing.allocator);
    defer host.deinit();
    var diag = Diagnostic.init(std.testing.allocator);
    defer diag.deinit();
    const resolver = try wasm_host.wat2wasm(a,
        \\(module (memory (export "memory") 1)
        \\  (func (export "sindri_alloc") (param i32) (result i32) (i32.const 1024))
        \\  (func (export "sindri_resolve") (param i32 i32) (result i64) (i64.const 0)))
    );
    try std.testing.expectError(error.PluginCapabilityMissing, query(a, &host, try host.moduleFor(resolver, null), "resolver", &diag));
    try std.testing.expectEqualStrings("plugin \"resolver\" does not export `sindri_plugin`, so it is not a Sindri plugin", diag.get().?);

    const bare = try wasm_host.wat2wasm(a, "(module (func (export \"sindri_plugin\") (param i32 i32) (result i64) (i64.const 0)))");
    try std.testing.expectError(error.WasmMissingExport, query(a, &host, try host.moduleFor(bare, null), "bare", &diag));
    try std.testing.expectEqualStrings("plugin \"bare\": sindri_plugin failed: Wasm module does not export `memory`", diag.get().?);
}

test "loadModule names an unreadable workspace file and removes a corrupt cached module with a rerun hint" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var host = try wasm_host.WasmHost.init(gpa);
    defer host.deinit();
    var engine = try rule_cache.RuleEngine.init(io, gpa, &cas, &host);
    defer engine.deinit();
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();

    try std.testing.expectError(error.PluginModuleMissing, loadModule(io, gpa, tmp.dir, &cas, &engine, .{ .plugin = "ts" }, .{ .path = .{ .path = "missing.wasm" } }, &diag));
    try std.testing.expectEqualStrings("plugin \"ts\": cannot read missing.wasm (FileNotFound)", diag.get().?);

    const digest = Digest.fromBytes("module");
    const hex = digest.toHex();
    try cas.blobs_dir.writeFile(io, .{ .sub_path = &hex, .data = "tampered" });
    const url = "http://127.0.0.1:1/plugin.wasm";
    const who: Who = .{ .plugin = "tf", .store = "providers" };
    try std.testing.expectError(error.PluginModuleCorrupt, loadModule(io, gpa, tmp.dir, &cas, &engine, who, .{ .http = .{ .url = url, .sha256 = &hex } }, &diag));
    try std.testing.expectEqualStrings("store \"providers\" (plugin \"tf\"): the cached module of " ++ url ++ " does not match its pinned sha256; removed it from the CAS, rerun to download it again", diag.get().?);
    try std.testing.expect(cas.statHash(io, digest.hash) == null);
}
