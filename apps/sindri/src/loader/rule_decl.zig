const std = @import("std");
const Allocator = std.mem.Allocator;
const zig_decl = @import("zig_decl.zig");

pub const declaration = "declared_providers";

pub const test_info = "TestInfo";

pub const Marker = enum {
    all_packages,
    workspace,
    store,

    pub fn provider(self: Marker) []const u8 {
        return switch (self) {
            .all_packages => "AllPackagesInfo",
            .workspace => "WorkspaceInfo",
            .store => "StoreInfo",
        };
    }
};

pub const Behaviour = enum {
    @"test",
    check,
    fix,
    publish,
    serve,

    pub fn provider(self: Behaviour) []const u8 {
        return switch (self) {
            .@"test" => test_info,
            .check => "CheckInfo",
            .fix => "FixInfo",
            .publish => "PublishInfo",
            .serve => "ServeInfo",
        };
    }

    pub fn fromProvider(name: []const u8) ?Behaviour {
        for (std.enums.values(Behaviour)) |b| if (std.mem.eql(u8, name, b.provider())) return b;
        return null;
    }

    pub fn namedOnly(self: Behaviour) bool {
        return self == .publish or self == .serve;
    }
};

pub const BehaviourConflict = struct { first: Behaviour, second: Behaviour };

pub fn behaviourOf(names: []const []const u8, conflict: *BehaviourConflict) error{SeveralBehaviours}!?Behaviour {
    var found: ?Behaviour = null;
    for (names) |n| {
        const b = Behaviour.fromProvider(n) orelse continue;
        if (found) |f| {
            if (f == b) continue;
            conflict.* = .{ .first = f, .second = b };
            return error.SeveralBehaviours;
        }
        found = b;
    }
    return found;
}

pub const ParseError = zig_decl.Error;

pub const zig_declaration = "pub const " ++ declaration;

pub fn parse(a: Allocator, source: []const u8) ParseError![]const []const u8 {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const tree = try zig_decl.parseTree(scratch.allocator(), source);
    return zig_decl.stringList(a, &tree, try zig_decl.publicConst(&tree, declaration));
}

pub fn declares(names: []const []const u8, provider: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, provider)) return true;
    return false;
}

pub fn declaresAny(names: []const []const u8, providers: []const []const u8) bool {
    for (providers) |p| if (declares(names, p)) return true;
    return false;
}

pub fn firstDifference(comptime P: type, declared: []const []const u8, result: []const P) ?struct { name: []const u8, declared: bool } {
    for (result) |p| if (!declares(declared, p.name)) return .{ .name = p.name, .declared = false };
    outer: for (declared) |n| {
        for (result) |p| if (std.mem.eql(u8, p.name, n)) continue :outer;
        return .{ .name = n, .declared = true };
    }
    return null;
}

test "behaviourOf finds the one built-in behaviour and rejects a second" {
    var conflict: BehaviourConflict = undefined;
    try std.testing.expectEqual(@as(?Behaviour, null), try behaviourOf(&.{ "DefaultInfo", "ExecutableInfo" }, &conflict));
    try std.testing.expectEqual(@as(?Behaviour, .publish), try behaviourOf(&.{ "DefaultInfo", "PublishInfo", "NpmPackageInfo" }, &conflict));
    try std.testing.expectEqual(@as(?Behaviour, .@"test"), try behaviourOf(&.{ "TestInfo", "ExecutableInfo", "TestInfo" }, &conflict));
    try std.testing.expectError(error.SeveralBehaviours, behaviourOf(&.{ "CheckInfo", "DefaultInfo", "FixInfo" }, &conflict));
    try std.testing.expectEqual(BehaviourConflict{ .first = .check, .second = .fix }, conflict);
    try std.testing.expect(Behaviour.serve.namedOnly() and !Behaviour.check.namedOnly());
}

const Named = struct { name: []const u8 };

test "firstDifference names an undeclared result provider, then a missing declared one" {
    try std.testing.expect(firstDifference(Named, &.{ "DefaultInfo", "TestInfo" }, &.{ .{ .name = "TestInfo" }, .{ .name = "DefaultInfo" } }) == null);
    const undeclared = firstDifference(Named, &.{"DefaultInfo"}, &.{ .{ .name = "DefaultInfo" }, .{ .name = "TestInfo" } }).?;
    try std.testing.expectEqualStrings("TestInfo", undeclared.name);
    try std.testing.expect(!undeclared.declared);
    const missing = firstDifference(Named, &.{ "DefaultInfo", "ExecutableInfo" }, &.{.{ .name = "DefaultInfo" }}).?;
    try std.testing.expectEqualStrings("ExecutableInfo", missing.name);
    try std.testing.expect(missing.declared);
}

test "parse reads the top-level declaration in any form Zig accepts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const expectNames = struct {
        fn f(want: []const []const u8, got: []const []const u8) !void {
            try std.testing.expectEqual(want.len, got.len);
            for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
        }
    }.f;
    try expectNames(&.{"DefaultInfo"}, try parse(a, "const std = @import(\"std\");\n\npub const declared_providers = .{\"DefaultInfo\"};\n\npub fn rule() void {}\n"));
    try expectNames(&.{ "A", "B" }, try parse(a, "pub const declared_providers = .{\n    \"A\",\n    \"B\",\n};\n"));
    try expectNames(&.{ "A", "B" }, try parse(a, "const x = 1;\npub const declared_providers =\n    .{ \"A\", \"B\" } ;\n"));
    try expectNames(&.{}, try parse(a, "pub const declared_providers = .{};\n"));
    try expectNames(&.{"DefaultInfo"}, try parse(a, "pub const declared_providers: []const []const u8 = &.{\"DefaultInfo\"};\n"));
    try expectNames(&.{ "A", "B" }, try parse(a, "pub const declared_providers = [_][]const u8{ \"A\", \"B\" };\n"));
    try expectNames(&.{ "A", "B" }, try parse(a, "pub const declared_providers = .{\n    \"A\", // first\n    // \"C\",\n    \"B\",\n};\n"));
    try expectNames(&.{"esc\"aped"}, try parse(a, "  pub const declared_providers = .{\"esc\\\"aped\"};\n"));
    try expectNames(&.{"A"}, try parse(a, "const s =\n    \\\\pub const declared_providers = .{\"B\"};\n;\npub const declared_providers = .{\"A\"};\n"));
    try expectNames(&.{"A"}, try parse(a, "pub const declared_providers = .{\"A\"};\npub fn rule() void {\n    const x = ;\n}\n"));
    try expectNames(&.{"A"}, try parse(a, "pub const declared_providers = .{\"A\"};\n{\"actions\":[]}"));
    try std.testing.expectError(error.MissingDeclaration, parse(a, "pub fn rule() void {\n    const declared_providers = .{\"A\"};\n    _ = declared_providers;\n}\n"));
    try std.testing.expectError(error.MissingDeclaration, parse(a, "const declared_providers = .{\"A\"};\n"));
    try std.testing.expectError(error.MissingDeclaration, parse(a, "pub var declared_providers = .{\"A\"};\n"));
    try std.testing.expectError(error.MissingDeclaration, parse(a, "pub const declared_providers_x = .{\"A\"};\n"));
    try std.testing.expectError(error.MissingDeclaration, parse(a, "// pub const declared_providers = .{\"A\"};\n"));
    for ([_][]const u8{
        "declared_providers = [\"A\"]\n",
        "pub const declared_providers = names;",
        "pub const declared_providers = .{names.a};",
        "pub const declared_providers = .{ .a = \"A\" };",
        "pub const declared_providers = .{\"A\" ++ \"B\"};",
        "pub const declared_providers = .{\"\"};",
        "pub const declared_providers = .{\"bad \\q escape\"};",
        "pub const declared_providers = .{\"A\"};\npub const declared_providers = .{\"B\"};\n",
        "pub const declared_providers = .{\"A\" \"B\"};",
        "pub const declared_providers = .{\"A\"",
        "pub const declared_providers: []const []const u8 = undefined;",
    }) |source| try std.testing.expectError(error.InvalidDeclaration, parse(a, source));
}
