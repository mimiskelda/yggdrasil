const std = @import("std");
const Allocator = std.mem.Allocator;

pub const declaration = "declared_providers";

pub const test_info = "TestInfo";

pub const Marker = enum {
    all_packages,
    workspace,

    pub fn provider(self: Marker) []const u8 {
        return switch (self) {
            .all_packages => "AllPackagesInfo",
            .workspace => "WorkspaceInfo",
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

pub const ParseError = error{ MissingDeclaration, InvalidDeclaration, OutOfMemory };

pub fn parse(a: Allocator, source: []const u8) ParseError![]const []const u8 {
    const head = declaration ++ " =";
    var at: usize = undefined;
    if (std.mem.startsWith(u8, source, head)) {
        at = head.len;
    } else {
        at = (std.mem.indexOf(u8, source, "\n" ++ head) orelse return error.MissingDeclaration) + 1 + head.len;
    }
    while (at < source.len and std.mem.indexOfScalar(u8, " \t\r\n", source[at]) != null) at += 1;
    if (at == source.len or source[at] != '[') return error.InvalidDeclaration;
    const start = at + 1;
    var names: std.ArrayList([]const u8) = .empty;
    var i = start;
    var want_name = true;
    while (i < source.len) {
        switch (source[i]) {
            ' ', '\t', '\r', '\n' => i += 1,
            ',' => {
                if (want_name) return error.InvalidDeclaration;
                want_name = true;
                i += 1;
            },
            ']' => return names.items,
            '"' => {
                if (!want_name) return error.InvalidDeclaration;
                const end = std.mem.indexOfAnyPos(u8, source, i + 1, "\"\\\n") orelse return error.InvalidDeclaration;
                if (source[end] != '"' or end == i + 1) return error.InvalidDeclaration;
                try names.append(a, source[i + 1 .. end]);
                want_name = false;
                i = end + 1;
            },
            else => return error.InvalidDeclaration,
        }
    }
    return error.InvalidDeclaration;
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

test "parse reads the declaration wherever it starts a line, in one or several lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const expectNames = struct {
        fn f(want: []const []const u8, got: []const []const u8) !void {
            try std.testing.expectEqual(want.len, got.len);
            for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
        }
    }.f;
    try expectNames(&.{ "DefaultInfo", "TestInfo" }, try parse(a, "app [rule, declared_providers] {}\n\n## Doc.\ndeclared_providers = [\"DefaultInfo\", \"TestInfo\"]\n\nrule = |x| x\n"));
    try expectNames(&.{"DefaultInfo"}, try parse(a, "declared_providers = [\"DefaultInfo\"]"));
    try expectNames(&.{}, try parse(a, "x\ndeclared_providers = []\n"));
    try expectNames(&.{ "A", "B" }, try parse(a, "x\ndeclared_providers = [\n\t\"A\",\n\t\"B\",\n]\n"));
    try std.testing.expectError(error.MissingDeclaration, parse(a, "rule = |x| {\n\tdeclared_providers = [\"A\"]\n}\n"));
    try std.testing.expectError(error.MissingDeclaration, parse(a, "my_declared_providers = [\"A\"]\n"));
    for ([_][]const u8{
        "declared_providers = Target.names",
        "declared_providers = [Target.test_info]",
        "declared_providers = [\"A\" \"B\"]",
        "declared_providers = [\"A\",, \"B\"]",
        "declared_providers = [\"esc\\\"aped\"]",
        "declared_providers = [\"\"]",
        "declared_providers = [\"A\"",
    }) |source| try std.testing.expectError(error.InvalidDeclaration, parse(a, source));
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

test "parse accepts any Roc whitespace between = and the list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "declared_providers =\t[\"A\"]\n",
        "x\ndeclared_providers =\n\t[\"A\"]\n",
        "x\ndeclared_providers =\r\n\t[\"A\"]\n",
    }) |source| {
        const names = try parse(a, source);
        try std.testing.expectEqual(@as(usize, 1), names.len);
        try std.testing.expectEqualStrings("A", names[0]);
    }
}
