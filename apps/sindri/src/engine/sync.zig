const std = @import("std");
const Allocator = std.mem.Allocator;
const kdl = @import("kdl");
const label_mod = @import("../loader/label.zig");
const glob_match = @import("../loader/glob_match.zig");
const path_mod = @import("../loader/path.zig");
const diagnostic = @import("../diagnostic/diagnostic.zig");

pub const Diagnostic = diagnostic.Diagnostic;
pub const Label = label_mod.Label;

pub const protocol_version = @import("plugin.zig").sync_protocol_version;
pub const keep_annotation = "keep";

pub const SyncError = error{
    ResolverFailed,
    InvalidResolverOutput,
    SyncConflict,
    InvalidBuildFile,
} || Allocator.Error;

pub const InputFile = struct {
    path: []const u8,
    contents: []const u8,
};

pub const Dep = union(enum) {
    import: []const u8,
    target: struct { dir: []const u8, name: []const u8 },
};

pub const Attr = struct {
    key: []const u8,
    value: []const u8,
};

const reserved_attr_keys = [_][]const u8{ "rule", "name", "srcs", "glob", "globs", "files", "provides", "deps" };

pub const Resolved = struct {
    resolver: []const u8,
    dir: []const u8,
    rule: []const u8,
    name: []const u8,
    srcs: []const []const u8 = &.{},
    globs: []const []const u8 = &.{},
    files: ?[]const []const u8 = null,
    provides: []const []const u8 = &.{},
    deps: []const Dep = &.{},
    attrs: []const Attr = &.{},
    existing_only: bool = false,
};

pub const Desired = struct {
    rule: []const u8,
    name: []const u8,
    srcs: []const []const u8 = &.{},
    globs: []const []const u8 = &.{},
    files: ?[]const []const u8 = null,
    attrs: []const Attr = &.{},
    deps: []const []const u8 = &.{},
    existing_only: ?[]const u8 = null,
};

pub const DesiredPackage = struct {
    dir: []const u8,
    targets: []const Desired,
};

pub const Scope = struct {
    include: []const []const u8,
    exclude: []const []const u8 = &.{},

    pub fn covers(self: Scope, path: []const u8) bool {
        for (self.exclude) |p| if (glob_match.match(p, path)) return false;
        for (self.include) |p| if (glob_match.match(p, path)) return true;
        return false;
    }

    pub fn coversPackage(self: Scope, dir: []const u8) bool {
        if (self.covers(dir)) return true;
        for (self.include) |p| {
            const parent = std.fs.path.dirnamePosix(p) orelse "";
            if (!std.mem.eql(u8, parent, dir)) continue;
            if (self.covers(p)) return true;
        }
        return false;
    }
};

pub const StoreInfo = struct {
    name: []const u8,
    lockfile: []const u8,
    lockfiles: []const []const u8,
};

pub const Skip = struct {
    rule: []const u8,
    in: []const []const u8,
};

pub const OptionValue = union(enum) {
    string: []const u8,
    bool: bool,
    strings: []const []const u8,
};

pub const Option = struct {
    name: []const u8,
    value: OptionValue,
};

pub const ResolveInput = struct {
    files: []const InputFile,
    stores: []const StoreInfo = &.{},
    skips: []const Skip = &.{},
    options: []const Option = &.{},
};

pub fn declareRequestJson(a: Allocator, stores: []const StoreInfo) Allocator.Error![]u8 {
    return requestJson(a, "declare", null, stores);
}

pub fn resolveRequestJson(a: Allocator, input: ResolveInput) Allocator.Error![]u8 {
    return requestJson(a, "resolve", input, input.stores);
}

fn requestJson(a: Allocator, request: []const u8, input: ?ResolveInput, stores: []const StoreInfo) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    writeRequest(&jws, request, input, stores) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeRequest(jws: *std.json.Stringify, request: []const u8, input: ?ResolveInput, stores: []const StoreInfo) std.Io.Writer.Error!void {
    try jws.beginObject();
    try jws.objectField("protocol");
    try jws.write(protocol_version);
    try jws.objectField("request");
    try jws.write(request);
    if (input) |in| {
        try jws.objectField("files");
        try jws.beginArray();
        for (in.files) |f| {
            try jws.beginObject();
            try jws.objectField("path");
            try jws.write(f.path);
            try jws.objectField("contents");
            try jws.write(f.contents);
            try jws.endObject();
        }
        try jws.endArray();
    }
    if (stores.len > 0) {
        try jws.objectField("stores");
        try jws.beginArray();
        for (stores) |st| {
            try jws.beginObject();
            try jws.objectField("name");
            try jws.write(st.name);
            try jws.objectField("lockfile");
            try jws.write(st.lockfile);
            try jws.objectField("lockfiles");
            try jws.write(st.lockfiles);
            try jws.endObject();
        }
        try jws.endArray();
    }
    if (input) |in| {
        try jws.objectField("skip");
        try jws.beginArray();
        for (in.skips) |sk| try jws.write(.{ .rule = sk.rule, .in = sk.in });
        try jws.endArray();
        try jws.objectField("options");
        try jws.beginObject();
        for (in.options) |o| {
            try jws.objectField(o.name);
            switch (o.value) {
                inline else => |v| try jws.write(v),
            }
        }
        try jws.endObject();
    }
    try jws.endObject();
}

pub fn parseResolveResponse(
    a: Allocator,
    resolver: []const u8,
    json: []const u8,
    scope: Scope,
    diag: ?*Diagnostic,
) SyncError![]Resolved {
    const root = try parseResponse(a, resolver, json, diag);
    const packages = try array(root.get("packages"), resolver, "packages", diag);
    var out: std.ArrayList(Resolved) = .empty;
    for (packages) |pkg_val| {
        const pkg = try object(pkg_val, resolver, "a package", diag);
        const dir = try string(pkg.get("dir"), resolver, "package \"dir\"", diag);
        if (!path_mod.isNormalizedDir(dir)) return invalid(diag, resolver, "package dir \"{s}\" is not a normalized workspace-relative path", .{dir});
        if (!scope.coversPackage(dir)) return invalid(diag, resolver, "package dir \"{s}\" is outside the resolver's include/exclude", .{dir});
        const targets = try array(pkg.get("targets"), resolver, "targets", diag);
        for (targets) |t_val| {
            const t = try object(t_val, resolver, "a target", diag);
            const rule = try string(t.get("rule"), resolver, "target \"rule\"", diag);
            const name = try string(t.get("name"), resolver, "target \"name\"", diag);
            if (!validRule(rule)) return invalid(diag, resolver, "rule \"{s}\" is not a bare KDL identifier", .{rule});
            _ = labelOf(a, dir, name) catch return invalid(diag, resolver, "target name \"{s}\" is not a valid label name", .{name});
            const deps_vals = try optionalArray(t.get("deps"), resolver, "deps", diag);
            const deps = try a.alloc(Dep, deps_vals.len);
            for (deps_vals, deps) |d_val, *d| d.* = try parseDep(a, resolver, d_val, diag);
            const files: ?[]const []const u8 = if (t.get("files")) |v| try stringArray(a, v, resolver, "files", diag) else null;
            for (files orelse &.{}) |f| {
                if (f.len == 0 or !path_mod.isNormalizedDir(f)) return invalid(diag, resolver, "file \"{s}\" is not a normalized package-relative path", .{f});
            }
            try out.append(a, .{
                .resolver = resolver,
                .dir = dir,
                .rule = rule,
                .name = name,
                .srcs = try stringArray(a, t.get("srcs"), resolver, "srcs", diag),
                .globs = try stringArray(a, t.get("globs"), resolver, "globs", diag),
                .files = files,
                .provides = try stringArray(a, t.get("provides"), resolver, "provides", diag),
                .deps = deps,
                .attrs = try parseAttrs(a, resolver, t.get("attrs"), diag),
            });
        }
    }
    return out.toOwnedSlice(a);
}

fn parseAttrs(a: Allocator, resolver: []const u8, val: ?std.json.Value, diag: ?*Diagnostic) SyncError![]const Attr {
    const obj = try object(val orelse return &.{}, resolver, "\"attrs\"", diag);
    const out = try a.alloc(Attr, obj.count());
    var it = obj.iterator();
    var i: usize = 0;
    while (it.next()) |entry| : (i += 1) {
        const key = entry.key_ptr.*;
        if (!validRule(key)) return invalid(diag, resolver, "attr key \"{s}\" is not a bare KDL identifier", .{key});
        if (path_mod.containsStr(&reserved_attr_keys, key)) return invalid(diag, resolver, "attr key \"{s}\" is reserved", .{key});
        const what = try std.fmt.allocPrint(a, "attr \"{s}\"", .{key});
        out[i] = .{ .key = key, .value = try string(entry.value_ptr.*, resolver, what, diag) };
    }
    return out;
}

fn parseDep(a: Allocator, resolver: []const u8, val: std.json.Value, diag: ?*Diagnostic) SyncError!Dep {
    const obj = try object(val, resolver, "a dep", diag);
    if (obj.get("import")) |key| {
        if (obj.count() != 1) return invalid(diag, resolver, "an import dep has fields besides \"import\"", .{});
        return .{ .import = try string(key, resolver, "dep \"import\"", diag) };
    }
    const dir = try string(obj.get("dir"), resolver, "dep \"dir\"", diag);
    const name = try string(obj.get("name"), resolver, "dep \"name\"", diag);
    if (obj.count() != 2) return invalid(diag, resolver, "a target dep has fields besides \"dir\" and \"name\"", .{});
    if (!path_mod.isNormalizedDir(dir)) return invalid(diag, resolver, "dep dir \"{s}\" is not a normalized workspace-relative path", .{dir});
    _ = labelOf(a, dir, name) catch return invalid(diag, resolver, "dep name \"{s}\" is not a valid label name", .{name});
    return .{ .target = .{ .dir = dir, .name = name } };
}

pub fn plan(a: Allocator, resolved: []const Resolved, diag: ?*Diagnostic) SyncError![]const DesiredPackage {
    var by_label: std.StringHashMapUnmanaged(usize) = .empty;
    var providers: std.StringHashMapUnmanaged([]const u8) = .empty;
    const labels = try a.alloc([]const u8, resolved.len);
    for (resolved, labels, 0..) |r, *l, i| {
        l.* = try labelOf(a, r.dir, r.name);
        const gop = try by_label.getOrPut(a, l.*);
        if (gop.found_existing) {
            diagnostic.report(diag, "resolvers \"{s}\" and \"{s}\" both return {s}", .{ resolved[gop.value_ptr.*].resolver, r.resolver, l.* });
            return error.SyncConflict;
        }
        gop.value_ptr.* = i;
        for (r.provides) |key| {
            const p = try providers.getOrPut(a, key);
            if (p.found_existing and !std.mem.eql(u8, p.value_ptr.*, l.*)) {
                diagnostic.report(diag, "{s} and {s} both provide \"{s}\"", .{ p.value_ptr.*, l.*, key });
                return error.SyncConflict;
            }
            p.value_ptr.* = l.*;
        }
    }

    const order = try a.alloc(usize, resolved.len);
    for (order, 0..) |*o, i| o.* = i;
    std.mem.sort(usize, order, resolved, struct {
        fn lessThan(rs: []const Resolved, x: usize, y: usize) bool {
            const o = std.mem.order(u8, rs[x].dir, rs[y].dir);
            return o == .lt or (o == .eq and x < y);
        }
    }.lessThan);

    var packages: std.ArrayList(DesiredPackage) = .empty;
    var i: usize = 0;
    while (i < order.len) {
        const dir = resolved[order[i]].dir;
        var targets: std.ArrayList(Desired) = .empty;
        while (i < order.len and std.mem.eql(u8, resolved[order[i]].dir, dir)) : (i += 1) {
            const r = resolved[order[i]];
            const self_label = labels[order[i]];
            var deps: std.ArrayList([]const u8) = .empty;
            for (r.deps) |d| {
                const dep_label = switch (d) {
                    .import => |key| providers.get(key) orelse continue,
                    .target => |t| try labelOf(a, t.dir, t.name),
                };
                if (std.mem.eql(u8, dep_label, self_label)) continue;
                if (!path_mod.containsStr(deps.items, dep_label)) try deps.append(a, dep_label);
            }
            std.mem.sort([]const u8, deps.items, {}, path_mod.lessThanStr);
            try targets.append(a, .{ .rule = r.rule, .name = r.name, .srcs = r.srcs, .globs = r.globs, .files = if (r.files) |f| try sortedUnique(a, f) else null, .attrs = r.attrs, .deps = deps.items, .existing_only = if (r.existing_only) r.resolver else null });
        }
        try packages.append(a, .{ .dir = dir, .targets = targets.items });
    }
    return packages.toOwnedSlice(a);
}

pub const Change = struct {
    kind: enum { add_dep, remove_dep, add_src, remove_src, add_glob, remove_glob, create_target },
    target: []const u8,
    detail: []const u8,

    pub fn format(self: Change, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.kind) {
            .add_dep => try w.print("{s}: + dep {s}", .{ self.target, self.detail }),
            .remove_dep => try w.print("{s}: - dep {s}", .{ self.target, self.detail }),
            .add_src => try w.print("{s}: + src {s}", .{ self.target, self.detail }),
            .remove_src => try w.print("{s}: - src {s}", .{ self.target, self.detail }),
            .add_glob => try w.print("{s}: + glob {s}", .{ self.target, self.detail }),
            .remove_glob => try w.print("{s}: - glob {s}", .{ self.target, self.detail }),
            .create_target => try w.print("{s}: + {s} target", .{ self.target, self.detail }),
        }
    }
};

pub const Rewrite = struct {
    source: []const u8,
    changes: []const Change,
    opted_out: bool = false,
};

const Edit = struct {
    start: usize,
    end: usize,
    text: []const u8,
};

pub fn rewrite(
    a: Allocator,
    dir: []const u8,
    source: ?[]const u8,
    desired: []const Desired,
    diag: ?*Diagnostic,
) SyncError!Rewrite {
    const src = source orelse "";
    var doc = kdl.parse(a, src) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diagnostic.report(diag, "{s}: cannot parse ({s})", .{ buildPath(a, dir), @errorName(err) });
            return error.InvalidBuildFile;
        },
    };
    defer doc.deinit();

    if (try optedOut(a, dir, doc.nodes, diag)) return .{ .source = src, .changes = &.{}, .opted_out = true };
    try checkAnnotations(a, dir, doc.nodes, diag);

    var edits: std.ArrayList(Edit) = .empty;
    var changes: std.ArrayList(Change) = .empty;
    var appended: std.Io.Writer.Allocating = .init(a);

    for (desired) |want| {
        const label = try labelOf(a, dir, want.name);
        const node = findTarget(doc.nodes, want.name) orelse {
            if (want.existing_only) |plugin| {
                diagnostic.report(diag, "plugin \"{s}\" returned {s}, a {s} target {s} lacks; the plugin declares that it only maintains existing {s} targets", .{ plugin, label, want.rule, buildPath(a, dir), want.rule });
                return error.InvalidResolverOutput;
            }
            try writeTarget(&appended.writer, dir, want);
            try changes.append(a, .{ .kind = .create_target, .target = label, .detail = want.rule });
            for (want.deps) |d| try changes.append(a, .{ .kind = .add_dep, .target = label, .detail = d });
            continue;
        };
        if (isKeep(node.type_annotation)) continue;
        if (!std.mem.eql(u8, node.name, want.rule)) {
            diagnostic.report(diag, "{s} is a {s} target but resolvers derive a {s}; rename one or mark it (keep)", .{ label, node.name, want.rule });
            return error.SyncConflict;
        }
        var new_children: std.ArrayList(NewChild) = .empty;
        var removed: std.ArrayList(kdl.Span) = .empty;
        if (want.files) |files| try srcsEdits(a, src, label, node, want.globs, files, &edits, &changes, &new_children, &removed);
        try depsEdits(a, src, dir, label, node, want.deps, &edits, &changes, &new_children, &removed, diag);
        if (new_children.items.len > 0) try edits.append(a, try addChildren(a, src, node, new_children.items, removed.items));
    }

    if (edits.items.len == 0 and appended.written().len == 0) return .{ .source = src, .changes = changes.items };

    std.mem.sort(Edit, edits.items, {}, struct {
        fn lessThan(_: void, x: Edit, y: Edit) bool {
            return x.start < y.start or (x.start == y.start and x.end < y.end);
        }
    }.lessThan);
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    for (edits.items) |e| {
        try out.appendSlice(a, src[pos..e.start]);
        try out.appendSlice(a, e.text);
        pos = e.end;
    }
    try out.appendSlice(a, src[pos..]);
    if (appended.written().len > 0) {
        if (out.items.len > 0) {
            if (out.items[out.items.len - 1] != '\n') try out.append(a, '\n');
            try out.append(a, '\n');
        }
        try out.appendSlice(a, appended.written());
    }
    return .{ .source = out.items, .changes = changes.items };
}

fn depsEdits(
    a: Allocator,
    src: []const u8,
    dir: []const u8,
    label: []const u8,
    node: kdl.Node,
    derived: []const []const u8,
    edits: *std.ArrayList(Edit),
    changes: *std.ArrayList(Change),
    new_children: *std.ArrayList(NewChild),
    removed: *std.ArrayList(kdl.Span),
    diag: ?*Diagnostic,
) SyncError!void {
    var deps_nodes: std.ArrayList(kdl.Node) = .empty;
    var present: std.ArrayList([]const u8) = .empty;
    for (node.children) |child| {
        if (!std.mem.eql(u8, child.name, "deps")) continue;
        try deps_nodes.append(a, child);
        for (child.children) |sel| try collectDeps(a, dir, label, sel, &present, diag);
    }

    const removals = try a.alloc(std.ArrayList(Edit), deps_nodes.items.len);
    const kept = try a.alloc(bool, deps_nodes.items.len);
    var last_kept: ?kdl.Span = null;
    for (deps_nodes.items, removals, kept) |dn, *rm, *k| {
        rm.* = .empty;
        k.* = false;
        for (dn.typed_args) |arg| {
            const canonical = try canonicalDep(a, dir, label, arg.value, diag);
            if (isKeep(arg.type_annotation) or path_mod.containsStr(derived, canonical)) {
                try present.append(a, canonical);
                last_kept = arg.span;
                k.* = true;
            } else {
                try rm.append(a, .{ .start = backOverSpace(src, arg.span.start), .end = arg.span.end, .text = "" });
                try changes.append(a, .{ .kind = .remove_dep, .target = label, .detail = canonical });
            }
        }
    }

    var added: std.Io.Writer.Allocating = .init(a);
    for (derived) |d| {
        if (path_mod.containsStr(present.items, d)) continue;
        added.writer.writeByte(' ') catch return error.OutOfMemory;
        kdl.writeString(&added.writer, shortLabel(dir, d)) catch return error.OutOfMemory;
        try changes.append(a, .{ .kind = .add_dep, .target = label, .detail = d });
    }
    const new_args = added.written();

    if (deps_nodes.items.len == 0) {
        if (new_args.len > 0) try new_children.append(a, .{ .head = try std.mem.concat(a, u8, &.{ "deps", new_args }) });
        return;
    }

    var survivor: ?usize = null;
    var anchor: ?usize = if (last_kept) |s_| s_.end else null;
    if (anchor == null and new_args.len > 0) {
        for (deps_nodes.items, 0..) |dn, i| {
            if (dn.children.len > 0 or dn.properties.len > 0) {
                survivor = i;
                break;
            }
        } else survivor = 0;
        anchor = deps_nodes.items[survivor.?].name_span.end;
    }
    for (deps_nodes.items, removals, kept, 0..) |dn, rm, k, i| {
        const empties = !k and dn.children.len == 0 and dn.properties.len == 0 and survivor != i;
        if (empties) {
            if (rm.items.len > 0) {
                try edits.append(a, removeNode(src, dn.span));
                try removed.append(a, dn.span);
            }
        } else {
            try edits.appendSlice(a, rm.items);
        }
    }
    if (new_args.len > 0) try edits.append(a, .{ .start = anchor.?, .end = anchor.?, .text = new_args });
}

fn collectDeps(a: Allocator, dir: []const u8, label: []const u8, node: kdl.Node, out: *std.ArrayList([]const u8), diag: ?*Diagnostic) SyncError!void {
    for (node.args) |v| try out.append(a, try canonicalDep(a, dir, label, v, diag));
    for (node.children) |child| try collectDeps(a, dir, label, child, out, diag);
}

fn canonicalDep(a: Allocator, dir: []const u8, label: []const u8, value: kdl.Value, diag: ?*Diagnostic) SyncError![]const u8 {
    const raw = value.asString() orelse {
        diagnostic.report(diag, "{s}: a dep is not a string", .{label});
        return error.InvalidBuildFile;
    };
    const parsed = Label.parseRelative(raw, dir) catch {
        diagnostic.report(diag, "{s}: dep \"{s}\" is not a label", .{ label, raw });
        return error.InvalidBuildFile;
    };
    return parsed.formatAlloc(a);
}

const NewChild = struct {
    head: []const u8,
    globs: []const u8 = "",

    fn write(self: NewChild, w: *std.Io.Writer, indent: []const u8, inline_block: bool) std.Io.Writer.Error!void {
        try w.writeAll(self.head);
        if (self.globs.len == 0) return;
        if (inline_block) return w.print(" {{ glob{s} }}", .{self.globs});
        try w.print(" {{\n{s}    glob{s}\n{s}}}", .{ indent, self.globs, indent });
    }
};

fn srcsEdits(
    a: Allocator,
    src: []const u8,
    label: []const u8,
    node: kdl.Node,
    globs: []const []const u8,
    files: []const []const u8,
    edits: *std.ArrayList(Edit),
    changes: *std.ArrayList(Change),
    new_children: *std.ArrayList(NewChild),
    removed: *std.ArrayList(kdl.Span),
) SyncError!void {
    const covered = try a.alloc(bool, files.len);
    @memset(covered, false);

    const GlobNode = struct { node: kdl.Node, parent: usize, excludes: []const []const u8, removals: std.ArrayList(Edit) = .empty, kept: bool = false };
    const SrcsNode = struct { node: kdl.Node, removals: std.ArrayList(Edit) = .empty, kept: bool = false };
    var srcs_nodes: std.ArrayList(SrcsNode) = .empty;
    var glob_nodes: std.ArrayList(GlobNode) = .empty;
    var last_literal: ?usize = null;
    var last_glob: ?usize = null;
    for (node.children) |child| {
        if (!std.mem.eql(u8, child.name, "srcs")) continue;
        var sn: SrcsNode = .{ .node = child };
        for (child.typed_args) |arg| {
            const path = arg.value.asString() orelse {
                sn.kept = true;
                continue;
            };
            const index = indexOfStr(files, path);
            if (index) |i| covered[i] = true;
            if (index != null or isKeep(arg.type_annotation)) {
                sn.kept = true;
                last_literal = arg.span.end;
            } else {
                try sn.removals.append(a, .{ .start = backOverSpace(src, arg.span.start), .end = arg.span.end, .text = "" });
                try changes.append(a, .{ .kind = .remove_src, .target = label, .detail = path });
            }
        }
        for (child.children) |g| {
            if (!std.mem.eql(u8, g.name, "glob")) {
                sn.kept = true;
                continue;
            }
            var excludes: std.ArrayList([]const u8) = .empty;
            for (g.children) |ex| {
                if (!std.mem.eql(u8, ex.name, "exclude")) continue;
                for (ex.args) |v| if (v.asString()) |p| try excludes.append(a, p);
            }
            var gn: GlobNode = .{ .node = g, .parent = srcs_nodes.items.len, .excludes = excludes.items };
            for (g.typed_args) |arg| {
                const pattern = arg.value.asString() orelse {
                    gn.kept = true;
                    continue;
                };
                var matched = false;
                for (files) |f| matched = matched or globMatches(pattern, gn.excludes, f);
                if (matched or isKeep(arg.type_annotation)) {
                    for (files, covered) |f, *c| c.* = c.* or globMatches(pattern, gn.excludes, f);
                    gn.kept = true;
                    if (gn.excludes.len == 0) last_glob = arg.span.end;
                } else {
                    try gn.removals.append(a, .{ .start = backOverSpace(src, arg.span.start), .end = arg.span.end, .text = "" });
                    try changes.append(a, .{ .kind = .remove_glob, .target = label, .detail = pattern });
                }
            }
            try glob_nodes.append(a, gn);
        }
        try srcs_nodes.append(a, sn);
    }

    var new_globs: std.ArrayList([]const u8) = .empty;
    var new_literals: std.ArrayList([]const u8) = .empty;
    for (files, covered) |f, *c| {
        if (c.*) continue;
        for (globs) |g| {
            if (!glob_match.match(g, f)) continue;
            try new_globs.append(a, g);
            for (files, covered) |other, *oc| oc.* = oc.* or glob_match.match(g, other);
            break;
        } else {
            try new_literals.append(a, f);
            c.* = true;
        }
    }
    std.mem.sort([]const u8, new_globs.items, {}, path_mod.lessThanStr);
    const literal_args = try argsText(a, new_literals.items);
    const glob_args = try argsText(a, new_globs.items);
    for (new_literals.items) |f| try changes.append(a, .{ .kind = .add_src, .target = label, .detail = f });
    for (new_globs.items) |g| try changes.append(a, .{ .kind = .add_glob, .target = label, .detail = g });

    if (srcs_nodes.items.len == 0) {
        if (literal_args.len > 0 or glob_args.len > 0) {
            try new_children.append(a, .{ .head = try std.mem.concat(a, u8, &.{ "srcs", literal_args }), .globs = glob_args });
        }
        return;
    }

    const first = srcs_nodes.items[0].node;
    var glob_survivor: ?usize = null;
    var insertions: std.ArrayList(Edit) = .empty;
    var first_receives = false;
    var glob_into_first_block = false;
    if (literal_args.len > 0) {
        first_receives = first_receives or last_literal == null;
        const at = last_literal orelse first.name_span.end;
        try insertions.append(a, .{ .start = at, .end = at, .text = literal_args });
    }
    if (glob_args.len > 0) {
        if (last_glob) |at| {
            try insertions.append(a, .{ .start = at, .end = at, .text = glob_args });
        } else if (firstWithoutExcludes(GlobNode, glob_nodes.items)) |gi| {
            glob_survivor = gi;
            const at = glob_nodes.items[gi].node.name_span.end;
            try insertions.append(a, .{ .start = at, .end = at, .text = glob_args });
        } else {
            first_receives = true;
            const glob_line: NewChild = .{ .head = try std.mem.concat(a, u8, &.{ "glob", glob_args }) };
            if (first.children_span != null) {
                glob_into_first_block = true;
                var going: std.ArrayList(kdl.Span) = .empty;
                for (glob_nodes.items) |gn| {
                    if (gn.parent == 0 and !gn.kept and gn.node.properties.len == 0) try going.append(a, gn.node.span);
                }
                try insertions.append(a, try addChildren(a, src, first, &.{glob_line}, going.items));
            } else {
                const indent = lineIndent(src, first.span.start);
                const text = try std.fmt.allocPrint(a, " {{\n{s}    {s}\n{s}}}", .{ indent, glob_line.head, indent });
                try insertions.append(a, .{ .start = first.span.end, .end = first.span.end, .text = text });
            }
        }
    }

    for (glob_nodes.items, 0..) |gn, i| {
        const survives = gn.kept or gn.node.properties.len > 0 or glob_survivor == i;
        if (survives) srcs_nodes.items[gn.parent].kept = true;
    }
    for (srcs_nodes.items, 0..) |sn, i| {
        const survives = sn.kept or sn.node.properties.len > 0 or (i == 0 and first_receives);
        if (!survives) {
            if (sn.removals.items.len > 0 or sn.node.children.len > 0) {
                try edits.append(a, removeNode(src, sn.node.span));
                try removed.append(a, sn.node.span);
            }
            continue;
        }
        try edits.appendSlice(a, sn.removals.items);
        var emptied: usize = 0;
        for (glob_nodes.items, 0..) |gn, gi| {
            if (gn.parent == i and !gn.kept and gn.node.properties.len == 0 and glob_survivor != gi) emptied += 1;
        }
        const receives_glob = i == 0 and glob_into_first_block;
        if (sn.node.children_span) |block| if (emptied > 0 and emptied == sn.node.children.len and !receives_glob) {
            try edits.append(a, .{ .start = backOverSpace(src, block.start), .end = block.end, .text = "" });
            continue;
        };
        for (glob_nodes.items, 0..) |gn, gi| {
            if (gn.parent != i) continue;
            const empties = !gn.kept and gn.node.properties.len == 0 and glob_survivor != gi;
            if (empties) {
                try edits.append(a, removeNode(src, gn.node.span));
            } else try edits.appendSlice(a, gn.removals.items);
        }
    }
    try edits.appendSlice(a, insertions.items);
}

fn globMatches(pattern: []const u8, excludes: []const []const u8, path: []const u8) bool {
    for (excludes) |e| if (glob_match.match(e, path)) return false;
    return glob_match.match(pattern, path);
}

fn firstWithoutExcludes(comptime T: type, nodes: []const T) ?usize {
    for (nodes, 0..) |n, i| if (n.excludes.len == 0) return i;
    return null;
}

fn argsText(a: Allocator, items: []const []const u8) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    for (items) |s| {
        out.writer.writeByte(' ') catch return error.OutOfMemory;
        kdl.writeString(&out.writer, s) catch return error.OutOfMemory;
    }
    return out.written();
}

fn addChildren(a: Allocator, src: []const u8, node: kdl.Node, children: []const NewChild, removed: []const kdl.Span) Allocator.Error!Edit {
    return addChildrenInner(a, src, node, children, removed) catch return error.OutOfMemory;
}

fn addChildrenInner(a: Allocator, src: []const u8, node: kdl.Node, children: []const NewChild, removed: []const kdl.Span) !Edit {
    const indent = lineIndent(src, node.span.start);
    const child_indent = try std.mem.concat(a, u8, &.{ indent, "    " });
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    if (node.children_span) |block| {
        var last_kept: ?kdl.Node = null;
        for (node.children) |child| {
            for (removed) |r| {
                if (r.start == child.span.start) break;
            } else last_kept = child;
        }
        const last = last_kept orelse {
            const inner = src[block.start + 1 .. block.end - 1];
            if (std.mem.trim(u8, inner, " \t\r\n").len == 0) {
                try w.writeAll("{\n");
                for (children) |c| {
                    try w.writeAll(child_indent);
                    try c.write(w, child_indent, false);
                    try w.writeByte('\n');
                }
                try w.print("{s}}}", .{indent});
                return .{ .start = block.start, .end = block.end, .text = out.written() };
            }
            const close = block.end - 1;
            const line_start = backOverSpace(src, close);
            if (line_start > 0 and src[line_start - 1] == '\n') {
                for (children) |c| {
                    try w.writeAll(child_indent);
                    try c.write(w, child_indent, false);
                    try w.writeByte('\n');
                }
                return .{ .start = line_start, .end = line_start, .text = out.written() };
            }
            for (children) |c| {
                try c.write(w, "", true);
                try w.writeByte(' ');
            }
            return .{ .start = close, .end = close, .text = out.written() };
        };
        const line_end = std.mem.findScalarPos(u8, src, last.span.end, '\n') orelse src.len;
        if (line_end >= block.end) {
            for (children) |c| {
                try w.writeAll("; ");
                try c.write(w, "", true);
            }
            return .{ .start = last.span.end, .end = last.span.end, .text = out.written() };
        }
        const last_indent = lineIndent(src, last.span.start);
        const at = if (line_end > 0 and src[line_end - 1] == '\r') line_end - 1 else line_end;
        for (children) |c| {
            try w.print("\n{s}", .{last_indent});
            try c.write(w, last_indent, false);
        }
        return .{ .start = at, .end = at, .text = out.written() };
    }
    try w.writeAll(" {\n");
    for (children) |c| {
        try w.writeAll(child_indent);
        try c.write(w, child_indent, false);
        try w.writeByte('\n');
    }
    try w.print("{s}}}", .{indent});
    return .{ .start = node.span.end, .end = node.span.end, .text = out.written() };
}

fn removeNode(src: []const u8, span: kdl.Span) Edit {
    const start = backOverSpace(src, span.start);
    var end = span.end;
    while (end < src.len and isHorizontalSpace(src[end])) end += 1;
    const line_start = start == 0 or src[start - 1] == '\n';
    if (line_start and (end == src.len or src[end] == '\n' or src[end] == '\r')) {
        if (end < src.len and src[end] == '\r') end += 1;
        if (end < src.len and src[end] == '\n') end += 1;
        return .{ .start = start, .end = end, .text = "" };
    }
    end = span.end;
    if (end < src.len and src[end] == ';') end += 1;
    return .{ .start = span.start, .end = end, .text = "" };
}

fn writeTarget(w: *std.Io.Writer, dir: []const u8, t: Desired) Allocator.Error!void {
    writeTargetInner(w, dir, t) catch return error.OutOfMemory;
}

fn writeTargetInner(w: *std.Io.Writer, dir: []const u8, t: Desired) std.Io.Writer.Error!void {
    try w.print("{s} ", .{t.rule});
    try kdl.writeString(w, t.name);
    if (t.srcs.len == 0 and t.globs.len == 0 and t.attrs.len == 0 and t.deps.len == 0) {
        try w.writeByte('\n');
        return;
    }
    try w.writeAll(" {\n");
    if (t.srcs.len > 0 or t.globs.len > 0) {
        try w.writeAll("    srcs");
        for (t.srcs) |s| {
            try w.writeByte(' ');
            try kdl.writeString(w, s);
        }
        if (t.globs.len > 0) {
            try w.writeAll(" {\n        glob");
            for (t.globs) |g| {
                try w.writeByte(' ');
                try kdl.writeString(w, g);
            }
            try w.writeAll("\n    }");
        }
        try w.writeByte('\n');
    }
    for (t.attrs) |attr| {
        try w.print("    {s} ", .{attr.key});
        try kdl.writeString(w, attr.value);
        try w.writeByte('\n');
    }
    if (t.deps.len > 0) {
        try w.writeAll("    deps");
        for (t.deps) |d| {
            try w.writeByte(' ');
            try kdl.writeString(w, shortLabel(dir, d));
        }
        try w.writeByte('\n');
    }
    try w.writeAll("}\n");
}

fn shortLabel(dir: []const u8, canonical: []const u8) []const u8 {
    const rest = canonical["//".len..];
    if (std.mem.startsWith(u8, rest, dir) and rest.len > dir.len and rest[dir.len] == ':') return rest[dir.len..];
    return canonical;
}

fn optedOut(a: Allocator, dir: []const u8, nodes: []const kdl.Node, diag: ?*Diagnostic) SyncError!bool {
    for (nodes) |node| {
        if (!std.mem.eql(u8, node.name, "package") or node.args.len != 0) continue;
        const sync_node = node.findChild("sync") orelse continue;
        if (sync_node.args.len == 1 and sync_node.properties.len == 0 and sync_node.children.len == 0) {
            if (sync_node.args[0].asBool()) |enabled| return !enabled;
        }
        diagnostic.report(diag, "{s}: `package {{ sync }}` takes one boolean (#true or #false)", .{buildPath(a, dir)});
        return error.InvalidBuildFile;
    }
    return false;
}

fn checkAnnotations(a: Allocator, dir: []const u8, nodes: []const kdl.Node, diag: ?*Diagnostic) SyncError!void {
    for (nodes) |node| {
        if (node.args.len != 1) continue;
        const name = node.args[0].asString() orelse continue;
        if (node.type_annotation) |t| if (!isKeep(t)) return badAnnotation(a, dir, name, t, diag);
        if (node.typed_args[0].type_annotation) |t| return badAnnotation(a, dir, name, t, diag);
        for (node.children) |child| {
            if (std.mem.eql(u8, child.name, "srcs")) {
                try checkSrcsAnnotations(a, dir, name, child, diag);
                continue;
            }
            if (!std.mem.eql(u8, child.name, "deps")) continue;
            if (child.type_annotation) |t| return badAnnotation(a, dir, name, t, diag);
            try checkDepAnnotations(a, dir, name, child, diag);
        }
    }
}

fn checkDepAnnotations(a: Allocator, dir: []const u8, target: []const u8, node: kdl.Node, diag: ?*Diagnostic) SyncError!void {
    for (node.typed_args) |arg| {
        if (arg.type_annotation) |t| if (!isKeep(t)) return badAnnotation(a, dir, target, t, diag);
    }
    for (node.children) |child| {
        if (child.type_annotation) |t| return badAnnotation(a, dir, target, t, diag);
        try checkDepAnnotations(a, dir, target, child, diag);
    }
}

fn checkSrcsAnnotations(a: Allocator, dir: []const u8, target: []const u8, srcs: kdl.Node, diag: ?*Diagnostic) SyncError!void {
    if (srcs.type_annotation) |t| return badAnnotation(a, dir, target, t, diag);
    for (srcs.typed_args) |arg| {
        if (arg.type_annotation) |t| if (!isKeep(t)) return badAnnotation(a, dir, target, t, diag);
    }
    for (srcs.children) |child| {
        if (!std.mem.eql(u8, child.name, "glob")) continue;
        if (child.type_annotation) |t| return badAnnotation(a, dir, target, t, diag);
        for (child.typed_args) |arg| {
            if (arg.type_annotation) |t| if (!isKeep(t)) return badAnnotation(a, dir, target, t, diag);
        }
    }
}

fn badAnnotation(a: Allocator, dir: []const u8, target: []const u8, annotation: []const u8, diag: ?*Diagnostic) SyncError {
    diagnostic.report(diag, "{s}: target \"{s}\" has the annotation ({s}); sync knows only (keep)", .{ buildPath(a, dir), target, annotation });
    return error.InvalidBuildFile;
}

fn findTarget(nodes: []const kdl.Node, name: []const u8) ?kdl.Node {
    for (nodes) |node| {
        if (node.args.len != 1) continue;
        const n = node.args[0].asString() orelse continue;
        if (std.mem.eql(u8, n, name)) return node;
    }
    return null;
}

fn isKeep(annotation: ?[]const u8) bool {
    return if (annotation) |t| std.mem.eql(u8, t, keep_annotation) else false;
}

pub fn labelOf(a: Allocator, dir: []const u8, name: []const u8) SyncError![]const u8 {
    const s = try std.fmt.allocPrint(a, "//{s}:{s}", .{ dir, name });
    _ = Label.parseCanonical(s) catch return error.InvalidResolverOutput;
    return s;
}

fn buildPath(a: Allocator, dir: []const u8) []const u8 {
    if (dir.len == 0) return "BUILD.kdl";
    return std.fmt.allocPrint(a, "{s}/BUILD.kdl", .{dir}) catch dir;
}

pub fn validRule(rule: []const u8) bool {
    if (rule.len == 0 or !(std.ascii.isAlphabetic(rule[0]) or rule[0] == '_')) return false;
    for (rule) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-')) return false;
    return true;
}

fn lineIndent(src: []const u8, pos: usize) []const u8 {
    const start = backOverSpace(src, pos);
    if (start == 0 or src[start - 1] == '\n') return src[start..pos];
    return "";
}

fn backOverSpace(src: []const u8, pos: usize) usize {
    var p = pos;
    while (p > 0 and isHorizontalSpace(src[p - 1])) p -= 1;
    return p;
}

fn isHorizontalSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t';
}

fn sortedUnique(a: Allocator, items: []const []const u8) Allocator.Error![]const []const u8 {
    const sorted = try a.dupe([]const u8, items);
    std.mem.sort([]const u8, sorted, {}, path_mod.lessThanStr);
    var n: usize = 0;
    for (sorted) |x| {
        if (n > 0 and std.mem.eql(u8, sorted[n - 1], x)) continue;
        sorted[n] = x;
        n += 1;
    }
    return sorted[0..n];
}

fn indexOfStr(list: []const []const u8, s: []const u8) ?usize {
    for (list, 0..) |x, i| if (std.mem.eql(u8, x, s)) return i;
    return null;
}

pub fn parseResponse(a: Allocator, resolver: []const u8, json: []const u8, diag: ?*Diagnostic) SyncError!std.json.ObjectMap {
    const value = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return invalid(diag, resolver, "response is not valid JSON", .{}),
    };
    const root = try object(value, resolver, "the response", diag);
    if (root.get("error")) |msg| {
        if (msg != .string) return invalid(diag, resolver, "\"error\" is not a string", .{});
        diagnostic.report(diag, "resolver \"{s}\" failed: {s}", .{ resolver, msg.string });
        return error.ResolverFailed;
    }
    const version = root.get("protocol") orelse return invalid(diag, resolver, "response has no \"protocol\"", .{});
    if (version != .integer or version.integer != protocol_version) {
        return invalid(diag, resolver, "response protocol is not {d}", .{protocol_version});
    }
    return root;
}

pub fn invalid(diag: ?*Diagnostic, resolver: []const u8, comptime fmt: []const u8, args: anytype) SyncError {
    if (diag) |d| {
        const detail = std.fmt.allocPrint(d.allocator, fmt, args) catch return error.InvalidResolverOutput;
        defer d.allocator.free(detail);
        d.set("resolver \"{s}\" broke protocol {d}: {s}", .{ resolver, protocol_version, detail });
    }
    return error.InvalidResolverOutput;
}

pub fn object(v: std.json.Value, resolver: []const u8, what: []const u8, diag: ?*Diagnostic) SyncError!std.json.ObjectMap {
    return switch (v) {
        .object => |o| o,
        else => invalid(diag, resolver, "{s} is not an object", .{what}),
    };
}

pub fn array(v: ?std.json.Value, resolver: []const u8, what: []const u8, diag: ?*Diagnostic) SyncError![]const std.json.Value {
    const val = v orelse return invalid(diag, resolver, "\"{s}\" is missing", .{what});
    return switch (val) {
        .array => |x| x.items,
        else => invalid(diag, resolver, "\"{s}\" is not an array", .{what}),
    };
}

pub fn optionalArray(v: ?std.json.Value, resolver: []const u8, what: []const u8, diag: ?*Diagnostic) SyncError![]const std.json.Value {
    if (v == null) return &.{};
    return array(v, resolver, what, diag);
}

pub fn string(v: ?std.json.Value, resolver: []const u8, what: []const u8, diag: ?*Diagnostic) SyncError![]const u8 {
    const val = v orelse return invalid(diag, resolver, "{s} is missing", .{what});
    return switch (val) {
        .string => |s| s,
        else => invalid(diag, resolver, "{s} is not a string", .{what}),
    };
}

pub fn stringArray(a: Allocator, v: ?std.json.Value, resolver: []const u8, what: []const u8, diag: ?*Diagnostic) SyncError![]const []const u8 {
    const items = try optionalArray(v, resolver, what, diag);
    const out = try a.alloc([]const u8, items.len);
    for (items, out) |item, *o| o.* = try string(item, resolver, what, diag);
    return out;
}

const testing = std.testing;

fn expectRewrite(dir: []const u8, source: ?[]const u8, desired: []const Desired, want: []const u8) !Rewrite {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try rewrite(a, dir, source, desired, null);
    try testing.expectEqualStrings(want, first.source);
    const again = try rewrite(a, dir, first.source, desired, null);
    try testing.expectEqualStrings(want, again.source);
    try testing.expectEqual(0, again.changes.len);
    return .{ .source = "", .changes = &.{}, .opted_out = first.opted_out };
}

test "rewrite appends a derived dep and keeps the line's comment and the other targets" {
    const src =
        \\// The library.
        \\ts_library "a" {
        \\    srcs "x.ts"
        \\    deps ":b" // b is local
        \\}
        \\
        \\genrule "other" { deps "//z:z" }
        \\
    ;
    _ = try expectRewrite("libs/a", src, &.{.{ .rule = "ts_library", .name = "a", .deps = &.{ "//libs/a:b", "//libs/c:c" } }},
        \\// The library.
        \\ts_library "a" {
        \\    srcs "x.ts"
        \\    deps ":b" "//libs/c:c" // b is local
        \\}
        \\
        \\genrule "other" { deps "//z:z" }
        \\
    );
}

test "rewrite removes a stale derived dep but keeps (keep) deps and deps inside select" {
    const src =
        \\ts_library "a" {
        \\    deps "//old:old" (keep)"//:bun-workspace" ":c" {
        \\        select {
        \\            os="linux" "//linux:only"
        \\        }
        \\    }
        \\}
        \\
    ;
    _ = try expectRewrite("a", src, &.{.{ .rule = "ts_library", .name = "a", .deps = &.{ "//a:c", "//linux:only", "//new:new" } }},
        \\ts_library "a" {
        \\    deps (keep)"//:bun-workspace" ":c" "//new:new" {
        \\        select {
        \\            os="linux" "//linux:only"
        \\        }
        \\    }
        \\}
        \\
    );
}

test "rewrite drops a deps line that only held stale deps" {
    const src = "zig_test \"t\" {\n    tags \"slow\"\n    deps \":gone\" \"//x:gone\"\n}\n";
    _ = try expectRewrite("p", src, &.{.{ .rule = "zig_test", .name = "t" }}, "zig_test \"t\" {\n    tags \"slow\"\n}\n");
}

test "rewrite adds a deps child after the last child, into an empty block, or as a new block" {
    const src =
        \\  bun_test "t" {
        \\      srcs "a.ts" // tests
        \\  }
        \\bun_test "u" {}
        \\bun_test "v"
        \\bun_test "w" { srcs "a.ts" }
        \\
    ;
    const desired = [_]Desired{
        .{ .rule = "bun_test", .name = "t", .deps = &.{"//p:lib"} },
        .{ .rule = "bun_test", .name = "u", .deps = &.{"//p:lib"} },
        .{ .rule = "bun_test", .name = "v", .deps = &.{"//p:lib"} },
        .{ .rule = "bun_test", .name = "w", .deps = &.{"//p:lib"} },
    };
    _ = try expectRewrite("p", src, &desired,
        \\  bun_test "t" {
        \\      srcs "a.ts" // tests
        \\      deps ":lib"
        \\  }
        \\bun_test "u" {
        \\    deps ":lib"
        \\}
        \\bun_test "v" {
        \\    deps ":lib"
        \\}
        \\bun_test "w" { srcs "a.ts"; deps ":lib" }
        \\
    );
}

test "rewrite creates missing targets, and a missing BUILD.kdl" {
    const desired = [_]Desired{
        .{ .rule = "ts_library", .name = "lib", .srcs = &.{"package.json"}, .globs = &.{"*.ts"}, .deps = &.{"//:bun-workspace"} },
        .{ .rule = "bun_test", .name = "test", .deps = &.{"//libs/a:lib"} },
        .{ .rule = "marker", .name = "bare" },
    };
    const created =
        \\ts_library "lib" {
        \\    srcs "package.json" {
        \\        glob "*.ts"
        \\    }
        \\    deps "//:bun-workspace"
        \\}
        \\bun_test "test" {
        \\    deps ":lib"
        \\}
        \\marker "bare"
        \\
    ;
    _ = try expectRewrite("libs/a", null, &desired, created);
    _ = try expectRewrite("libs/a", "// Hand-written.\nzig_fmt \"fmt\"", &desired, "// Hand-written.\nzig_fmt \"fmt\"\n\n" ++ created);
}

test "rewrite writes a created target's attrs and leaves an existing target's alone" {
    const desired = [_]Desired{
        .{ .rule = "tf_validate", .name = "validate", .attrs = &.{ .{ .key = "providers", .value = "tf_live" }, .{ .key = "mode", .value = "a \"b\"" } }, .deps = &.{"//infra/live:live"} },
        .{ .rule = "tf_validate", .name = "bare", .attrs = &.{.{ .key = "providers", .value = "tf_live" }} },
    };
    _ = try expectRewrite("infra/live", null, &desired,
        \\tf_validate "validate" {
        \\    providers "tf_live"
        \\    mode "a \"b\""
        \\    deps ":live"
        \\}
        \\tf_validate "bare" {
        \\    providers "tf_live"
        \\}
        \\
    );
    const existing =
        \\tf_validate "validate" {
        \\    deps ":live"
        \\}
        \\tf_validate "bare" {
        \\    providers "other"
        \\}
        \\
    ;
    _ = try expectRewrite("infra/live", existing, &desired, existing);
}

test "rewrite keeps srcs entries that cover owned files, drops the rest and fills the gaps" {
    const src =
        \\ts_library "a" {
        \\    srcs "package.json" "old.json" (keep)"data.json" {
        \\        glob "src/*.ts" "lua/*.lua" (keep)"testdata/**"
        \\    }
        \\    deps ":b"
        \\}
        \\
    ;
    const want: Desired = .{
        .rule = "ts_library",
        .name = "a",
        .globs = &.{ "*.ts", "lib/**/*.ts", "src/**/*.ts" },
        .files = &.{ "index.ts", "lib/c.ts", "package.json", "src/a.ts", "src/x/b.ts", "tsconfig.json" },
        .deps = &.{"//p:b"},
    };
    _ = try expectRewrite("p", src, &.{want},
        \\ts_library "a" {
        \\    srcs "package.json" (keep)"data.json" "tsconfig.json" {
        \\        glob "src/*.ts" (keep)"testdata/**" "*.ts" "lib/**/*.ts" "src/**/*.ts"
        \\    }
        \\    deps ":b"
        \\}
        \\
    );
}

test "rewrite removes an emptied glob block or srcs node" {
    const src =
        \\ts_library "a" {
        \\    srcs "package.json" {
        \\        glob "lua/*.lua"
        \\    }
        \\}
        \\ts_library "b" {
        \\    srcs "gone.txt" {
        \\        glob "lua/*.lua"
        \\    }
        \\    deps ":a"
        \\}
        \\
    ;
    _ = try expectRewrite("p", src, &.{
        .{ .rule = "ts_library", .name = "a", .files = &.{"package.json"} },
        .{ .rule = "ts_library", .name = "b", .files = &.{}, .deps = &.{"//p:a"} },
    },
        \\ts_library "a" {
        \\    srcs "package.json"
        \\}
        \\ts_library "b" {
        \\    deps ":a"
        \\}
        \\
    );
}

test "rewrite adds a glob block to srcs, and a srcs child to a target without one" {
    const src =
        \\ts_library "a" {
        \\    srcs "package.json"
        \\}
        \\ts_library "b" {
        \\    deps ":a"
        \\}
        \\
    ;
    const files: []const []const u8 = &.{ "a.ts", "package.json" };
    _ = try expectRewrite("p", src, &.{
        .{ .rule = "ts_library", .name = "a", .globs = &.{"*.ts"}, .files = files },
        .{ .rule = "ts_library", .name = "b", .globs = &.{"*.ts"}, .files = files, .deps = &.{"//p:a"} },
    },
        \\ts_library "a" {
        \\    srcs "package.json" {
        \\        glob "*.ts"
        \\    }
        \\}
        \\ts_library "b" {
        \\    deps ":a"
        \\    srcs "package.json" {
        \\        glob "*.ts"
        \\    }
        \\}
        \\
    );
}

test "rewrite leaves srcs alone when the resolver lists no files" {
    const src = "ts_library \"a\" {\n    srcs \"x.lua\"\n}\n";
    _ = try expectRewrite("p", src, &.{.{ .rule = "ts_library", .name = "a", .globs = &.{"*.ts"} }}, src);
}

test "rewrite rejects an annotation in srcs other than (keep)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const want = [_]Desired{.{ .rule = "ts_library", .name = "a", .files = &.{} }};
    for ([_][]const u8{ "ts_library \"a\" { srcs (kep)\"x\" }", "ts_library \"a\" { srcs { glob (kep)\"*.ts\" } }", "ts_library \"a\" { srcs { (k)glob \"*.ts\" } }" }) |src| {
        try testing.expectError(error.InvalidBuildFile, rewrite(arena.allocator(), "p", src, &want, null));
    }
}

test "rewrite adds deps where an emptied srcs node was the last child" {
    const src =
        \\ts_library "a" {
        \\    tags "x"
        \\    srcs "gone.txt"
        \\}
        \\ts_library "b" {
        \\    srcs "gone.txt"
        \\}
        \\
    ;
    _ = try expectRewrite("p", src, &.{
        .{ .rule = "ts_library", .name = "a", .files = &.{}, .deps = &.{"//q:q"} },
        .{ .rule = "ts_library", .name = "b", .files = &.{}, .deps = &.{"//q:q"} },
    },
        \\ts_library "a" {
        \\    tags "x"
        \\    deps "//q:q"
        \\}
        \\ts_library "b" {
        \\    deps "//q:q"
        \\}
        \\
    );
}

test "rewrite adds a literal and a glob block to a srcs node without a block" {
    const src = "ts_library \"a\" {\n    srcs \"package.json\"\n}\n";
    _ = try expectRewrite("p", src, &.{.{ .rule = "ts_library", .name = "a", .globs = &.{"*.ts"}, .files = &.{ "a.ts", "package.json", "tsconfig.json" } }},
        \\ts_library "a" {
        \\    srcs "package.json" "tsconfig.json" {
        \\        glob "*.ts"
        \\    }
        \\}
        \\
    );
}

test "rewrite removes an emptied first srcs node when the additions go to a later one" {
    const src = "ts_library \"a\" {\n    srcs \"gone.txt\"\n    srcs \"package.json\"\n}\n";
    _ = try expectRewrite("p", src, &.{.{ .rule = "ts_library", .name = "a", .files = &.{ "package.json", "tsconfig.json" } }}, "ts_library \"a\" {\n    srcs \"package.json\" \"tsconfig.json\"\n}\n");
}

test "rewrite adds a glob to a srcs block whose excluded globs it empties" {
    const src =
        \\ts_library "a" {
        \\    srcs "package.json" {
        \\        glob "gone/*.ts" {
        \\            exclude "gone/x.ts"
        \\        }
        \\    }
        \\}
        \\
    ;
    _ = try expectRewrite("p", src, &.{.{ .rule = "ts_library", .name = "a", .globs = &.{"*.ts"}, .files = &.{ "a.ts", "package.json" } }},
        \\ts_library "a" {
        \\    srcs "package.json" {
        \\        glob "*.ts"
        \\    }
        \\}
        \\
    );
    _ = try expectRewrite("p", "ts_library \"a\" { srcs { glob \"gone/*.ts\" { exclude \"gone/x.ts\" } } }\n", &.{.{ .rule = "ts_library", .name = "a", .globs = &.{"*.ts"}, .files = &.{"a.ts"} }}, "ts_library \"a\" { srcs {  glob \"*.ts\" } }\n");
}

test "parseResolveResponse reads files and rejects a path that is not package-relative" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scope: Scope = .{ .include = &.{"**"} };
    const with = try parseResolveResponse(a, "r", "{\"protocol\":2,\"packages\":[{\"dir\":\"a\",\"targets\":[{\"rule\":\"lib\",\"name\":\"a\",\"files\":[\"src/x.ts\"]}]}]}", scope, null);
    try testing.expectEqualStrings("src/x.ts", with[0].files.?[0]);
    const without = try parseResolveResponse(a, "r", "{\"protocol\":2,\"packages\":[{\"dir\":\"a\",\"targets\":[{\"rule\":\"lib\",\"name\":\"a\"}]}]}", scope, null);
    try testing.expectEqual(null, without[0].files);
    for ([_][]const u8{ "../x.ts", "/x.ts", "" }) |bad| {
        const json = try std.fmt.allocPrint(a, "{{\"protocol\":2,\"packages\":[{{\"dir\":\"a\",\"targets\":[{{\"rule\":\"lib\",\"name\":\"a\",\"files\":[\"{s}\"]}}]}}]}}", .{bad});
        try testing.expectError(error.InvalidResolverOutput, parseResolveResponse(a, "r", json, scope, null));
    }
}

test "parseResolveResponse reads attrs and rejects a bad key, a reserved key or a value that is not a string" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag = Diagnostic.init(testing.allocator);
    defer diag.deinit();
    const scope: Scope = .{ .include = &.{"**"} };
    const ok = try parseResolveResponse(a, "r", "{\"protocol\":2,\"packages\":[{\"dir\":\"a\",\"targets\":[{\"rule\":\"lib\",\"name\":\"a\",\"attrs\":{\"providers\":\"tf_live\",\"mode\":\"x\"}}]}]}", scope, &diag);
    try testing.expectEqual(2, ok[0].attrs.len);
    try testing.expectEqualStrings("providers", ok[0].attrs[0].key);
    try testing.expectEqualStrings("tf_live", ok[0].attrs[0].value);
    try testing.expectEqualStrings("mode", ok[0].attrs[1].key);
    const without = try parseResolveResponse(a, "r", "{\"protocol\":2,\"packages\":[{\"dir\":\"a\",\"targets\":[{\"rule\":\"lib\",\"name\":\"a\"}]}]}", scope, &diag);
    try testing.expectEqual(0, without[0].attrs.len);

    const cases = [_]struct { attrs: []const u8, msg: []const u8 }{
        .{ .attrs = "[]", .msg = "\"attrs\" is not an object" },
        .{ .attrs = "{\"providers\":1}", .msg = "attr \"providers\" is not a string" },
        .{ .attrs = "{\"a b\":\"x\"}", .msg = "attr key \"a b\" is not a bare KDL identifier" },
        .{ .attrs = "{\"deps\":\"x\"}", .msg = "attr key \"deps\" is reserved" },
        .{ .attrs = "{\"glob\":\"x\"}", .msg = "attr key \"glob\" is reserved" },
    };
    for (cases) |case| {
        const json = try std.fmt.allocPrint(a, "{{\"protocol\":2,\"packages\":[{{\"dir\":\"a\",\"targets\":[{{\"rule\":\"lib\",\"name\":\"a\",\"attrs\":{s}}}]}}]}}", .{case.attrs});
        try testing.expectError(error.InvalidResolverOutput, parseResolveResponse(a, "r", json, scope, &diag));
        const want = try std.fmt.allocPrint(a, "resolver \"r\" broke protocol 2: {s}", .{case.msg});
        try testing.expectEqualStrings(want, diag.get().?);
    }
}

test "rewrite reports srcs changes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const r = try rewrite(arena.allocator(), "p", "lib \"a\" {\n    srcs \"old.txt\" {\n        glob \"*.lua\" \"*.ts\"\n    }\n}\n", &.{
        .{ .rule = "lib", .name = "a", .globs = &.{"src/**/*.ts"}, .files = &.{ "a.ts", "package.json", "src/b.ts" } },
    }, null);
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    for (r.changes) |ch| try out.writer.print("{f}\n", .{ch});
    try testing.expectEqualStrings(
        \\//p:a: - src old.txt
        \\//p:a: - glob *.lua
        \\//p:a: + src package.json
        \\//p:a: + glob src/**/*.ts
        \\
    , out.written());
}

test "rewrite honours a glob's excludes and adds new patterns beside, not inside, it" {
    const src =
        \\ts_library "a" {
        \\    srcs {
        \\        glob "**/*.ts" {
        \\            exclude "dist/**"
        \\        }
        \\        glob "gone/*.ts" {
        \\            exclude "gone/x.ts"
        \\        }
        \\    }
        \\}
        \\
    ;
    _ = try expectRewrite("p", src, &.{.{ .rule = "ts_library", .name = "a", .globs = &.{"dist/**/*.ts"}, .files = &.{ "dist/b.ts", "index.ts" } }},
        \\ts_library "a" {
        \\    srcs {
        \\        glob "**/*.ts" {
        \\            exclude "dist/**"
        \\        }
        \\        glob "dist/**/*.ts"
        \\    }
        \\}
        \\
    );
}

test "rewrite reports each change" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const r = try rewrite(arena.allocator(), "p", "lib \"a\" { deps \":old\" }\n", &.{
        .{ .rule = "lib", .name = "a", .deps = &.{"//q:new"} },
        .{ .rule = "lib", .name = "b" },
    }, null);
    try testing.expectEqualStrings("lib \"a\" { deps \"//q:new\" }\n\nlib \"b\"\n", r.source);
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    for (r.changes) |ch| try out.writer.print("{f}\n", .{ch});
    try testing.expectEqualStrings("//p:a: - dep //p:old\n//p:a: + dep //q:new\n//p:b: + lib target\n", out.written());
}

test "rewrite leaves an opted-out package and a (keep) target alone" {
    const opted = "package {\n    sync #false\n}\nlib \"a\" { deps \":x\" }\n";
    const r = try expectRewrite("p", opted, &.{ .{ .rule = "lib", .name = "a" }, .{ .rule = "lib", .name = "b" } }, opted);
    try testing.expect(r.opted_out);
    const kept = "(keep)lib \"a\" { deps \":x\" }\n";
    _ = try expectRewrite("p", kept, &.{.{ .rule = "lib", .name = "a", .deps = &.{"//p:y"} }}, kept);
}

test "rewrite rejects a rule kind that differs, a bad sync marker and an unparsable file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag = Diagnostic.init(testing.allocator);
    defer diag.deinit();
    const want = [_]Desired{.{ .rule = "ts_library", .name = "a" }};
    try testing.expectError(error.SyncConflict, rewrite(a, "p", "genrule \"a\"\n", &want, &diag));
    try testing.expectEqualStrings("//p:a is a genrule target but resolvers derive a ts_library; rename one or mark it (keep)", diag.get().?);
    try testing.expectError(error.InvalidBuildFile, rewrite(a, "p", "package { sync \"no\" }\n", &want, &diag));
    try testing.expectError(error.InvalidBuildFile, rewrite(a, "p", "lib \"a\" {\n", &want, &diag));
    try testing.expectError(error.InvalidBuildFile, rewrite(a, "p", "ts_library \"a\" { deps (kep)\":x\" }\n", &want, &diag));
    try testing.expectEqualStrings("p/BUILD.kdl: target \"a\" has the annotation (kep); sync knows only (keep)", diag.get().?);
    try testing.expectError(error.InvalidBuildFile, rewrite(a, "p", "(kepp)other \"b\"\n", &want, &diag));
    const misplaced = [_][]const u8{
        "ts_library (keep)\"a\"\n",
        "ts_library \"a\" { (keep)deps \":x\" }\n",
        "ts_library \"a\" { deps { (kep)select { default \":x\" } } }\n",
    };
    for (misplaced) |src| try testing.expectError(error.InvalidBuildFile, rewrite(a, "p", src, &want, &diag));
}

test "rewrite edits every deps node of a target and drops the ones left empty" {
    const src =
        \\lib "a" {
        \\    deps ":stale" {
        \\        select {
        \\            os="linux" ":linux"
        \\        }
        \\    }
        \\    deps ":gone"
        \\    deps ":b" ":old"
        \\}
        \\
    ;
    _ = try expectRewrite("p", src, &.{.{ .rule = "lib", .name = "a", .deps = &.{ "//p:b", "//p:c" } }},
        \\lib "a" {
        \\    deps {
        \\        select {
        \\            os="linux" ":linux"
        \\        }
        \\    }
        \\    deps ":b" ":c"
        \\}
        \\
    );
    _ = try expectRewrite("p", "lib \"a\" {\n    deps \":x\"\n    deps \":y\"\n}\n", &.{.{ .rule = "lib", .name = "a", .deps = &.{"//p:z"} }}, "lib \"a\" {\n    deps \":z\"\n}\n");
}

test "rewrite keeps comments inside an otherwise empty block" {
    _ = try expectRewrite("p", "lib \"a\" {\n    // why\n}\nlib \"b\" { /* why */ }\n", &.{
        .{ .rule = "lib", .name = "a", .deps = &.{"//q:q"} },
        .{ .rule = "lib", .name = "b", .deps = &.{"//q:q"} },
    }, "lib \"a\" {\n    // why\n    deps \"//q:q\"\n}\nlib \"b\" { /* why */ deps \"//q:q\" }\n");
}

test "plan maps imports through provides, skips unknown imports and self deps, and sorts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const resolved = [_]Resolved{
        .{ .resolver = "r", .dir = "libs/b", .rule = "lib", .name = "b", .provides = &.{"@x/b"}, .deps = &.{
            .{ .import = "@x/a" },
            .{ .import = "left-pad" },
            .{ .import = "@x/b" },
            .{ .target = .{ .dir = "", .name = "root" } },
            .{ .import = "@x/a" },
        } },
        .{ .resolver = "r", .dir = "libs/a", .rule = "lib", .name = "a", .provides = &.{"@x/a"} },
        .{ .resolver = "r", .dir = "libs/b", .rule = "test", .name = "t", .deps = &.{.{ .import = "@x/b" }} },
    };
    const pkgs = try plan(arena.allocator(), &resolved, null);
    try testing.expectEqual(2, pkgs.len);
    try testing.expectEqualStrings("libs/a", pkgs[0].dir);
    try testing.expectEqualStrings("libs/b", pkgs[1].dir);
    try testing.expectEqualStrings("b", pkgs[1].targets[0].name);
    try testing.expectEqualStrings("t", pkgs[1].targets[1].name);
    const deps = pkgs[1].targets[0].deps;
    try testing.expectEqual(2, deps.len);
    try testing.expectEqualStrings("//:root", deps[0]);
    try testing.expectEqualStrings("//libs/a:a", deps[1]);
    try testing.expectEqualStrings("//libs/b:b", pkgs[1].targets[1].deps[0]);
}

test "plan rejects one target from two resolvers and one key from two targets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diag = Diagnostic.init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.SyncConflict, plan(arena.allocator(), &.{
        .{ .resolver = "r1", .dir = "a", .rule = "lib", .name = "a" },
        .{ .resolver = "r2", .dir = "a", .rule = "lib", .name = "a" },
    }, &diag));
    try testing.expectEqualStrings("resolvers \"r1\" and \"r2\" both return //a:a", diag.get().?);
    try testing.expectError(error.SyncConflict, plan(arena.allocator(), &.{
        .{ .resolver = "r", .dir = "a", .rule = "lib", .name = "a", .provides = &.{"k"} },
        .{ .resolver = "r", .dir = "b", .rule = "lib", .name = "b", .provides = &.{"k"} },
    }, &diag));
}

test "a package dir is in scope when an include pattern covers it or names a file directly in it" {
    const scope: Scope = .{ .include = &.{ "apps/**", "package.json", "tools/bun.lock" }, .exclude = &.{ "apps/vendor/**", "tools/bun.lock" } };
    try testing.expect(scope.coversPackage("apps/web"));
    try testing.expect(scope.coversPackage(""));
    try testing.expect(!scope.coversPackage("apps/vendor/x"));
    try testing.expect(!scope.coversPackage("tools"));
    try testing.expect(!scope.coversPackage("libs"));
    try testing.expect(!scope.covers(""));
}

test "parseResolveResponse checks the protocol, the scope and the resolver's error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag = Diagnostic.init(testing.allocator);
    defer diag.deinit();
    const scope: Scope = .{ .include = &.{"libs/**"}, .exclude = &.{"libs/vendor/**"} };

    const ok = try parseResolveResponse(a, "r", "{\"protocol\":2,\"packages\":[{\"dir\":\"libs/a\",\"targets\":[{\"rule\":\"lib\",\"name\":\"a\",\"srcs\":[\"a.ts\"],\"deps\":[{\"import\":\"k\"},{\"dir\":\"libs/b\",\"name\":\"b\"}]}]}]}", scope, &diag);
    try testing.expectEqual(1, ok.len);
    try testing.expectEqualStrings("a.ts", ok[0].srcs[0]);
    try testing.expectEqualStrings("k", ok[0].deps[0].import);
    try testing.expectEqualStrings("libs/b", ok[0].deps[1].target.dir);

    try testing.expectError(error.ResolverFailed, parseResolveResponse(a, "r", "{\"error\":\"cannot parse a.ts\"}", scope, &diag));
    try testing.expectEqualStrings("resolver \"r\" failed: cannot parse a.ts", diag.get().?);

    const cases = [_]struct { json: []const u8, msg: []const u8 }{
        .{ .json = "{\"protocol\":1,\"packages\":[]}", .msg = "response protocol is not 2" },
        .{ .json = "{\"protocol\":2,\"packages\":[{\"dir\":\"libs/vendor/x\",\"targets\":[]}]}", .msg = "package dir \"libs/vendor/x\" is outside the resolver's include/exclude" },
        .{ .json = "{\"protocol\":2,\"packages\":[{\"dir\":\"libs/../x\",\"targets\":[]}]}", .msg = "package dir \"libs/../x\" is not a normalized workspace-relative path" },
        .{ .json = "{\"protocol\":2,\"packages\":[{\"dir\":\"libs/a\",\"targets\":[{\"rule\":\"a b\",\"name\":\"a\"}]}]}", .msg = "rule \"a b\" is not a bare KDL identifier" },
        .{ .json = "not json", .msg = "response is not valid JSON" },
    };
    for (cases) |case| {
        try testing.expectError(error.InvalidResolverOutput, parseResolveResponse(a, "r", case.json, scope, &diag));
        const want = try std.fmt.allocPrint(a, "resolver \"r\" broke protocol 2: {s}", .{case.msg});
        try testing.expectEqualStrings(want, diag.get().?);
    }
}

test "the resolve request carries each file's path and contents, the skip set and the options" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const json = try resolveRequestJson(arena.allocator(), .{
        .files = &.{.{ .path = "a/x.ts", .contents = "import \"b\";\n" }},
        .skips = &.{.{ .rule = "fixture_test", .in = &.{ "**", "a/**" } }},
        .options = &.{ .{ .name = "mode", .value = .{ .string = "fast" } }, .{ .name = "on", .value = .{ .bool = true } }, .{ .name = "dirs", .value = .{ .strings = &.{ "a", "b" } } } },
    });
    try testing.expectEqualStrings("{\"protocol\":2,\"request\":\"resolve\",\"files\":[{\"path\":\"a/x.ts\",\"contents\":\"import \\\"b\\\";\\n\"}],\"skip\":[{\"rule\":\"fixture_test\",\"in\":[\"**\",\"a/**\"]}],\"options\":{\"mode\":\"fast\",\"on\":true,\"dirs\":[\"a\",\"b\"]}}", json);
}

test "a request lists the plugin's stores only when it has some" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stores: []const StoreInfo = &.{
        .{ .name = "tf_live", .lockfile = "infra/live/.terraform.lock.hcl", .lockfiles = &.{"infra/live/.terraform.lock.hcl"} },
        .{ .name = "tf_dns", .lockfile = "infra/dns/.terraform.lock.hcl", .lockfiles = &.{ "infra/dns/.terraform.lock.hcl", "infra/dns/extra.lock.hcl" } },
    };
    try testing.expectEqualStrings("{\"protocol\":2,\"request\":\"declare\"}", try declareRequestJson(a, &.{}));
    try testing.expectEqualStrings(
        "{\"protocol\":2,\"request\":\"declare\",\"stores\":[{\"name\":\"tf_live\",\"lockfile\":\"infra/live/.terraform.lock.hcl\",\"lockfiles\":[\"infra/live/.terraform.lock.hcl\"]},{\"name\":\"tf_dns\",\"lockfile\":\"infra/dns/.terraform.lock.hcl\",\"lockfiles\":[\"infra/dns/.terraform.lock.hcl\",\"infra/dns/extra.lock.hcl\"]}]}",
        try declareRequestJson(a, stores),
    );
    try testing.expectEqualStrings(
        "{\"protocol\":2,\"request\":\"resolve\",\"files\":[],\"stores\":[{\"name\":\"tf_live\",\"lockfile\":\"infra/live/.terraform.lock.hcl\",\"lockfiles\":[\"infra/live/.terraform.lock.hcl\"]},{\"name\":\"tf_dns\",\"lockfile\":\"infra/dns/.terraform.lock.hcl\",\"lockfiles\":[\"infra/dns/.terraform.lock.hcl\",\"infra/dns/extra.lock.hcl\"]}],\"skip\":[],\"options\":{}}",
        try resolveRequestJson(a, .{ .files = &.{}, .stores = stores }),
    );
}

test "rewrite refuses to create a target the plugin may only maintain, and maintains an existing one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag = Diagnostic.init(testing.allocator);
    defer diag.deinit();
    const want: []const Desired = &.{.{ .rule = "bun_test", .name = "test", .deps = &.{"//q:q"}, .existing_only = "ts" }};
    try testing.expectError(error.InvalidResolverOutput, rewrite(a, "p", "lib \"a\"\n", want, &diag));
    try testing.expectEqualStrings("plugin \"ts\" returned //p:test, a bun_test target p/BUILD.kdl lacks; the plugin declares that it only maintains existing bun_test targets", diag.get().?);
    const kept = try rewrite(a, "p", "bun_test \"test\"\n", want, &diag);
    try testing.expectEqualStrings("bun_test \"test\" {\n    deps \"//q:q\"\n}\n", kept.source);
}
