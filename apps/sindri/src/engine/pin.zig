const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const kdl = @import("kdl");
const workspace_mod = @import("../loader/workspace.zig");
const fs_mod = @import("../loader/fs.zig");
const rule_protocol = @import("../loader/rule_protocol.zig");
const rule_file = @import("../loader/rule_file.zig");
const local_cas = @import("../cas/local_cas.zig");
const fetch_mod = @import("../cas/fetch.zig");
const externals = @import("externals.zig");
const rules_source = @import("rules_source.zig");
const diagnostic = @import("diagnostic.zig");
const plugin_mod = @import("plugin.zig");
const wasm_host = @import("../roc_host/wasm_host.zig");
const rule_cache = @import("../roc_host/rule_cache.zig");

const Diagnostic = diagnostic.Diagnostic;

pub const placeholder = "{}";
pub const checksum_suffix = ".sha256";

pub const Target = union(enum) {
    rules,
    plugin: []const u8,

    pub fn format(self: Target, w: *Io.Writer) Io.Writer.Error!void {
        switch (self) {
            .rules => try w.writeAll("rules"),
            .plugin => |name| try w.print("plugin \"{s}\"", .{name}),
        }
    }
};

pub const Error = error{
    InvalidSource,
    InvalidTemplate,
    InvalidChecksumFile,
    ChecksumNamesOtherFile,
    NotPinned,
    InvalidWorkspace,
    NotAWasmModule,
};

pub fn sourceUrl(a: Allocator, source: []const u8, template: ?[]const u8, diag: ?*Diagnostic) (Error || Allocator.Error)![]u8 {
    const t = template orelse {
        if (!isHttpUrl(source)) {
            diagnostic.report(diag, "{s} is not an http(s) URL; pass the URL of the archive or of its checksum file, or a version with --from=<URL template containing {s}>", .{ source, placeholder });
            return error.InvalidSource;
        }
        return a.dupe(u8, source);
    };
    if (std.mem.find(u8, t, placeholder) == null or !isHttpUrl(t)) {
        diagnostic.report(diag, "--from must be an http(s) URL containing {s}, got {s}", .{ placeholder, t });
        return error.InvalidTemplate;
    }
    if (source.len == 0 or std.mem.eql(u8, source, ".") or std.mem.eql(u8, source, "..")) {
        diagnostic.report(diag, "\"{s}\" is not a version or digest", .{source});
        return error.InvalidSource;
    }
    for (source) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_' or c == '+')) {
        diagnostic.report(diag, "\"{s}\" is not a version or digest: use letters, digits and . - _ + only", .{source});
        return error.InvalidSource;
    };
    return std.mem.replaceOwned(u8, a, t, placeholder, source);
}

fn isHttpUrl(s: []const u8) bool {
    return std.mem.startsWith(u8, s, "https://") or std.mem.startsWith(u8, s, "http://");
}

fn pathEnd(url: []const u8) usize {
    return std.mem.findAny(u8, url, "?#") orelse url.len;
}

pub fn fileName(url: []const u8) []const u8 {
    const path = url[0..pathEnd(url)];
    const slash = std.mem.findScalarLast(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

pub fn isChecksumUrl(url: []const u8) bool {
    return std.mem.endsWith(u8, url[0..pathEnd(url)], checksum_suffix);
}

pub fn siblingUrl(a: Allocator, url: []const u8, name: []const u8) Allocator.Error![]u8 {
    const path = url[0..pathEnd(url)];
    const slash = std.mem.findScalarLast(u8, path, '/').?;
    return std.mem.concat(a, u8, &.{ path[0 .. slash + 1], name });
}

pub const Checksum = struct {
    sha256: []const u8,
    name: []const u8,
};

pub fn parseChecksum(bytes: []const u8) Error!Checksum {
    const line = std.mem.trimEnd(u8, bytes, "\r\n");
    if (std.mem.findAny(u8, line, "\r\n") != null) return error.InvalidChecksumFile;
    if (line.len < 64 + 3) return error.InvalidChecksumFile;
    const sha256 = line[0..64];
    if (!isLowerHex(sha256)) return error.InvalidChecksumFile;
    if (line[64] != ' ' or (line[65] != ' ' and line[65] != '*')) return error.InvalidChecksumFile;
    const name = line[66..];
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidChecksumFile;
    for (name) |c| if (c <= ' ' or c == '/' or c == '\\' or c == '?' or c == '#' or c == 127) return error.InvalidChecksumFile;
    return .{ .sha256 = sha256, .name = name };
}

fn isLowerHex(s: []const u8) bool {
    for (s) |c| if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    return true;
}

pub const Plan = struct {
    checksum_url: []const u8,
    archive_url: ?[]const u8,
};

pub fn plan(a: Allocator, url: []const u8) Allocator.Error!Plan {
    if (isChecksumUrl(url)) return .{ .checksum_url = try a.dupe(u8, url), .archive_url = null };
    return .{ .checksum_url = try std.mem.concat(a, u8, &.{ url[0..pathEnd(url)], checksum_suffix }), .archive_url = try a.dupe(u8, url) };
}

pub const Rewrite = struct {
    text: []u8,
    old_url: []const u8,
    old_sha256: []const u8,
};

pub fn rewrite(a: Allocator, src: []const u8, target: Target, url: []const u8, sha256: []const u8, diag: ?*Diagnostic) (Error || Allocator.Error)!Rewrite {
    var doc = kdl.parse(a, src) catch {
        diagnostic.report(diag, "{s} is not valid KDL", .{fs_mod.workspace_filename});
        return error.InvalidWorkspace;
    };
    defer doc.deinit();
    const node = findPinNode(doc.nodes, target) orelse {
        switch (target) {
            .rules => diagnostic.report(diag, "{s} pins no rules archive: add `rules {{ http_archive url=\"...\" sha256=\"...\" }}` in place of rules_dir first", .{fs_mod.workspace_filename}),
            .plugin => |name| diagnostic.report(diag, "{s} pins no plugin \"{s}\" by url= and sha256=: declare it as `plugin \"{s}\" url=\"...\" sha256=\"...\"` first", .{ fs_mod.workspace_filename, name, name }),
        }
        return error.NotPinned;
    };
    const url_prop = lastProperty(node, "url").?;
    const sha_prop = lastProperty(node, "sha256").?;
    const old_url = try a.dupe(u8, url_prop.value.asString().?);
    const old_sha256 = try a.dupe(u8, sha_prop.value.asString().?);
    const url_edit: Edit = .{ .span = url_prop.span, .text = url };
    const sha_edit: Edit = .{ .span = sha_prop.span, .text = sha256 };
    const ordered: [2]Edit = if (url_prop.span.start < sha_prop.span.start) .{ url_edit, sha_edit } else .{ sha_edit, url_edit };
    const olds: [2][]const u8 = if (url_prop.span.start < sha_prop.span.start) .{ old_url, old_sha256 } else .{ old_sha256, old_url };
    var edits_buf: [2]Edit = undefined;
    var n: usize = 0;
    for (ordered, olds) |edit, old| if (!std.mem.eql(u8, edit.text, old)) {
        edits_buf[n] = edit;
        n += 1;
    };
    const edits = edits_buf[0..n];

    var out: Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    var pos: usize = 0;
    for (edits) |edit| {
        w.writeAll(src[pos..valueStart(src, edit.span)]) catch return error.OutOfMemory;
        writeString(w, edit.text) catch return error.OutOfMemory;
        pos = edit.span.end;
    }
    w.writeAll(src[pos..]) catch return error.OutOfMemory;
    return .{ .text = try out.toOwnedSlice(), .old_url = old_url, .old_sha256 = old_sha256 };
}

const Edit = struct { span: kdl.Span, text: []const u8 };

fn findPinNode(nodes: []const kdl.Node, target: Target) ?kdl.Node {
    switch (target) {
        .rules => {
            const rules = lastNode(nodes, "rules") orelse return null;
            const archive = lastNode(rules.children, "http_archive") orelse return null;
            return if (hasPin(archive)) archive else null;
        },
        .plugin => |name| {
            var it = std.mem.reverseIterator(nodes);
            while (it.next()) |node| {
                if (!std.mem.eql(u8, node.name, "plugin") or node.args.len == 0) continue;
                const n = node.args[0].asString() orelse continue;
                if (std.mem.eql(u8, n, name)) return if (hasPin(node)) node else null;
            }
            return null;
        },
    }
}

fn hasPin(node: kdl.Node) bool {
    const u = lastProperty(node, "url") orelse return false;
    const s = lastProperty(node, "sha256") orelse return false;
    return u.value.asString() != null and s.value.asString() != null;
}

fn lastNode(nodes: []const kdl.Node, name: []const u8) ?kdl.Node {
    var it = std.mem.reverseIterator(nodes);
    while (it.next()) |n| if (std.mem.eql(u8, n.name, name)) return n;
    return null;
}

fn lastProperty(node: kdl.Node, key: []const u8) ?kdl.Property {
    var it = std.mem.reverseIterator(node.properties);
    while (it.next()) |p| if (std.mem.eql(u8, p.key, key)) return p;
    return null;
}

fn valueStart(src: []const u8, span: kdl.Span) usize {
    const eq = span.start + std.mem.findScalar(u8, src[span.start..span.end], '=').?;
    var i = eq + 1;
    i = skipBlanks(src, i, span.end);
    if (i < span.end and src[i] == '(') {
        if (std.mem.findScalarPos(u8, src[0..span.end], i, ')')) |close| i = skipBlanks(src, close + 1, span.end);
    }
    return i;
}

fn skipBlanks(src: []const u8, start: usize, end: usize) usize {
    var i = start;
    while (i < end and (src[i] == ' ' or src[i] == '\t')) i += 1;
    return i;
}

fn writeString(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    try w.writeByte('"');
    for (s) |ch| switch (ch) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0...8, 11...12, 14...31, 127 => try w.print("\\u{{{x}}}", .{ch}),
        else => try w.writeByte(ch),
    };
    try w.writeByte('"');
}

pub const Protocol = union(enum) {
    speaks: u32,
    missing,
    invalid,
};

pub fn protocolOf(source: ?[]const u8) Protocol {
    return protocolOfLang(.roc, source);
}

pub fn protocolOfLang(lang: rule_file.Lang, source: ?[]const u8) Protocol {
    const s = source orelse return .missing;
    const v = rule_protocol.sourceOf(lang).parse(s) catch |err| return switch (err) {
        error.MissingDeclaration => .missing,
        error.InvalidDeclaration => .invalid,
    };
    return .{ .speaks = v };
}

const max_checksum_bytes = 4096;

fn replaceWorkspace(io: Io, a: Allocator, root: Io.Dir, expected: []const u8, text: []const u8, diag: ?*Diagnostic) !void {
    const current = try root.readFileAlloc(io, fs_mod.workspace_filename, a, .limited(fs_mod.max_kdl_bytes));
    if (!std.mem.eql(u8, current, expected)) {
        diagnostic.report(diag, "{s} changed while the pin was downloading; it is unchanged, run the command again", .{fs_mod.workspace_filename});
        return error.WorkspaceChanged;
    }
    try local_cas.LocalCas.writeFileAtomic(io, root, fs_mod.workspace_filename ++ ".pin", root, fs_mod.workspace_filename, text, .{ .exclusive = true });
}

pub const Options = struct {
    ws_root: []const u8,
    store_root: []const u8,
    target: Target,
    source: []const u8,
    template: ?[]const u8 = null,
    speaks: rule_protocol.Range = rule_protocol.supported,
    retry_delay: ?Io.Duration = null,
};

pub const Outcome = struct {
    url: []const u8,
    sha256: []const u8,
    changed: bool,
    protocol: ?Protocol,
    zig_protocol: ?Protocol = null,
    capabilities: ?plugin_mod.Capabilities = null,
};

pub fn run(io: Io, a: Allocator, opts: Options, out: *Io.Writer, warn: *Io.Writer, diag: ?*Diagnostic) !Outcome {
    var root = try Io.Dir.openDirAbsolute(io, opts.ws_root, .{});
    defer root.close(io);
    const src = try root.readFileAlloc(io, fs_mod.workspace_filename, a, .limited(fs_mod.max_kdl_bytes));
    var config = workspace_mod.parseReporting(a, src, diag) catch |err| {
        if (diag) |d| if (d.get() == null) d.set("{s}: {s}", .{ fs_mod.workspace_filename, @errorName(err) });
        return error.InvalidWorkspace;
    };
    var overrides: []const []const u8 = &.{};
    if (config.rules_overlay) |o| {
        const copy = try a.alloc([]const u8, o.overrides.len);
        for (copy, o.overrides) |*c, name| c.* = try a.dupe(u8, name);
        overrides = copy;
    }
    config.deinit();
    _ = try rewrite(a, src, opts.target, "", "", diag);

    const url = try sourceUrl(a, opts.source, opts.template, diag);
    const p = try plan(a, url);

    try Io.Dir.cwd().createDirPath(io, opts.store_root);
    var cas = try local_cas.LocalCas.open(io, a, opts.store_root);
    defer cas.deinit(io);
    var fetcher = fetch_mod.Fetcher.init(io, a, &cas);
    var fetch_log: Io.Writer.Allocating = .init(a);
    fetcher.diag_writer = &fetch_log.writer;
    if (opts.retry_delay) |d| fetcher.retry_delay = d;

    const checksum_digest = fetcher.fetchUnpinned(p.checksum_url) catch |err| {
        diagnostic.report(diag, "{f}: no checksum file at {s} ({s}{f}); check the version or digest, or pass the archive's URL", .{ opts.target, p.checksum_url, @errorName(err), fetcher.last_failure });
        return err;
    };
    if (checksum_digest.size_bytes > max_checksum_bytes) {
        diagnostic.report(diag, "{f}: {s} is {d} bytes, too large for a checksum file", .{ opts.target, p.checksum_url, checksum_digest.size_bytes });
        return error.InvalidChecksumFile;
    }
    const checksum_bytes = try cas.getBytesByHash(io, a, checksum_digest.hash);
    const checksum = parseChecksum(checksum_bytes) catch |err| {
        diagnostic.report(diag, "{f}: {s} is not a checksum file (one line: `<sha256>  <file name>`)", .{ opts.target, p.checksum_url });
        return err;
    };
    const archive_url = if (p.archive_url) |u| blk: {
        if (!std.mem.eql(u8, checksum.name, fileName(u))) {
            diagnostic.report(diag, "{f}: {s} names {s}, not {s}", .{ opts.target, p.checksum_url, checksum.name, fileName(u) });
            return error.ChecksumNamesOtherFile;
        }
        break :blk u;
    } else try siblingUrl(a, p.checksum_url, checksum.name);

    const fetched = fetcher.fetchUnpinned(archive_url) catch |err| {
        diagnostic.report(diag, "{f}: failed to fetch {s}: {s}{f}", .{ opts.target, archive_url, @errorName(err), fetcher.last_failure });
        return err;
    };
    const actual = std.fmt.bytesToHex(fetched.hash, .lower);
    if (!std.mem.eql(u8, &actual, checksum.sha256)) {
        diagnostic.report(diag, "{f}: {s} does not match its published checksum (expected {s}, got {s}); {s} is unchanged", .{ opts.target, archive_url, checksum.sha256, &actual, fs_mod.workspace_filename });
        return error.HashMismatch;
    }

    var protocol: ?Protocol = null;
    var zig_protocol: ?Protocol = null;
    var capabilities: ?plugin_mod.Capabilities = null;
    var lost_overrides: []const []const u8 = &.{};
    switch (opts.target) {
        .rules => {
            const rel = try rules_source.archiveDirRel(a, checksum.sha256);
            externals.installArchive(io, a, opts.store_root, &cas, .{
                .what = "rules archive",
                .name = checksum.sha256[0..externals.sha_prefix_len],
                .url = archive_url,
                .sha256 = checksum.sha256,
                .dest_rel = rel,
                .read_only = true,
            }, diag) catch |err| {
                if (diag) |d| if (d.get() == null) d.set("{f}: cannot extract {s}: {s}", .{ opts.target, archive_url, @errorName(err) });
                return err;
            };
            const tree = try Io.Dir.path.join(a, &.{ opts.store_root, rel });
            const entries = try rule_file.listAbs(io, a, tree);
            const roc_src = try readProtocolSource(io, a, tree, .roc);
            const zig_src = try readProtocolSource(io, a, tree, .zig);
            const zig_rules = rule_file.uses(entries, .zig);
            if (rule_file.uses(entries, .roc) or !zig_rules) protocol = protocolOfLang(.roc, roc_src);
            if (zig_rules or zig_src != null) zig_protocol = protocolOfLang(.zig, zig_src);
            if (overrides.len > 0) {
                lost_overrides = try rules_source.missingOverrides(io, a, tree, overrides);
            }
        },
        .plugin => |name| {
            const bytes = try cas.getBytesByHash(io, a, fetched.hash);
            if (!std.mem.startsWith(u8, bytes, "\x00asm")) {
                diagnostic.report(diag, "{f}: {s} is not a Wasm module; {s} is unchanged", .{ opts.target, archive_url, fs_mod.workspace_filename });
                return error.NotAWasmModule;
            }
            capabilities = try pluginCapabilities(io, a, &cas, fetched, name, diag);
        },
    }

    const edited = try rewrite(a, src, opts.target, archive_url, checksum.sha256, diag);
    const changed = !std.mem.eql(u8, edited.text, src);
    if (changed) try replaceWorkspace(io, a, root, src, edited.text, diag);

    try out.print("{f}: {s}\n  sha256 {s}\n", .{ opts.target, archive_url, checksum.sha256 });
    if (capabilities) |caps| try printCapabilities(out, caps);
    if (protocol) |pr| try printProtocol(out, pr, .roc, opts.speaks);
    if (zig_protocol) |pr| try printProtocol(out, pr, .zig, opts.speaks);
    if (changed) {
        try out.print("{s}: was {s}\n", .{ fs_mod.workspace_filename, edited.old_url });
    } else {
        try out.print("{s}: already pinned, unchanged\n", .{fs_mod.workspace_filename});
    }
    if (protocol) |pr| try warnProtocol(warn, pr, .roc, opts.speaks);
    if (zig_protocol) |pr| try warnProtocol(warn, pr, .zig, opts.speaks);
    if (capabilities) |caps| try warnCapabilities(warn, opts.target, caps);
    for (lost_overrides) |name| try warn.print("warning: rules_overlay overrides '{s}', but the new rules have no rule '{s}'; loading fails until the override line is removed from {s}\n", .{ name, name, fs_mod.workspace_filename });
    return .{ .url = archive_url, .sha256 = checksum.sha256, .changed = changed, .protocol = protocol, .zig_protocol = zig_protocol, .capabilities = capabilities };
}

fn readProtocolSource(io: Io, a: Allocator, tree: []const u8, lang: rule_file.Lang) !?[]const u8 {
    const path = try Io.Dir.path.join(a, &.{ tree, rule_protocol.sourceOf(lang).path });
    return Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => null,
        else => return err,
    };
}

fn protocolSuffix(lang: rule_file.Lang) []const u8 {
    return switch (lang) {
        .roc => "",
        .zig => " (Zig rules, " ++ rule_protocol.zig_source_path ++ ")",
    };
}

fn printProtocol(out: *Io.Writer, pr: Protocol, lang: rule_file.Lang, speaks: rule_protocol.Range) !void {
    const file = rule_protocol.sourceOf(lang).path;
    switch (pr) {
        .speaks => |v| try out.print("  rule protocol {d}{s}; this Sindri speaks {f}\n", .{ v, protocolSuffix(lang), speaks }),
        .missing => try out.print("  rule protocol: none declared in {s}\n", .{file}),
        .invalid => try out.print("  rule protocol: {s} declares it more than once or not as an integer\n", .{file}),
    }
}

fn warnProtocol(warn: *Io.Writer, pr: Protocol, lang: rule_file.Lang, speaks: rule_protocol.Range) !void {
    switch (pr) {
        .speaks => |v| if (!speaks.contains(v)) {
            const side = if (v > speaks.max) "update Sindri before building with these rules" else "these rules are older than this Sindri supports; pin newer rules";
            try warn.print("warning: the new rules speak rule protocol {d}{s}; this Sindri speaks {f}: {s}\n", .{ v, protocolSuffix(lang), speaks, side });
        },
        .missing, .invalid => try warn.print("warning: the new rules declare no valid rule protocol in {s}; this Sindri will refuse to load them\n", .{rule_protocol.sourceOf(lang).path}),
    }
}

fn pluginCapabilities(io: Io, a: Allocator, cas: *local_cas.LocalCas, digest: fetch_mod.Digest, name: []const u8, diag: ?*Diagnostic) !plugin_mod.Capabilities {
    var host = try wasm_host.WasmHost.init(a);
    defer host.deinit();
    var engine = try rule_cache.RuleEngine.init(io, a, cas, &host);
    defer engine.deinit();
    const module = engine.loadModule(digest, diag) catch |err| {
        if (diag) |d| d.set("plugin \"{s}\": {s}; {s} is unchanged", .{ name, d.get() orelse @errorName(err), fs_mod.workspace_filename });
        return err;
    };
    return plugin_mod.query(a, &host, module, name, diag);
}

fn printCapabilities(out: *Io.Writer, caps: plugin_mod.Capabilities) !void {
    try out.writeAll("  capabilities:");
    var first = true;
    for (std.enums.values(plugin_mod.Capability)) |cap| {
        if (caps.get(cap)) |v| {
            try out.print("{s} {s} protocol {d}", .{ if (first) "" else ",", @tagName(cap), v });
            first = false;
        }
    }
    if (first) try out.writeAll(" none");
    try out.writeByte('\n');
}

fn sindriSpeaks(cap: plugin_mod.Capability) u32 {
    return switch (cap) {
        .sync => plugin_mod.sync_protocol_version,
        .store => plugin_mod.store_protocol_version,
    };
}

fn warnCapabilities(warn: *Io.Writer, target: Target, caps: plugin_mod.Capabilities) !void {
    var any = false;
    for (std.enums.values(plugin_mod.Capability)) |cap| {
        if (caps.get(cap)) |v| {
            any = true;
            const want = sindriSpeaks(cap);
            if (v != want) {
                const side = if (v > want) "update Sindri before using it" else "pin a newer plugin";
                try warn.print("warning: the new {f} offers `{s}` protocol {d}; this Sindri speaks {s} protocol {d}: {s}\n", .{ target, @tagName(cap), v, @tagName(cap), want, side });
            }
        }
    }
    if (!any) try warn.print("warning: the new {f} offers no capability this Sindri knows (sync, store)\n", .{target});
}

test "sourceUrl substitutes a version into every placeholder and rejects what is not a version" {
    const a = std.testing.allocator;
    const url = try sourceUrl(a, "2.10.0", "https://h.example/r-v{}/x-{}.sha256", null);
    defer a.free(url);
    try std.testing.expectEqualStrings("https://h.example/r-v2.10.0/x-2.10.0.sha256", url);
    try std.testing.expectError(error.InvalidSource, sourceUrl(a, "../x", "https://h.example/{}", null));
    try std.testing.expectError(error.InvalidSource, sourceUrl(a, "1.0?x=1", "https://h.example/{}", null));
    try std.testing.expectError(error.InvalidTemplate, sourceUrl(a, "1.0", "https://h.example/fixed", null));
    try std.testing.expectError(error.InvalidSource, sourceUrl(a, "2.10.0", null, null));
}

test "parseChecksum reads one sha256sum line and refuses a path or a second line" {
    const sha = "abababababababababababababababababababababababababababababababab";
    const c = try parseChecksum(sha ++ "  sindri-rules-x.tar.gz\n");
    try std.testing.expectEqualStrings(sha, c.sha256);
    try std.testing.expectEqualStrings("sindri-rules-x.tar.gz", c.name);
    try std.testing.expectEqualStrings("m.wasm", (try parseChecksum(sha ++ " *m.wasm")).name);
    try std.testing.expectError(error.InvalidChecksumFile, parseChecksum(sha ++ "  ../evil.tar.gz\n"));
    try std.testing.expectError(error.InvalidChecksumFile, parseChecksum(sha ++ "  a\n" ++ sha ++ "  b\n"));
    try std.testing.expectError(error.InvalidChecksumFile, parseChecksum("ABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABAB" ++ "  a\n"));
    try std.testing.expectError(error.InvalidChecksumFile, parseChecksum("<html>not found</html>"));
}

test "a checksum URL names its archive beside it; an archive URL takes its .sha256 sidecar" {
    const a = std.testing.allocator;
    const sibling = try siblingUrl(a, "https://h.example/v1/sindri-rules.sha256?x=1", "sindri-rules-h.tar.gz");
    defer a.free(sibling);
    try std.testing.expectEqualStrings("https://h.example/v1/sindri-rules-h.tar.gz", sibling);
    const p = try plan(a, "https://h.example/v1/m.wasm");
    defer a.free(p.checksum_url);
    defer a.free(p.archive_url.?);
    try std.testing.expectEqualStrings("https://h.example/v1/m.wasm.sha256", p.checksum_url);
}

test "rewrite keeps a type annotation and leaves a value that does not change as written" {
    const a = std.testing.allocator;
    const old_sha = "1111111111111111111111111111111111111111111111111111111111111111";
    const new_sha = "2222222222222222222222222222222222222222222222222222222222222222";
    const src = "rules {\n    http_archive url=#\"https://h.example/a\"# sha256=(sha)\"" ++ old_sha ++ "\"\n}\n";
    const r = try rewrite(a, src, .rules, "https://h.example/a", new_sha, null);
    defer a.free(r.text);
    defer a.free(r.old_url);
    defer a.free(r.old_sha256);
    try std.testing.expectEqualStrings("rules {\n    http_archive url=#\"https://h.example/a\"# sha256=(sha)\"" ++ new_sha ++ "\"\n}\n", r.text);
}
