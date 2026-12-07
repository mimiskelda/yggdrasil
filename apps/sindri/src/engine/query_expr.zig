const std = @import("std");
const Allocator = std.mem.Allocator;
const qg = @import("query_graph.zig");
const tags_mod = @import("../loader/target_tags.zig");
const glob_match = @import("../loader/glob_match.zig");
const build_file = @import("../loader/build_file.zig");
const rule_decl = @import("../loader/rule_decl.zig");

pub const SetOp = enum { @"union", intersect, except };

pub const Expr = union(enum) {
    pattern: []const u8,
    deps: struct { x: *const Expr, depth: ?u32 },
    rdeps: struct { universe: *const Expr, x: *const Expr, depth: ?u32 },
    somepath: struct { from: *const Expr, to: *const Expr },
    allpaths: struct { from: *const Expr, to: *const Expr },
    owner: []const []const u8,
    kind: struct { rules: []const []const u8, x: *const Expr },
    provides: struct { providers: []const []const u8, x: *const Expr },
    tags: struct { filter: []const u8, x: *const Expr },
    attr: struct { name: []const u8, pattern: []const u8, x: *const Expr },
    affected: ?[]const u8,
    set_op: struct { op: SetOp, lhs: *const Expr, rhs: *const Expr },
};

pub const ParseError = error{ InvalidQuery, OutOfMemory };

pub const Failure = struct {
    pos: usize = 0,
    message: []const u8 = "",
};

pub fn isExpression(args: []const []const u8) bool {
    for (args) |arg| {
        if (operatorOf(arg) != null) return true;
        for (arg) |c| if (c == '(' or c == ')' or std.ascii.isWhitespace(c)) return true;
    }
    return false;
}

fn operatorOf(word: []const u8) ?SetOp {
    const table = [_]struct { []const u8, SetOp }{
        .{ "+", .@"union" },  .{ "union", .@"union" },
        .{ "^", .intersect }, .{ "intersect", .intersect },
        .{ "-", .except },    .{ "except", .except },
    };
    for (table) |e| if (std.mem.eql(u8, word, e[0])) return e[1];
    return null;
}

const Token = struct {
    kind: enum { lparen, rparen, comma, word, end },
    text: []const u8 = "",
    quoted: bool = false,
    pos: usize,
};

fn tokenize(a: Allocator, src: []const u8, failure: *Failure) ParseError![]const Token {
    var out: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    while (i < src.len) {
        const c = src[i];
        if (std.ascii.isWhitespace(c)) {
            i += 1;
        } else if (c == '(' or c == ')' or c == ',') {
            try out.append(a, .{ .kind = switch (c) {
                '(' => .lparen,
                ')' => .rparen,
                else => .comma,
            }, .pos = i });
            i += 1;
        } else if (c == '"' or c == '\'') {
            const end = std.mem.indexOfScalarPos(u8, src, i + 1, c) orelse {
                failure.* = .{ .pos = i, .message = "unterminated quoted string" };
                return error.InvalidQuery;
            };
            try out.append(a, .{ .kind = .word, .text = src[i + 1 .. end], .quoted = true, .pos = i });
            i = end + 1;
        } else {
            const start = i;
            while (i < src.len and !std.ascii.isWhitespace(src[i]) and src[i] != '(' and src[i] != ')' and src[i] != ',') i += 1;
            try out.append(a, .{ .kind = .word, .text = src[start..i], .pos = start });
        }
    }
    try out.append(a, .{ .kind = .end, .pos = src.len });
    return out.items;
}

const Parser = struct {
    a: Allocator,
    tokens: []const Token,
    i: usize = 0,
    failure: *Failure,

    fn peek(self: *Parser) Token {
        return self.tokens[self.i];
    }

    fn fail(self: *Parser, pos: usize, comptime fmt: []const u8, args: anytype) ParseError {
        self.failure.* = .{ .pos = pos, .message = try std.fmt.allocPrint(self.a, fmt, args) };
        return error.InvalidQuery;
    }

    fn new(self: *Parser, e: Expr) ParseError!*const Expr {
        const p = try self.a.create(Expr);
        p.* = e;
        return p;
    }

    fn expr(self: *Parser) ParseError!*const Expr {
        var lhs = try self.term();
        while (true) {
            const t = self.peek();
            if (t.kind != .word) break;
            if (!t.quoted) if (operatorOf(t.text)) |op| {
                self.i += 1;
                lhs = try self.new(.{ .set_op = .{ .op = op, .lhs = lhs, .rhs = try self.term() } });
                continue;
            };
            if (!t.quoted and t.text.len > 1 and t.text[0] == '-') {
                if (t.text[1] == '-') return self.fail(t.pos, "exclusion '{s}' has nothing to subtract from; write '//... {s}' for everything but it", .{ t.text[1..], t.text[1..] });
                self.i += 1;
                const rhs = try self.new(.{ .pattern = t.text[1..] });
                lhs = try self.new(.{ .set_op = .{ .op = .except, .lhs = lhs, .rhs = rhs } });
                continue;
            }
            return self.fail(t.pos, "expected an operator (+, ^, -, union, intersect, except) before '{s}'", .{t.text});
        }
        return lhs;
    }

    fn term(self: *Parser) ParseError!*const Expr {
        const t = self.peek();
        switch (t.kind) {
            .lparen => {
                self.i += 1;
                const e = try self.expr();
                try self.expect(.rparen, "')'");
                return e;
            },
            .word => {
                self.i += 1;
                if (!t.quoted and self.peek().kind == .lparen) {
                    self.i += 1;
                    const e = try self.call(t);
                    try self.expect(.rparen, "')'");
                    return e;
                }
                if (!t.quoted and operatorOf(t.text) != null) return self.fail(t.pos, "expected a pattern or function, found operator '{s}'", .{t.text});
                if (t.text.len > 1 and t.text[0] == '-') return self.fail(t.pos, "exclusion '{s}' has nothing to subtract from; write '//... {s}' for everything but it", .{ t.text, t.text });
                return self.new(.{ .pattern = t.text });
            },
            .end => return self.fail(t.pos, "unexpected end of query", .{}),
            else => return self.fail(t.pos, "expected a pattern or function", .{}),
        }
    }

    fn expect(self: *Parser, kind: @FieldType(Token, "kind"), what: []const u8) ParseError!void {
        const t = self.peek();
        if (t.kind != kind) return self.fail(t.pos, "expected {s}", .{what});
        self.i += 1;
    }

    fn comma(self: *Parser) ParseError!void {
        try self.expect(.comma, "','");
    }

    fn optionalComma(self: *Parser) bool {
        if (self.peek().kind != .comma) return false;
        self.i += 1;
        return true;
    }

    fn word(self: *Parser, what: []const u8) ParseError![]const u8 {
        const t = self.peek();
        if (t.kind != .word) return self.fail(t.pos, "expected {s}", .{what});
        self.i += 1;
        return t.text;
    }

    fn depth(self: *Parser) ParseError!?u32 {
        if (!self.optionalComma()) return null;
        const t = self.peek();
        const w = try self.word("a depth");
        return std.fmt.parseInt(u32, w, 10) catch self.fail(t.pos, "depth '{s}' is not a non-negative integer", .{w});
    }

    fn call(self: *Parser, name: Token) ParseError!*const Expr {
        const f = name.text;
        if (std.mem.eql(u8, f, "deps")) {
            const x = try self.expr();
            return self.new(.{ .deps = .{ .x = x, .depth = try self.depth() } });
        } else if (std.mem.eql(u8, f, "rdeps")) {
            const u = try self.expr();
            try self.comma();
            const x = try self.expr();
            return self.new(.{ .rdeps = .{ .universe = u, .x = x, .depth = try self.depth() } });
        } else if (std.mem.eql(u8, f, "somepath") or std.mem.eql(u8, f, "allpaths")) {
            const from = try self.expr();
            try self.comma();
            const to = try self.expr();
            return self.new(if (f[0] == 's') .{ .somepath = .{ .from = from, .to = to } } else .{ .allpaths = .{ .from = from, .to = to } });
        } else if (std.mem.eql(u8, f, "owner")) {
            var files: std.ArrayList([]const u8) = .empty;
            try files.append(self.a, try self.word("a file path"));
            while (self.optionalComma()) try files.append(self.a, try self.word("a file path"));
            return self.new(.{ .owner = files.items });
        } else if (std.mem.eql(u8, f, "kind")) {
            const rules = try self.a.alloc([]const u8, 1);
            rules[0] = try self.word("a rule name or glob");
            try self.comma();
            return self.new(.{ .kind = .{ .rules = rules, .x = try self.expr() } });
        } else if (std.mem.eql(u8, f, "provides")) {
            const providers = try self.a.alloc([]const u8, 1);
            providers[0] = try self.word("a provider name");
            try self.comma();
            return self.new(.{ .provides = .{ .providers = providers, .x = try self.expr() } });
        } else if (std.mem.eql(u8, f, "tags")) {
            const filter = try self.word("a tag filter (quote it when it has commas)");
            try self.comma();
            return self.new(.{ .tags = .{ .filter = filter, .x = try self.expr() } });
        } else if (std.mem.eql(u8, f, "attr")) {
            const attr_name = try self.word("an attribute name");
            try self.comma();
            const pattern = try self.word("a value glob");
            try self.comma();
            return self.new(.{ .attr = .{ .name = attr_name, .pattern = pattern, .x = try self.expr() } });
        } else if (std.mem.eql(u8, f, "affected")) {
            if (self.peek().kind == .rparen) return self.new(.{ .affected = null });
            return self.new(.{ .affected = try self.word("a git ref") });
        }
        return self.fail(name.pos, "unknown function '{s}' (deps, rdeps, somepath, allpaths, owner, kind, provides, tags, attr, affected)", .{f});
    }
};

pub fn parse(a: Allocator, src: []const u8, failure: *Failure) ParseError!*const Expr {
    var p: Parser = .{ .a = a, .tokens = try tokenize(a, src, failure), .failure = failure };
    const e = try p.expr();
    const t = p.peek();
    if (t.kind != .end) return p.fail(t.pos, "unexpected '{s}'", .{if (t.kind == .rparen) ")" else if (t.kind == .comma) "," else t.text});
    return e;
}

pub const Needs = struct {
    patterns: std.ArrayList([]const u8) = .empty,
    affected: std.ArrayList(?[]const u8) = .empty,
    owner_files: std.ArrayList([]const u8) = .empty,
    tag_filters: std.ArrayList([]const u8) = .empty,
    graph: bool = false,
    providers: bool = false,
    provider_names: std.ArrayList([]const u8) = .empty,
};

pub fn collect(a: Allocator, e: *const Expr, needs: *Needs) Allocator.Error!void {
    switch (e.*) {
        .pattern => |p| try needs.patterns.append(a, p),
        .deps => |d| {
            needs.graph = true;
            try collect(a, d.x, needs);
        },
        .rdeps => |d| {
            needs.graph = true;
            try collect(a, d.universe, needs);
            try collect(a, d.x, needs);
        },
        .somepath => |d| {
            needs.graph = true;
            try collect(a, d.from, needs);
            try collect(a, d.to, needs);
        },
        .allpaths => |d| {
            needs.graph = true;
            try collect(a, d.from, needs);
            try collect(a, d.to, needs);
        },
        .owner => |files| {
            needs.graph = true;
            try needs.owner_files.appendSlice(a, files);
        },
        .kind => |k| {
            needs.graph = true;
            try collect(a, k.x, needs);
        },
        .provides => |p| {
            needs.graph = true;
            needs.providers = true;
            try needs.provider_names.appendSlice(a, p.providers);
            try collect(a, p.x, needs);
        },
        .tags => |t| {
            needs.graph = true;
            try needs.tag_filters.append(a, t.filter);
            try collect(a, t.x, needs);
        },
        .attr => |t| {
            needs.graph = true;
            try collect(a, t.x, needs);
        },
        .affected => |ref| try needs.affected.append(a, ref),
        .set_op => |s| {
            try collect(a, s.lhs, needs);
            try collect(a, s.rhs, needs);
        },
    }
}

pub const Env = struct {
    graph: *const qg.Graph,
    patterns: *const std.StringHashMapUnmanaged(qg.Set),
    affected: *const std.StringHashMapUnmanaged(qg.Set),
    owner_files: *const std.StringHashMapUnmanaged([]const u8),
};

pub const Value = union(enum) {
    set: qg.Set,
    path: []const qg.Index,
};

pub const EvalError = error{ InvalidTagFilter, OutOfMemory };

pub fn eval(a: Allocator, env: Env, e: *const Expr) EvalError!Value {
    if (e.* == .somepath) {
        const s = e.somepath;
        return .{ .path = try qg.somepath(a, env.graph, try evalSet(a, env, s.from), try evalSet(a, env, s.to)) };
    }
    return .{ .set = try evalSet(a, env, e) };
}

pub fn evalSet(a: Allocator, env: Env, e: *const Expr) EvalError!qg.Set {
    const g = env.graph;
    return switch (e.*) {
        .pattern => |p| if (env.patterns.get(p)) |s| try s.clone(a) else try g.emptySet(a),
        .affected => |ref| if (env.affected.get(ref orelse "")) |s| try s.clone(a) else try g.emptySet(a),
        .deps => |d| try qg.deps(a, g, try evalSet(a, env, d.x), d.depth),
        .rdeps => |d| try qg.rdeps(a, g, try evalSet(a, env, d.universe), try evalSet(a, env, d.x), d.depth),
        .allpaths => |d| try qg.allpaths(a, g, try evalSet(a, env, d.from), try evalSet(a, env, d.to)),
        .somepath => |d| blk: {
            const path = try qg.somepath(a, g, try evalSet(a, env, d.from), try evalSet(a, env, d.to));
            var s = try g.emptySet(a);
            for (path) |i| s.set(i);
            break :blk s;
        },
        .owner => |files| blk: {
            const resolved = try a.alloc([]const u8, files.len);
            for (resolved, files) |*r, f| r.* = env.owner_files.get(f) orelse f;
            break :blk try qg.owner(a, g, resolved);
        },
        .kind => |k| try qg.filter(a, g, try evalSet(a, env, k.x), k.rules, keepKind),
        .provides => |p| try qg.filter(a, g, try evalSet(a, env, p.x), p.providers, keepProvides),
        .tags => |t| blk: {
            var clauses: std.ArrayList(tags_mod.Clause) = .empty;
            try tags_mod.parseFilterInto(a, &clauses, t.filter);
            const f: tags_mod.Filter = .{ .clauses = clauses.items };
            break :blk try qg.filter(a, g, try evalSet(a, env, t.x), f, keepTags);
        },
        .attr => |t| try qg.filter(a, g, try evalSet(a, env, t.x), AttrMatch{ .name = t.name, .pattern = t.pattern }, keepAttr),
        .set_op => |s| blk: {
            const lhs = try evalSet(a, env, s.lhs);
            const rhs = try evalSet(a, env, s.rhs);
            break :blk switch (s.op) {
                .@"union" => try qg.unionOf(a, lhs, rhs),
                .intersect => try qg.intersect(a, lhs, rhs),
                .except => try qg.except(a, lhs, rhs),
            };
        },
    };
}

fn keepKind(rules: []const []const u8, n: qg.Node) bool {
    for (rules) |r| if (glob_match.match(r, n.rule)) return true;
    return false;
}

fn keepProvides(providers: []const []const u8, n: qg.Node) bool {
    return rule_decl.declaresAny(n.providers, providers);
}

fn keepTags(f: tags_mod.Filter, n: qg.Node) bool {
    return f.matches(n.tags);
}

const AttrMatch = struct { name: []const u8, pattern: []const u8 };

fn keepAttr(m: AttrMatch, n: qg.Node) bool {
    if (std.mem.eql(u8, m.name, "srcs")) return anyMatches(m.pattern, n.srcs);
    if (std.mem.eql(u8, m.name, "deps")) return anyMatches(m.pattern, n.deps);
    if (std.mem.eql(u8, m.name, "rule")) return glob_match.match(m.pattern, n.rule);
    for (n.attrs) |entry| {
        if (std.mem.eql(u8, entry.key, m.name)) return valueMatches(m.pattern, entry.value);
    }
    return false;
}

fn anyMatches(pattern: []const u8, items: []const []const u8) bool {
    for (items) |s| if (glob_match.match(pattern, s)) return true;
    return false;
}

fn valueMatches(pattern: []const u8, v: build_file.AttrValue) bool {
    var buf: [64]u8 = undefined;
    return switch (v) {
        .string => |s| glob_match.match(pattern, s),
        .integer => |x| glob_match.match(pattern, std.fmt.bufPrint(&buf, "{d}", .{x}) catch return false),
        .float => |x| glob_match.match(pattern, std.fmt.bufPrint(&buf, "{d}", .{x}) catch return false),
        .boolean => |b| glob_match.match(pattern, if (b) "true" else "false"),
        .null => glob_match.match(pattern, "null"),
        .list => |items| for (items) |item| {
            if (valueMatches(pattern, item)) break true;
        } else false,
    };
}

fn expectParse(src: []const u8, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failure: Failure = .{};
    const e = parse(arena.allocator(), src, &failure) catch |err| {
        std.debug.print("parse failed at {d}: {s}\n", .{ failure.pos, failure.message });
        return err;
    };
    var buf: std.Io.Writer.Allocating = .init(arena.allocator());
    try render(e, &buf.writer);
    try std.testing.expectEqualStrings(expected, buf.written());
}

fn expectParseError(src: []const u8, pos: usize, message: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failure: Failure = .{};
    try std.testing.expectError(error.InvalidQuery, parse(arena.allocator(), src, &failure));
    try std.testing.expectEqual(pos, failure.pos);
    try std.testing.expectEqualStrings(message, failure.message);
}

fn render(e: *const Expr, w: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (e.*) {
        .pattern => |p| try w.writeAll(p),
        .deps => |d| {
            try w.writeAll("deps(");
            try render(d.x, w);
            if (d.depth) |n| try w.print(", {d}", .{n});
            try w.writeAll(")");
        },
        .rdeps => |d| {
            try w.writeAll("rdeps(");
            try render(d.universe, w);
            try w.writeAll(", ");
            try render(d.x, w);
            if (d.depth) |n| try w.print(", {d}", .{n});
            try w.writeAll(")");
        },
        inline .somepath, .allpaths => |d, tag| {
            try w.print("{s}(", .{@tagName(tag)});
            try render(d.from, w);
            try w.writeAll(", ");
            try render(d.to, w);
            try w.writeAll(")");
        },
        .owner => |files| {
            try w.writeAll("owner(");
            for (files, 0..) |f, i| try w.print("{s}{s}", .{ if (i > 0) ", " else "", f });
            try w.writeAll(")");
        },
        .kind => |k| {
            try w.print("kind({s}, ", .{k.rules[0]});
            try render(k.x, w);
            try w.writeAll(")");
        },
        .provides => |p| {
            try w.print("provides({s}, ", .{p.providers[0]});
            try render(p.x, w);
            try w.writeAll(")");
        },
        .tags => |t| {
            try w.print("tags(\"{s}\", ", .{t.filter});
            try render(t.x, w);
            try w.writeAll(")");
        },
        .attr => |t| {
            try w.print("attr({s}, {s}, ", .{ t.name, t.pattern });
            try render(t.x, w);
            try w.writeAll(")");
        },
        .affected => |ref| try w.print("affected({s})", .{ref orelse ""}),
        .set_op => |s| {
            try w.writeAll("(");
            try render(s.lhs, w);
            try w.print(" {s} ", .{@tagName(s.op)});
            try render(s.rhs, w);
            try w.writeAll(")");
        },
    }
}

test "isExpression: plain selectors stay plain" {
    try std.testing.expect(!isExpression(&.{ "//a/...", "-//a/b:c", ":t" }));
    try std.testing.expect(isExpression(&.{"deps(//a:b)"}));
    try std.testing.expect(isExpression(&.{"//a/... - //a/b/..."}));
    try std.testing.expect(isExpression(&.{ "//a/...", "except", "//a/b/..." }));
}

test "parse: functions, operators, left associativity and -pattern exclusions" {
    try expectParse("//a:b", "//a:b");
    try expectParse("rdeps(//..., //libs/zig/kdl:kdl)", "rdeps(//..., //libs/zig/kdl:kdl)");
    try expectParse("deps(//a:b, 2)", "deps(//a:b, 2)");
    try expectParse("rdeps(//..., //x:y,1)", "rdeps(//..., //x:y, 1)");
    try expectParse("//a/... + //b/... ^ //c/...", "((//a/... union //b/...) intersect //c/...)");
    try expectParse("//a/... + (//b/... ^ //c/...)", "(//a/... union (//b/... intersect //c/...))");
    try expectParse("//a/... union //b/... except //b:t", "((//a/... union //b/...) except //b:t)");
    try expectParse("deps(//a:b) -//c/... -//d:e", "((deps(//a:b) except //c/...) except //d:e)");
    try expectParse("kind(ts_*, deps(//a:b)) - //libs/ts/...", "(kind(ts_*, deps(//a:b)) except //libs/ts/...)");
    try expectParse("provides(TestInfo, //a/... - //a/b:c)", "provides(TestInfo, (//a/... except //a/b:c))");
    try expectParse("tags('owner=a,env=prod', //...)", "tags(\"owner=a,env=prod\", //...)");
    try expectParse("attr(entry_point, \"src/*.ts\", //...)", "attr(entry_point, src/*.ts, //...)");
    try expectParse("owner(a/x.zig, b/y.zig)", "owner(a/x.zig, b/y.zig)");
    try expectParse("affected() ^ affected(HEAD~1)", "(affected() intersect affected(HEAD~1))");
    try expectParse("somepath(//a:b, //c:d)", "somepath(//a:b, //c:d)");
    try expectParse("allpaths(//a:b, //c:d)", "allpaths(//a:b, //c:d)");
}

test "parse: errors name the position and the problem" {
    try expectParseError("deps(//a:b", 10, "expected ')'");
    try expectParseError("//a:b //c:d", 6, "expected an operator (+, ^, -, union, intersect, except) before '//c:d'");
    try expectParseError("frob(//a:b)", 0, "unknown function 'frob' (deps, rdeps, somepath, allpaths, owner, kind, provides, tags, attr, affected)");
    try expectParseError("deps(//a:b, two)", 12, "depth 'two' is not a non-negative integer");
    try expectParseError("//a:b +", 7, "unexpected end of query");
    try expectParseError("+ //a:b", 0, "expected a pattern or function, found operator '+'");
    try expectParseError("//x/... --//a:b", 8, "exclusion '-//a:b' has nothing to subtract from; write '//... -//a:b' for everything but it");
    try expectParseError("-//a:b + //c:d", 0, "exclusion '-//a:b' has nothing to subtract from; write '//... -//a:b' for everything but it");
    try expectParseError("tags('x, //a:b)", 5, "unterminated quoted string");
    try expectParseError("//a:b)", 5, "unexpected ')'");
}

test "eval: functions and set operations over a resolved environment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nodes = [_]qg.Node{
        .{ .label = "//app:bin", .package = "app", .srcs = &.{"main.ts"}, .deps = &.{"//lib:core"}, .rule = "bun_binary", .providers = &.{ "DefaultInfo", "ExecutableInfo" }, .tags = &.{"tier=1"} },
        .{ .label = "//lib:core", .package = "lib", .srcs = &.{ "core.ts", "util.ts" }, .deps = &.{"//lib:base"}, .rule = "ts_library", .attrs = &.{
            .{ .key = "visibility", .value = .{ .list = &.{ .{ .string = "//app/..." }, .{ .string = "//tools/..." } } } },
        } },
        .{ .label = "//lib:base", .package = "lib", .srcs = &.{"base.ts"}, .rule = "ts_library", .tags = &.{"tier=2"}, .attrs = &.{
            .{ .key = "timeout", .value = .{ .integer = 30 } },
        } },
        .{ .label = "//tools:gen", .package = "tools", .deps = &.{"//lib:base"}, .rule = "bun_run", .providers = &.{ "DefaultInfo", "TestInfo" } },
    };
    const g = try qg.Graph.init(a, &nodes);
    var patterns: std.StringHashMapUnmanaged(qg.Set) = .empty;
    try patterns.put(a, "//...", try g.fullSet(a));
    try patterns.put(a, "//app:bin", try g.setOf(a, &.{"//app:bin"}));
    try patterns.put(a, "//lib:base", try g.setOf(a, &.{"//lib:base"}));
    try patterns.put(a, "//lib/...", try g.setOf(a, &.{ "//lib:base", "//lib:core" }));
    var affected: std.StringHashMapUnmanaged(qg.Set) = .empty;
    try affected.put(a, "", try g.setOf(a, &.{ "//app:bin", "//tools:gen" }));
    var owner_files: std.StringHashMapUnmanaged([]const u8) = .empty;
    try owner_files.put(a, "util.ts", "lib/util.ts");
    const env: Env = .{ .graph = &g, .patterns = &patterns, .affected = &affected, .owner_files = &owner_files };

    const cases = [_]struct { []const u8, []const []const u8 }{
        .{ "deps(//app:bin)", &.{ "//app:bin", "//lib:base", "//lib:core" } },
        .{ "deps(//app:bin, 1)", &.{ "//app:bin", "//lib:core" } },
        .{ "rdeps(//..., //lib:base)", &.{ "//app:bin", "//lib:base", "//lib:core", "//tools:gen" } },
        .{ "rdeps(//..., //lib:base, 1) - //lib/...", &.{"//tools:gen"} },
        .{ "allpaths(//app:bin, //lib:base)", &.{ "//app:bin", "//lib:base", "//lib:core" } },
        .{ "kind(ts_*, //...)", &.{ "//lib:base", "//lib:core" } },
        .{ "provides(TestInfo, //...)", &.{"//tools:gen"} },
        .{ "provides(ExecutableInfo, //...) + provides(TestInfo, //...)", &.{ "//app:bin", "//tools:gen" } },
        .{ "tags(tier=1|2, //...)", &.{ "//app:bin", "//lib:base" } },
        .{ "tags('!tier=1,!tier=2', //...)", &.{ "//lib:core", "//tools:gen" } },
        .{ "attr(visibility, //tools/..., //...)", &.{"//lib:core"} },
        .{ "attr(timeout, 3*, //...)", &.{"//lib:base"} },
        .{ "attr(srcs, main.*, //...)", &.{"//app:bin"} },
        .{ "attr(deps, //lib:base, //...)", &.{ "//lib:core", "//tools:gen" } },
        .{ "owner(util.ts)", &.{"//lib:core"} },
        .{ "affected() ^ deps(//app:bin)", &.{"//app:bin"} },
        .{ "//app:bin + //lib:base", &.{ "//app:bin", "//lib:base" } },
        .{ "somepath(//app:bin, //lib:base) - //app:bin", &.{ "//lib:base", "//lib:core" } },
    };
    for (cases) |c| {
        var failure: Failure = .{};
        const e = try parse(a, c[0], &failure);
        const v = try eval(a, env, e);
        const got = try g.labels(a, v.set);
        errdefer std.debug.print("query: {s}\n", .{c[0]});
        try std.testing.expectEqual(c[1].len, got.len);
        for (c[1], got) |want, have| try std.testing.expectEqualStrings(want, have);
    }

    var failure: Failure = .{};
    const v = try eval(a, env, try parse(a, "somepath(//app:bin, //lib:base)", &failure));
    try std.testing.expectEqual(@as(usize, 3), v.path.len);
    try std.testing.expectEqualStrings("//app:bin", g.nodes[v.path[0]].label);
    try std.testing.expectEqualStrings("//lib:base", g.nodes[v.path[2]].label);
}
