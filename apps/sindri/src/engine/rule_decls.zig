const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const rule_decl = @import("../loader/rule_decl.zig");
const rule_protocol = @import("../loader/rule_protocol.zig");
const diagnostic = @import("diagnostic.zig");
const rules_source = @import("rules_source.zig");
const Diagnostic = diagnostic.Diagnostic;

pub const Cache = struct {
    arena: std.heap.ArenaAllocator,
    rules_dir_abs: []const u8,
    rules_dir_shown: []const u8,
    origin: []const u8 = "rules_dir from WORKSPACE.kdl",
    overlay: ?rules_source.Overlay = null,
    protocol: ?u32 = null,
    map: std.StringHashMapUnmanaged(Loaded) = .empty,
    reads: usize = 0,

    pub fn open(io: Io, gpa: Allocator, workspace_root: []const u8, rules_dir: []const u8, diag: ?*Diagnostic) !Cache {
        var cache = try init(gpa, workspace_root, rules_dir);
        errdefer cache.deinit();
        try cache.checkRules(io, rule_protocol.supported, diag);
        return cache;
    }

    fn init(gpa: Allocator, workspace_root: []const u8, rules_dir: []const u8) Allocator.Error!Cache {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        return .{
            .rules_dir_abs = try Io.Dir.path.resolve(a, &.{ workspace_root, rules_dir }),
            .rules_dir_shown = try a.dupe(u8, rules_dir),
            .arena = arena,
        };
    }

    pub fn openRoot(io: Io, gpa: Allocator, workspace_root: []const u8, root: rules_source.Root, diag: ?*Diagnostic) !Cache {
        var cache = try init(gpa, workspace_root, root.dir);
        errdefer cache.deinit();
        cache.origin = root.origin;
        cache.overlay = root.overlay;
        try cache.checkRules(io, rule_protocol.supported, diag);
        return cache;
    }

    pub fn deinit(self: *Cache) void {
        self.arena.deinit();
        self.* = undefined;
    }

    fn checkRules(self: *Cache, io: Io, speaks: rule_protocol.Range, diag: ?*Diagnostic) !void {
        try rules_source.checkNoRocRules(io, self.arena.allocator(), self.rules_dir_abs, self.rules_dir_shown, self.origin, diag);
        try self.checkProtocol(io, speaks, diag);
    }

    fn hasFile(self: *Cache, io: Io, rel: []const u8) bool {
        var dir = Io.Dir.openDirAbsolute(io, self.rules_dir_abs, .{}) catch return false;
        defer dir.close(io);
        dir.access(io, rel, .{}) catch return false;
        return true;
    }

    fn checkProtocol(self: *Cache, io: Io, speaks: rule_protocol.Range, diag: ?*Diagnostic) !void {
        const shown = self.rules_dir_shown;
        const file = rule_protocol.source_path;
        const decl_line = rule_protocol.declaration_line;
        const a = self.arena.allocator();
        const path = try Io.Dir.path.join(a, &.{ self.rules_dir_abs, file });
        const source = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                if (self.hasFile(io, rule_protocol.roc_platform_path)) {
                    rules_source.reportRocPlatform(diag, shown, self.origin, file, rule_protocol.roc_platform_path);
                    return error.RocRules;
                }
                diagnostic.report(diag, "rules at {s} declare no rule protocol: {s}/{s} not found; this Sindri speaks rule protocol {f}: update the rules pin (or rules_dir) to rules for protocol {d}", .{ shown, shown, file, speaks, speaks.max });
                return error.MissingRuleProtocol;
            },
            else => return err,
        };
        defer a.free(source);
        const version = rule_protocol.parse(source) catch |err| switch (err) {
            error.MissingDeclaration => {
                diagnostic.report(diag, "rules at {s} declare no rule protocol: {s}/{s} has no line {s}; this Sindri speaks rule protocol {f}: update the rules pin (or rules_dir) to rules for protocol {d}", .{ shown, shown, file, decl_line, speaks, speaks.max });
                return error.MissingRuleProtocol;
            },
            error.InvalidDeclaration => {
                diagnostic.report(diag, "{s}/{s} must declare the rule protocol on exactly one line as {s}", .{ shown, file, decl_line });
                return error.InvalidRuleProtocol;
            },
        };
        self.protocol = version;
        if (speaks.contains(version)) return;
        if (version > speaks.max) {
            diagnostic.report(diag, "rules at {s} speak rule protocol {d}; this Sindri speaks {f}: update Sindri, or pin rules for protocol {d}", .{ shown, version, speaks, speaks.max });
        } else {
            diagnostic.report(diag, "rules at {s} speak rule protocol {d}; this Sindri speaks {f}: update the rules pin (or rules_dir) to rules for protocol {d}", .{ shown, version, speaks, speaks.max });
        }
        return error.UnsupportedRuleProtocol;
    }

    pub const Decl = struct {
        names: []const []const u8,
        behaviour: ?rule_decl.Behaviour,
    };

    const Loaded = union(enum) {
        decl: Decl,
        missing,
        invalid,
        conflict: rule_decl.BehaviourConflict,
    };

    pub fn get(self: *Cache, io: Io, rule: []const u8, label: []const u8, diag: ?*Diagnostic) ![]const []const u8 {
        return (try self.decl(io, rule, label, diag)).names;
    }

    fn shownDir(self: *const Cache, rule: []const u8) []const u8 {
        if (self.overlay) |o| if (o.has(rule)) return o.dir;
        return self.rules_dir_shown;
    }

    pub fn decl(self: *Cache, io: Io, rule: []const u8, label: []const u8, diag: ?*Diagnostic) !Decl {
        switch (try self.load(io, rule)) {
            .decl => |d| return d,
            .missing => {
                diagnostic.report(diag, "no rule '{s}' for target {s}: {s}/{s}.zig not found ({s})", .{ rule, label, self.rules_dir_shown, rule, self.origin });
                return error.UnknownRule;
            },
            .invalid => {
                diagnostic.report(
                    diag,
                    "rule '{s}' ({s}/{s}.zig) must declare its providers at the start of a line as a tuple of string literals: `" ++ rule_decl.zig_declaration ++ " = .{{\"DefaultInfo\", ...}};`",
                    .{ rule, self.shownDir(rule), rule },
                );
                return error.InvalidRuleDeclaration;
            },
            .conflict => |c| {
                diagnostic.report(
                    diag,
                    "rule '{s}' ({s}/{s}.zig) declares two built-in behaviours, {s} and {s}; a rule has at most one (TestInfo, CheckInfo, FixInfo, PublishInfo or ServeInfo)",
                    .{ rule, self.shownDir(rule), rule, c.first.provider(), c.second.provider() },
                );
                return error.InvalidRuleDeclaration;
            },
        }
    }

    pub fn behaviourOrNull(self: *Cache, io: Io, rule: []const u8) !?rule_decl.Behaviour {
        return switch (try self.load(io, rule)) {
            .decl => |d| d.behaviour,
            else => null,
        };
    }

    pub fn declaresMarker(self: *Cache, io: Io, rule: []const u8, marker: rule_decl.Marker) !bool {
        return switch (try self.load(io, rule)) {
            .decl => |d| rule_decl.declares(d.names, marker.provider()),
            else => false,
        };
    }

    fn load(self: *Cache, io: Io, rule: []const u8) !Loaded {
        if (self.map.get(rule)) |l| return l;
        const a = self.arena.allocator();
        const loaded = try self.read(io, rule);
        try self.map.put(a, try a.dupe(u8, rule), loaded);
        return loaded;
    }

    fn read(self: *Cache, io: Io, rule: []const u8) !Loaded {
        const a = self.arena.allocator();
        const dir = if (self.overlay) |o| (if (o.has(rule)) o.dir_abs else self.rules_dir_abs) else self.rules_dir_abs;
        const path = try std.fmt.allocPrint(a, "{s}/{s}.zig", .{ dir, rule });
        self.reads += 1;
        const source = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 * 1024 * 1024)) catch |err| {
            if (err == error.FileNotFound) return .missing;
            return err;
        };
        const names = rule_decl.parse(a, source) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.MissingDeclaration, error.InvalidDeclaration => return .invalid,
        };
        var conflict: rule_decl.BehaviourConflict = undefined;
        const behaviour = rule_decl.behaviourOf(names, &conflict) catch return .{ .conflict = conflict };
        return .{ .decl = .{ .names = names, .behaviour = behaviour } };
    }
};

fn zigDecl(comptime providers: []const u8) []const u8 {
    return "pub const declared_providers = .{" ++ providers ++ "};\n";
}

test "Cache reads each rule source once and reports a missing or malformed declaration" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "rules");
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/t.zig", .data = "const sr = @import(\"sindri_rule\");\n\npub const declared_providers = .{\n    \"DefaultInfo\",\n    \"TestInfo\",\n};\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/bad.zig", .data = "declared_providers = [\"DefaultInfo\"]\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cache = try Cache.init(gpa, root, "rules");
    defer cache.deinit();
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expect(rule_decl.declares(try cache.get(io, "t", "//a:x", &diag), rule_decl.test_info));
    try std.testing.expect(rule_decl.declares(try cache.get(io, "t", "//a:y", &diag), "DefaultInfo"));
    try std.testing.expectEqual(@as(usize, 1), cache.reads);
    try std.testing.expectError(error.InvalidRuleDeclaration, cache.get(io, "bad", "//a:z", &diag));
    try std.testing.expectEqualStrings("rule 'bad' (rules/bad.zig) must declare its providers at the start of a line as a tuple of string literals: `pub const declared_providers = .{\"DefaultInfo\", ...};`", diag.get().?);
    try std.testing.expectError(error.UnknownRule, cache.get(io, "nope", "//a:w", &diag));
    try std.testing.expectEqualStrings("no rule 'nope' for target //a:w: rules/nope.zig not found (rules_dir from WORKSPACE.kdl)", diag.get().?);
}

test "Cache knows each rule's built-in behaviour and rejects a declaration with two" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "rules");
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/pub.zig", .data = zigDecl("\"DefaultInfo\", \"PublishInfo\"") });
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/lib.zig", .data = zigDecl("\"DefaultInfo\"") });
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/lint.zig", .data = zigDecl("\"DefaultInfo\", \"CheckInfo\", \"WorkspaceInfo\", \"AllPackagesInfo\"") });
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/both.zig", .data = zigDecl("\"DefaultInfo\", \"CheckInfo\", \"FixInfo\"") });
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/bad.zig", .data = "pub fn rule() void {}\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cache = try Cache.init(gpa, root, "rules");
    defer cache.deinit();
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectEqual(@as(?rule_decl.Behaviour, .publish), (try cache.decl(io, "pub", "//a:p", &diag)).behaviour);
    try std.testing.expectEqual(@as(?rule_decl.Behaviour, .publish), try cache.behaviourOrNull(io, "pub"));
    try std.testing.expectEqual(@as(?rule_decl.Behaviour, null), try cache.behaviourOrNull(io, "lib"));
    for ([_][]const u8{ "both", "bad", "nope" }) |rule| try std.testing.expectEqual(@as(?rule_decl.Behaviour, null), try cache.behaviourOrNull(io, rule));
    try std.testing.expectEqual(@as(?rule_decl.Behaviour, .check), try cache.behaviourOrNull(io, "lint"));
    try std.testing.expect(try cache.declaresMarker(io, "lint", .workspace) and try cache.declaresMarker(io, "lint", .all_packages));
    try std.testing.expect(!try cache.declaresMarker(io, "lib", .workspace) and !try cache.declaresMarker(io, "nope", .all_packages));
    try std.testing.expectError(error.InvalidRuleDeclaration, cache.get(io, "both", "//a:b", &diag));
    try std.testing.expectEqualStrings("rule 'both' (rules/both.zig) declares two built-in behaviours, CheckInfo and FixInfo; a rule has at most one (TestInfo, CheckInfo, FixInfo, PublishInfo or ServeInfo)", diag.get().?);
    try std.testing.expectEqual(@as(usize, 6), cache.reads);
}

fn openWith(io: Io, gpa: Allocator, tmp: *std.testing.TmpDir, files: []const [2][]const u8, diag: *Diagnostic) !Cache {
    try tmp.dir.createDirPath(io, "rules");
    for (files) |f| {
        if (Io.Dir.path.dirname(f[0])) |d| try tmp.dir.createDirPath(io, d);
        try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    return Cache.open(io, gpa, root, "rules", diag);
}

fn openWithProtocol(io: Io, gpa: Allocator, tmp: *std.testing.TmpDir, protocol: ?[]const u8, diag: *Diagnostic) !Cache {
    if (protocol) |data| return openWith(io, gpa, tmp, &.{.{ "rules/sindri-rule/src/protocol.zig", data }}, diag);
    return openWith(io, gpa, tmp, &.{}, diag);
}

test "open accepts rules that declare a protocol this Sindri speaks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    var cache = try openWithProtocol(io, gpa, &tmp, "const std = @import(\"std\");\n\npub const protocol_version = 4;\n", &diag);
    defer cache.deinit();
    try std.testing.expect(diag.get() == null);
    try std.testing.expectEqual(@as(?u32, 4), cache.protocol);
    try std.testing.expectEqual(@as(usize, 0), cache.reads);
}

test "open rejects rules that declare another protocol, naming both versions and the side to update" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.UnsupportedRuleProtocol, openWithProtocol(io, gpa, &tmp, "pub const protocol_version = 5;\n", &diag));
    try std.testing.expectEqualStrings("rules at rules speak rule protocol 5; this Sindri speaks 4: update Sindri, or pin rules for protocol 4", diag.get().?);
    try std.testing.expectError(error.UnsupportedRuleProtocol, openWithProtocol(io, gpa, &tmp, "pub const protocol_version = 3;\n", &diag));
    try std.testing.expectEqualStrings("rules at rules speak rule protocol 3; this Sindri speaks 4: update the rules pin (or rules_dir) to rules for protocol 4", diag.get().?);
}

test "checkProtocol accepts every version of a range and names the range when it refuses" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "rules/sindri-rule/src");
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cache = try Cache.init(gpa, root, "rules");
    defer cache.deinit();
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    const speaks: rule_protocol.Range = .{ .min = 2, .max = 3 };
    for ([_][]const u8{ "pub const protocol_version = 2;\n", "pub const protocol_version = 3;\n" }) |data| {
        try tmp.dir.writeFile(io, .{ .sub_path = "rules/sindri-rule/src/protocol.zig", .data = data });
        try cache.checkProtocol(io, speaks, &diag);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/sindri-rule/src/protocol.zig", .data = "pub const protocol_version = 4;\n" });
    try std.testing.expectError(error.UnsupportedRuleProtocol, cache.checkProtocol(io, speaks, &diag));
    try std.testing.expectEqualStrings("rules at rules speak rule protocol 4; this Sindri speaks 2 to 3: update Sindri, or pin rules for protocol 3", diag.get().?);
}

test "open fails naming the file when the rules declare no protocol or a malformed one" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try std.testing.expectError(error.MissingRuleProtocol, openWithProtocol(io, gpa, &tmp, null, &diag));
        try std.testing.expectEqualStrings("rules at rules declare no rule protocol: rules/sindri-rule/src/protocol.zig not found; this Sindri speaks rule protocol 4: update the rules pin (or rules_dir) to rules for protocol 4", diag.get().?);
    }
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try std.testing.expectError(error.MissingRuleProtocol, openWithProtocol(io, gpa, &tmp, "const std = @import(\"std\");\n", &diag));
        try std.testing.expectEqualStrings("rules at rules declare no rule protocol: rules/sindri-rule/src/protocol.zig has no line `pub const protocol_version = <integer>;`; this Sindri speaks rule protocol 4: update the rules pin (or rules_dir) to rules for protocol 4", diag.get().?);
    }
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try std.testing.expectError(error.InvalidRuleProtocol, openWithProtocol(io, gpa, &tmp, "pub const protocol_version = 4\n", &diag));
        try std.testing.expectEqualStrings("rules/sindri-rule/src/protocol.zig must declare the rule protocol on exactly one line as `pub const protocol_version = <integer>;`", diag.get().?);
    }
}

test "open refuses rules with a Roc rule before reading their protocol, naming the first Roc file and the fix" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.RocRules, openWith(io, gpa, &tmp, &.{
        .{ "rules/genrule.zig", zigDecl("\"DefaultInfo\"") },
        .{ "rules/zig_test.roc", "app [rule] {}\n" },
        .{ "rules/bun_build.roc", "app [rule] {}\n" },
        .{ "rules/platform/Rule.roc", "Rule :: [].{\n\tprotocol_version = 3\n}\n" },
        .{ "rules/sindri-rule/src/protocol.zig", "pub const protocol_version = 9;\n" },
    }, &diag));
    try std.testing.expectEqualStrings("rules at rules (rules_dir from WORKSPACE.kdl) contain a Roc rule, rules/bun_build.roc; this Sindri runs Zig rules only (bun_build.zig): update the rules pin to a build-rules release without Roc rules (build-rules 7.0.0 or later; `sindri pin rules <url>`), or port the rule to Zig", diag.get().?);
}

test "open names the Roc platform of rules that have no Zig protocol but a platform/Rule.roc" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.RocRules, openWith(io, gpa, &tmp, &.{
        .{ "rules/platform/Rule.roc", "Rule :: [].{\n\tprotocol_version = 4\n}\n" },
    }, &diag));
    try std.testing.expectEqualStrings("rules at rules (rules_dir from WORKSPACE.kdl) are Roc rules: they declare their rule protocol in rules/platform/Rule.roc, not rules/sindri-rule/src/protocol.zig; this Sindri runs Zig rules only: update the rules pin to a build-rules release without Roc rules (build-rules 7.0.0 or later; `sindri pin rules <url>`)", diag.get().?);
}

test "Cache reads an overlay rule's declaration instead of the base rule's" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "rules");
    try tmp.dir.createDirPath(io, "overlay");
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/t.zig", .data = zigDecl("\"DefaultInfo\"") });
    try tmp.dir.writeFile(io, .{ .sub_path = "overlay/t.zig", .data = zigDecl("\"DefaultInfo\", \"TestInfo\"") });
    try tmp.dir.writeFile(io, .{ .sub_path = "overlay/added.zig", .data = zigDecl("\"DefaultInfo\", \"CheckInfo\"") });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const overlay_abs = try Io.Dir.path.join(gpa, &.{ root, "overlay" });
    defer gpa.free(overlay_abs);
    var cache = try Cache.init(gpa, root, "rules");
    defer cache.deinit();
    cache.overlay = .{ .dir = "overlay", .dir_abs = overlay_abs, .rules = &.{ "added", "t" }, .modules = &.{}, .overrides = &.{"t"} };
    try std.testing.expectEqual(@as(?rule_decl.Behaviour, .@"test"), try cache.behaviourOrNull(io, "t"));
    try std.testing.expectEqual(@as(?rule_decl.Behaviour, .check), try cache.behaviourOrNull(io, "added"));
}
