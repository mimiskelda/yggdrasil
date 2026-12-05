const std = @import("std");
const Allocator = std.mem.Allocator;

pub const retired_tags = [_]struct { tag: []const u8, hint: []const u8 }{
    .{ .tag = "manual", .hint = "wildcards skip publish and serve targets by their rule's PublishInfo or ServeInfo declaration" },
    .{ .tag = "all-packages", .hint = "a rule declares AllPackagesInfo instead" },
    .{ .tag = "ci", .hint = "`sindri test` and `sindri check` select tests and checks by TestInfo and CheckInfo" },
};

pub fn retiredHint(tag: []const u8) ?[]const u8 {
    const key = tag[0 .. std.mem.indexOfScalar(u8, tag, '=') orelse tag.len];
    for (retired_tags) |r| if (std.mem.eql(u8, r.tag, key)) return r.hint;
    return null;
}

pub const TagError = error{ InvalidTag, UndeclaredTag };
pub const TemplateError = error{InvalidTemplate};
pub const ResolveError = TagError || TemplateError || Allocator.Error;
pub const FilterError = error{InvalidTagFilter} || Allocator.Error;

const max_template_segments = 64;

pub fn isTagChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or switch (c) {
        '_', '-', '.', '/', ':' => true,
        else => false,
    };
}

pub fn isValidName(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!isTagChar(c)) return false;
    }
    return true;
}

pub const ParsedTag = struct {
    key: []const u8,
    value: ?[]const u8 = null,
};

pub fn parseTag(tag: []const u8) error{InvalidTag}!ParsedTag {
    const eq = std.mem.indexOfScalar(u8, tag, '=') orelse {
        if (!isValidName(tag)) return error.InvalidTag;
        return .{ .key = tag };
    };
    const key = tag[0..eq];
    const value = tag[eq + 1 ..];
    if (!isValidName(key) or !isValidName(value)) return error.InvalidTag;
    return .{ .key = key, .value = value };
}

pub const KeyDecl = struct {
    key: []const u8,
    values: []const []const u8 = &.{},

    pub fn allows(self: KeyDecl, value: []const u8) bool {
        if (self.values.len == 0) return true;
        return containsStr(self.values, value);
    }
};

pub const Vocabulary = struct {
    declared: bool = false,
    plain: []const []const u8 = &.{},
    keys: []const KeyDecl = &.{},
    derive: []const []const u8 = &.{},

    pub fn findKey(self: *const Vocabulary, key: []const u8) ?KeyDecl {
        for (self.keys) |k| {
            if (std.mem.eql(u8, k.key, key)) return k;
        }
        return null;
    }

    pub fn hasPlain(self: *const Vocabulary, name: []const u8) bool {
        return containsStr(self.plain, name);
    }

    pub fn validateTag(self: *const Vocabulary, tag: []const u8) TagError!void {
        const parsed = try parseTag(tag);
        const value = parsed.value orelse {
            if (!self.declared or !self.hasPlain(parsed.key)) return error.UndeclaredTag;
            return;
        };
        if (!self.declared) return error.UndeclaredTag;
        const decl = self.findKey(parsed.key) orelse return error.UndeclaredTag;
        if (!decl.allows(value)) return error.UndeclaredTag;
    }

    pub fn firstInvalidTag(self: *const Vocabulary, tags: []const []const u8) ?[]const u8 {
        for (tags) |t| {
            self.validateTag(t) catch return t;
        }
        return null;
    }

    pub fn checkDerive(self: *const Vocabulary, culprit: ?*[]const u8) (TemplateError || error{UndeclaredTag})!void {
        for (self.derive) |tpl| {
            validateTemplate(tpl) catch |err| {
                if (culprit) |c| c.* = tpl;
                return err;
            };
            var it = std.mem.splitScalar(u8, tpl, '/');
            while (it.next()) |seg| {
                const name = placeholderName(seg) orelse continue;
                if (self.findKey(name) == null) {
                    if (culprit) |c| c.* = name;
                    return error.UndeclaredTag;
                }
            }
        }
    }
};

fn containsStr(list: []const []const u8, s: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, s)) return true;
    }
    return false;
}

fn placeholderName(seg: []const u8) ?[]const u8 {
    if (seg.len < 2 or seg[0] != '{' or seg[seg.len - 1] != '}') return null;
    return seg[1 .. seg.len - 1];
}

pub fn validateTemplate(template: []const u8) TemplateError!void {
    if (template.len == 0) return error.InvalidTemplate;
    var names: [max_template_segments][]const u8 = undefined;
    var name_count: usize = 0;
    var seg_count: usize = 0;
    var it = std.mem.splitScalar(u8, template, '/');
    while (it.next()) |seg| {
        seg_count += 1;
        if (seg_count > max_template_segments) return error.InvalidTemplate;
        if (seg.len == 0) return error.InvalidTemplate;
        if (placeholderName(seg)) |name| {
            if (!isValidName(name)) return error.InvalidTemplate;
            if (containsStr(names[0..name_count], name)) return error.InvalidTemplate;
            names[name_count] = name;
            name_count += 1;
        } else if (std.mem.indexOfAny(u8, seg, "{}") != null) {
            return error.InvalidTemplate;
        }
    }
}

fn templateMatches(template: []const u8, package_path: []const u8) bool {
    var t_it = std.mem.splitScalar(u8, template, '/');
    var p_it = std.mem.splitScalar(u8, package_path, '/');
    while (t_it.next()) |tseg| {
        const pseg = p_it.next() orelse return false;
        if (pseg.len == 0) return false;
        if (placeholderName(tseg) == null and !std.mem.eql(u8, tseg, pseg)) return false;
    }
    return true;
}

pub fn deriveTags(
    allocator: Allocator,
    templates: []const []const u8,
    package_path: []const u8,
) (TemplateError || Allocator.Error)![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |t| allocator.free(t);
        out.deinit(allocator);
    }
    for (templates) |tpl| {
        try validateTemplate(tpl);
        if (!templateMatches(tpl, package_path)) continue;
        var t_it = std.mem.splitScalar(u8, tpl, '/');
        var p_it = std.mem.splitScalar(u8, package_path, '/');
        while (t_it.next()) |tseg| {
            const pseg = p_it.next().?;
            const name = placeholderName(tseg) orelse continue;
            const tag = try std.fmt.allocPrint(allocator, "{s}={s}", .{ name, pseg });
            out.append(allocator, tag) catch |err| {
                allocator.free(tag);
                return err;
            };
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn resolveTags(
    allocator: Allocator,
    vocab: *const Vocabulary,
    package_path: []const u8,
    raw_tags: []const []const u8,
) ResolveError![]const []const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (all.items) |t| allocator.free(t);
        all.deinit(allocator);
    }

    const derived = try deriveTags(allocator, vocab.derive, package_path);
    defer allocator.free(derived);
    all.appendSlice(allocator, derived) catch |err| {
        for (derived) |t| allocator.free(t);
        return err;
    };

    for (raw_tags) |raw| {
        const copy = try allocator.dupe(u8, raw);
        all.append(allocator, copy) catch |err| {
            allocator.free(copy);
            return err;
        };
    }

    for (all.items) |t| try vocab.validateTag(t);

    std.mem.sort([]const u8, all.items, {}, lessThanStr);
    var write: usize = 0;
    for (all.items) |t| {
        if (write > 0 and std.mem.eql(u8, all.items[write - 1], t)) {
            allocator.free(t);
            continue;
        }
        all.items[write] = t;
        write += 1;
    }
    all.shrinkRetainingCapacity(write);
    return all.toOwnedSlice(allocator);
}

fn lessThanStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

pub const Term = struct {
    key: []const u8,
    value: ?[]const u8 = null,

    pub fn matchesTag(self: Term, tag: []const u8) bool {
        if (!std.mem.startsWith(u8, tag, self.key)) return false;
        const rest = tag[self.key.len..];
        const value = self.value orelse return rest.len == 0 or rest[0] == '=';
        return rest.len == value.len + 1 and rest[0] == '=' and std.mem.eql(u8, rest[1..], value);
    }
};

pub const Clause = struct {
    negate: bool = false,
    alternatives: []const Term,

    pub fn matches(self: Clause, tags: []const []const u8) bool {
        return self.anyMatch(tags) != self.negate;
    }

    fn anyMatch(self: Clause, tags: []const []const u8) bool {
        for (self.alternatives) |alt| {
            for (tags) |tag| {
                if (alt.matchesTag(tag)) return true;
            }
        }
        return false;
    }
};

pub const Filter = struct {
    clauses: []const Clause = &.{},

    pub fn matches(self: Filter, tags: []const []const u8) bool {
        for (self.clauses) |clause| {
            if (!clause.matches(tags)) return false;
        }
        return true;
    }

    pub fn deinit(self: Filter, allocator: Allocator) void {
        for (self.clauses) |c| allocator.free(c.alternatives);
        allocator.free(self.clauses);
    }
};

pub fn parseFilterInto(
    allocator: Allocator,
    clauses: *std.ArrayList(Clause),
    raw: []const u8,
) FilterError!void {
    const ws = " \t";
    var clause_it = std.mem.splitScalar(u8, raw, ',');
    while (clause_it.next()) |clause_raw| {
        var text = std.mem.trim(u8, clause_raw, ws);
        var negate = false;
        if (text.len > 0 and text[0] == '!') {
            negate = true;
            text = text[1..];
        }
        if (text.len == 0) return error.InvalidTagFilter;

        var alts: std.ArrayList(Term) = .empty;
        errdefer alts.deinit(allocator);
        var current_key: ?[]const u8 = null;
        var alt_it = std.mem.splitScalar(u8, text, '|');
        while (alt_it.next()) |alt_raw| {
            const alt = std.mem.trim(u8, alt_raw, ws);
            const parsed = parseTag(alt) catch return error.InvalidTagFilter;
            if (parsed.value != null) {
                current_key = parsed.key;
                try alts.append(allocator, .{ .key = parsed.key, .value = parsed.value });
            } else if (current_key) |key| {
                try alts.append(allocator, .{ .key = key, .value = parsed.key });
            } else {
                try alts.append(allocator, .{ .key = parsed.key });
            }
        }
        const owned = try alts.toOwnedSlice(allocator);
        clauses.append(allocator, .{ .negate = negate, .alternatives = owned }) catch |err| {
            allocator.free(owned);
            return err;
        };
    }
}

pub fn parseFilter(allocator: Allocator, raws: []const []const u8) FilterError!Filter {
    var clauses: std.ArrayList(Clause) = .empty;
    errdefer {
        for (clauses.items) |c| allocator.free(c.alternatives);
        clauses.deinit(allocator);
    }
    for (raws) |raw| try parseFilterInto(allocator, &clauses, raw);
    return .{ .clauses = try clauses.toOwnedSlice(allocator) };
}

fn termDeclared(term: Term, vocab: *const Vocabulary) bool {
    const value = term.value orelse {
        return vocab.declared and (vocab.hasPlain(term.key) or vocab.findKey(term.key) != null);
    };
    if (!vocab.declared) return false;
    const decl = vocab.findKey(term.key) orelse return false;
    return decl.allows(value);
}

pub fn firstUndeclaredTerm(filter: Filter, vocab: *const Vocabulary) ?Term {
    for (filter.clauses) |clause| {
        for (clause.alternatives) |term| {
            if (!termDeclared(term, vocab)) return term;
        }
    }
    return null;
}

pub fn validateFilter(filter: Filter, vocab: *const Vocabulary) error{UndeclaredTag}!void {
    if (firstUndeclaredTerm(filter, vocab) != null) return error.UndeclaredTag;
}

const testing = std.testing;

const test_vocab: Vocabulary = .{
    .declared = true,
    .plain = &.{ "slow", "flaky" },
    .keys = &.{
        .{ .key = "owner" },
        .{ .key = "env", .values = &.{ "dev", "staging", "prod" } },
        .{ .key = "project" },
        .{ .key = "region" },
    },
    .derive = &.{"stacks/projects/{project}/aws/{env}/{region}"},
};

test "retiredHint names the replacement of a retired tag" {
    try testing.expect(retiredHint("manual") != null);
    try testing.expect(retiredHint("ci=always") != null);
    try testing.expect(retiredHint("all-packages") != null);
    try testing.expect(retiredHint("env=prod") == null);
    try testing.expect(retiredHint("manually") == null);
}

test "parseTag enforces the strict tag syntax" {
    const plain = try parseTag("team/core:v1.2_x-y");
    try testing.expectEqualStrings("team/core:v1.2_x-y", plain.key);
    try testing.expect(plain.value == null);

    const kv = try parseTag("env=prod");
    try testing.expectEqualStrings("env", kv.key);
    try testing.expectEqualStrings("prod", kv.value.?);

    const bad = [_][]const u8{ "", "=", "env=", "=prod", "a=b=c", "has space", "a,b", "a|b", "!a", "tab\t", "{x}", "\"q\"" };
    for (bad) |t| try testing.expectError(error.InvalidTag, parseTag(t));
}

test "validateTag accepts declared tags and rejects undeclared ones" {
    try test_vocab.validateTag("slow");
    try test_vocab.validateTag("owner=anyone");
    try test_vocab.validateTag("env=prod");

    try testing.expectError(error.UndeclaredTag, test_vocab.validateTag("slwo"));
    try testing.expectError(error.UndeclaredTag, test_vocab.validateTag("env=qa"));
    try testing.expectError(error.UndeclaredTag, test_vocab.validateTag("team=x"));
    try testing.expectError(error.UndeclaredTag, test_vocab.validateTag("env"));
    try testing.expectError(error.UndeclaredTag, test_vocab.validateTag("slow=yes"));
    try testing.expectError(error.InvalidTag, test_vocab.validateTag("env=prod,dev"));

    try testing.expectEqualStrings("env=qa", test_vocab.firstInvalidTag(&.{ "slow", "env=qa", "bogus" }).?);
    try testing.expect(test_vocab.firstInvalidTag(&.{ "slow", "env=dev" }) == null);
}

test "without a declared vocabulary no tag is valid" {
    const none: Vocabulary = .{};
    try testing.expectError(error.UndeclaredTag, none.validateTag("manual"));
    try testing.expectError(error.UndeclaredTag, none.validateTag("slow"));
    try testing.expectError(error.UndeclaredTag, none.validateTag("env=prod"));
}

test "validateTemplate rejects malformed templates" {
    try validateTemplate("stacks/projects/{project}/aws/{env}/{region}");
    try validateTemplate("apps");
    const bad = [_][]const u8{ "", "/stacks/{a}", "stacks/{a}/", "stacks//{a}", "stacks/{}", "stacks/{a b}", "stacks/x{a}", "stacks/{a}x", "stacks/{a}/{a}", "stacks/{a=b}", "stacks/}" };
    for (bad) |t| try testing.expectError(error.InvalidTemplate, validateTemplate(t));
}

test "deriveTags captures segments with prefix semantics" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const templates = &[_][]const u8{ "stacks/projects/{project}/aws/{env}/{region}", "apps/{app}" };

    const deep = try deriveTags(a, templates, "stacks/projects/ledger/aws/prod/us-east-1/vpc");
    try testing.expectEqual(@as(usize, 3), deep.len);
    try testing.expectEqualStrings("project=ledger", deep[0]);
    try testing.expectEqualStrings("env=prod", deep[1]);
    try testing.expectEqualStrings("region=us-east-1", deep[2]);

    const app = try deriveTags(a, templates, "apps/sindri");
    try testing.expectEqual(@as(usize, 1), app.len);
    try testing.expectEqualStrings("app=sindri", app[0]);

    try testing.expectEqual(@as(usize, 0), (try deriveTags(a, templates, "stacks/projects/ledger/aws")).len);
    try testing.expectEqual(@as(usize, 0), (try deriveTags(a, templates, "stacks/projects/ledger/gcp/prod/eu")).len);
    try testing.expectEqual(@as(usize, 0), (try deriveTags(a, templates, "")).len);
    try testing.expectError(error.InvalidTemplate, deriveTags(a, &.{"apps/{}"}, "apps/x"));
}

test "resolveTags unions, validates, sorts and dedupes derived and raw tags" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const resolved = try resolveTags(a, &test_vocab, "stacks/projects/ledger/aws/prod/eu-west-1", &.{ "slow", "env=prod", "flaky", "slow" });
    const expected = [_][]const u8{ "env=prod", "flaky", "project=ledger", "region=eu-west-1", "slow" };
    try testing.expectEqual(expected.len, resolved.len);
    for (expected, resolved) |e, r| try testing.expectEqualStrings(e, r);

    try testing.expectError(error.UndeclaredTag, resolveTags(a, &test_vocab, "stacks/projects/ledger/aws/qa/eu", &.{}));
    try testing.expectError(error.UndeclaredTag, resolveTags(a, &test_vocab, "apps/x", &.{"nope"}));
    try testing.expectError(error.InvalidTag, resolveTags(a, &test_vocab, "apps/x", &.{"bad tag"}));
}

test "resolveTags does not leak with a non-arena allocator" {
    const resolved = try resolveTags(testing.allocator, &test_vocab, "stacks/projects/p/aws/dev/r", &.{ "flaky", "project=p" });
    defer {
        for (resolved) |t| testing.allocator.free(t);
        testing.allocator.free(resolved);
    }
    try testing.expectEqual(@as(usize, 4), resolved.len);
    try testing.expectError(error.UndeclaredTag, resolveTags(testing.allocator, &test_vocab, "stacks/projects/p/aws/qa/r", &.{"flaky"}));
}

fn expectFilter(raws: []const []const u8, tags: []const []const u8, expected: bool) !void {
    const filter = try parseFilter(testing.allocator, raws);
    defer filter.deinit(testing.allocator);
    try testing.expectEqual(expected, filter.matches(tags));
}

test "filter AND, OR, negation and key semantics" {
    const prod_slow = &[_][]const u8{ "env=prod", "slow" };
    const dev = &[_][]const u8{"env=dev"};
    const plain_env = &[_][]const u8{"env"};
    const none = &[_][]const u8{};

    try expectFilter(&.{}, none, true);

    try expectFilter(&.{"env"}, prod_slow, true);
    try expectFilter(&.{"env"}, plain_env, true);
    try expectFilter(&.{"env"}, none, false);
    try expectFilter(&.{"en"}, prod_slow, false);
    try expectFilter(&.{"env"}, &.{"environment=x"}, false);

    try expectFilter(&.{"env=prod"}, prod_slow, true);
    try expectFilter(&.{"env=prod"}, dev, false);
    try expectFilter(&.{"env=pro"}, prod_slow, false);
    try expectFilter(&.{"env=prod"}, plain_env, false);

    try expectFilter(&.{"env=staging|prod"}, prod_slow, true);
    try expectFilter(&.{"env=staging|prod"}, dev, false);
    try expectFilter(&.{"env=staging|slow"}, prod_slow, false);
    try expectFilter(&.{"slow|flaky"}, prod_slow, true);
    try expectFilter(&.{"flaky|env=dev"}, dev, true);

    try expectFilter(&.{"env=prod,slow"}, prod_slow, true);
    try expectFilter(&.{"env=prod,flaky"}, prod_slow, false);
    try expectFilter(&.{ "env=prod", "flaky" }, prod_slow, false);
    try expectFilter(&.{ "env=prod", " slow " }, prod_slow, true);

    try expectFilter(&.{"!slow"}, prod_slow, false);
    try expectFilter(&.{"!slow"}, dev, true);
    try expectFilter(&.{"!env=prod|dev"}, dev, false);
    try expectFilter(&.{"env,!flaky"}, dev, true);
    try expectFilter(&.{"env,!flaky"}, &.{ "env=dev", "flaky" }, false);
}

test "filter parsing rejects malformed syntax" {
    const bad = [_][]const u8{ "", ",", "slow,", "!", "!!slow", "a||b", "|a", "env=", "=prod", "a=b=c", "a b", "env=pro d" };
    for (bad) |raw| {
        try testing.expectError(error.InvalidTagFilter, parseFilter(testing.allocator, &.{raw}));
    }
}

test "validateFilter rejects undeclared tags, keys and values" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try validateFilter(try parseFilter(a, &.{ "slow|flaky,!env=dev", "env=prod|dev", "owner", "region" }), &test_vocab);

    const typo = try parseFilter(a, &.{"slow,env=prod|qa"});
    try testing.expectError(error.UndeclaredTag, validateFilter(typo, &test_vocab));
    const culprit = firstUndeclaredTerm(typo, &test_vocab).?;
    try testing.expectEqualStrings("env", culprit.key);
    try testing.expectEqualStrings("qa", culprit.value.?);

    try testing.expectError(error.UndeclaredTag, validateFilter(try parseFilter(a, &.{"slwo"}), &test_vocab));
    try testing.expectError(error.UndeclaredTag, validateFilter(try parseFilter(a, &.{"team=core"}), &test_vocab));
    try testing.expectError(error.UndeclaredTag, validateFilter(try parseFilter(a, &.{"slow=yes"}), &test_vocab));

    const undeclared: Vocabulary = .{};
    try testing.expectError(error.UndeclaredTag, validateFilter(try parseFilter(a, &.{"!manual"}), &undeclared));
    try testing.expectError(error.UndeclaredTag, validateFilter(try parseFilter(a, &.{"slow"}), &undeclared));
}

test "checkDerive requires placeholders to be declared keys" {
    try test_vocab.checkDerive(null);

    var culprit: []const u8 = "";
    const missing: Vocabulary = .{ .declared = true, .keys = &.{.{ .key = "env" }}, .derive = &.{"stacks/{env}/{region}"} };
    try testing.expectError(error.UndeclaredTag, missing.checkDerive(&culprit));
    try testing.expectEqualStrings("region", culprit);

    const malformed: Vocabulary = .{ .declared = true, .derive = &.{"stacks/{"} };
    try testing.expectError(error.InvalidTemplate, malformed.checkDerive(&culprit));
    try testing.expectEqualStrings("stacks/{", culprit);
}
