const std = @import("std");
const Allocator = std.mem.Allocator;
const go_mod = @import("go_mod.zig");

pub const Error = error{ InvalidInput, OutOfMemory };

pub const Source = struct {
    package: []const u8,
    imports: []const []const u8,
    embeds: []const []const u8,
    satisfiable: bool,
};

const Tok = union(enum) {
    ident: []const u8,
    string: []const u8,
    punct: u8,
    eof,
};

const Comment = struct {
    text: []const u8,
    own_line: bool,
    line: usize,
};

const Lexer = struct {
    a: Allocator,
    path: []const u8,
    message: *[]const u8,
    src: []const u8,
    i: usize = 0,
    line: usize = 1,
    clean: bool = true,
    comments: std.ArrayList(Comment) = .empty,

    fn failHere(l: *Lexer, comptime fmt: []const u8, args: anytype) Error {
        return go_mod.fail(l.a, l.message, l.path, l.line, fmt, args);
    }

    fn next(l: *Lexer) Error!Tok {
        const s = l.src;
        while (l.i < s.len) {
            const c = s[l.i];
            if (c == '\n') {
                l.line += 1;
                l.clean = true;
                l.i += 1;
                continue;
            }
            if (c == ' ' or c == '\t' or c == '\r') {
                l.i += 1;
                continue;
            }
            if (c == '/' and l.i + 1 < s.len and s[l.i + 1] == '/') {
                const start = l.i + 2;
                var end = start;
                while (end < s.len and s[end] != '\n') end += 1;
                try l.comments.append(l.a, .{ .text = std.mem.trimEnd(u8, s[start..end], "\r"), .own_line = l.clean, .line = l.line });
                l.i = end;
                continue;
            }
            if (c == '/' and l.i + 1 < s.len and s[l.i + 1] == '*') {
                const close = std.mem.findPos(u8, s, l.i + 2, "*/") orelse return l.failHere("comment is not terminated", .{});
                l.line += std.mem.countScalar(u8, s[l.i..close], '\n');
                l.i = close + 2;
                l.clean = false;
                continue;
            }
            l.clean = false;
            if (isIdent(c)) {
                const start = l.i;
                while (l.i < s.len and isIdent(s[l.i])) l.i += 1;
                return .{ .ident = s[start..l.i] };
            }
            switch (c) {
                '"' => {
                    var j = l.i + 1;
                    while (j < s.len and s[j] != '"' and s[j] != '\n') {
                        j += if (s[j] == '\\') 2 else 1;
                    }
                    if (j >= s.len or s[j] != '"') return l.failHere("string literal is not terminated", .{});
                    const value = go_mod.unquote(l.a, s[l.i + 1 .. j]) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.InvalidInput => return l.failHere("invalid string literal {s}", .{s[l.i .. j + 1]}),
                    };
                    l.i = j + 1;
                    return .{ .string = value };
                },
                '`' => {
                    const close = std.mem.findScalarPos(u8, s, l.i + 1, '`') orelse return l.failHere("raw string literal is not terminated", .{});
                    const body = s[l.i + 1 .. close];
                    l.line += std.mem.countScalar(u8, body, '\n');
                    l.i = close + 1;
                    if (std.mem.findScalar(u8, body, '\r') == null) return .{ .string = body };
                    var out: std.ArrayList(u8) = .empty;
                    for (body) |b| if (b != '\r') try out.append(l.a, b);
                    return .{ .string = out.items };
                },
                '\'' => {
                    var j = l.i + 1;
                    while (j < s.len and s[j] != '\'' and s[j] != '\n') {
                        j += if (s[j] == '\\') 2 else 1;
                    }
                    if (j >= s.len or s[j] != '\'') return l.failHere("rune literal is not terminated", .{});
                    l.i = j + 1;
                    return .{ .punct = '\'' };
                },
                else => {
                    l.i += 1;
                    return .{ .punct = c };
                },
            }
        }
        return .eof;
    }
};

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

fn isWord(t: Tok, word: []const u8) bool {
    return switch (t) {
        .ident => |w| std.mem.eql(u8, w, word),
        else => false,
    };
}

fn isPunct(t: Tok, c: u8) bool {
    return switch (t) {
        .punct => |p| p == c,
        else => false,
    };
}

pub const Header = struct {
    package: []const u8,
    imports: []const []const u8,
    satisfiable: bool,
};

pub fn scanHeader(a: Allocator, path: []const u8, contents: []const u8, message: *[]const u8) Error!Header {
    var l: Lexer = .{ .a = a, .path = path, .message = message, .src = contents };
    const h = try header(&l);
    return .{ .package = h.package, .imports = h.imports, .satisfiable = h.satisfiable };
}

const Parsed = struct {
    package: []const u8,
    imports: []const []const u8,
    satisfiable: bool,
    next: Tok,
};

pub fn scan(a: Allocator, path: []const u8, contents: []const u8, message: *[]const u8) Error!Source {
    var l: Lexer = .{ .a = a, .path = path, .message = message, .src = contents };
    const h = try header(&l);
    var tok = h.next;
    while (tok != .eof) tok = try l.next();

    var embeds: std.ArrayList([]const u8) = .empty;
    for (l.comments.items) |c| {
        if (!c.own_line) continue;
        const args = directive(c.text, "go:embed") orelse continue;
        try embedPatterns(a, args, &embeds);
    }
    return .{ .package = h.package, .imports = h.imports, .embeds = embeds.items, .satisfiable = h.satisfiable };
}

fn header(l: *Lexer) Error!Parsed {
    const a = l.a;
    const path = l.path;
    const message = l.message;
    const first = try l.next();
    if (!isWord(first, "package")) return l.failHere("expected the package clause", .{});
    var satisfiable = true;
    for (l.comments.items) |c| {
        if (!c.own_line) continue;
        const expr = directive(c.text, "go:build") orelse continue;
        satisfiable = constraintSatisfiable(a, expr) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidInput => return go_mod.fail(a, message, path, c.line, "invalid //go:build line: {s}", .{expr}),
        };
        break;
    }
    const name = switch (try l.next()) {
        .ident => |w| w,
        else => return l.failHere("expected the package name", .{}),
    };

    var imports: std.ArrayList([]const u8) = .empty;
    var tok = try l.next();
    while (true) {
        if (isPunct(tok, ';')) {
            tok = try l.next();
            continue;
        }
        if (!isWord(tok, "import")) break;
        tok = try l.next();
        if (isPunct(tok, '(')) {
            while (true) {
                tok = try l.next();
                if (isPunct(tok, ')')) break;
                if (isPunct(tok, ';')) continue;
                try importSpec(l, &imports, tok);
            }
        } else {
            try importSpec(l, &imports, tok);
        }
        tok = try l.next();
    }
    return .{ .package = name, .imports = imports.items, .satisfiable = satisfiable, .next = tok };
}

fn importSpec(l: *Lexer, imports: *std.ArrayList([]const u8), first: Tok) Error!void {
    var tok = first;
    switch (tok) {
        .ident => tok = try l.next(),
        .punct => |p| if (p == '.') {
            tok = try l.next();
        },
        else => {},
    }
    switch (tok) {
        .string => |s| try imports.append(l.a, s),
        else => return l.failHere("malformed import declaration", .{}),
    }
}

fn directive(text: []const u8, name: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, name)) return null;
    const rest = text[name.len..];
    if (rest.len > 0 and rest[0] != ' ' and rest[0] != '\t') return null;
    return std.mem.trim(u8, rest, " \t");
}

fn embedPatterns(a: Allocator, args: []const u8, out: *std.ArrayList([]const u8)) Error!void {
    var i: usize = 0;
    while (i < args.len) {
        const c = args[i];
        if (c == ' ' or c == '\t') {
            i += 1;
            continue;
        }
        if (c == '"') {
            var j = i + 1;
            while (j < args.len and args[j] != '"') j += if (args[j] == '\\') 2 else 1;
            if (j >= args.len) return;
            const value = go_mod.unquote(a, args[i + 1 .. j]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidInput => return,
            };
            try out.append(a, value);
            i = j + 1;
        } else if (c == '`') {
            const close = std.mem.findScalarPos(u8, args, i + 1, '`') orelse return;
            try out.append(a, args[i + 1 .. close]);
            i = close + 1;
        } else {
            var j = i;
            while (j < args.len and args[j] != ' ' and args[j] != '\t') j += 1;
            try out.append(a, args[i..j]);
            i = j;
        }
    }
}

const Node = union(enum) {
    tag: []const u8,
    not: usize,
    and_: [2]usize,
    or_: [2]usize,
};

const Parser = struct {
    a: Allocator,
    s: []const u8,
    i: usize = 0,
    nodes: std.ArrayList(Node) = .empty,

    fn skip(p: *Parser) void {
        while (p.i < p.s.len and (p.s[p.i] == ' ' or p.s[p.i] == '\t')) p.i += 1;
    }

    fn eat(p: *Parser, op: []const u8) bool {
        p.skip();
        if (std.mem.startsWith(u8, p.s[p.i..], op)) {
            p.i += op.len;
            return true;
        }
        return false;
    }

    fn add(p: *Parser, n: Node) Error!usize {
        try p.nodes.append(p.a, n);
        return p.nodes.items.len - 1;
    }

    fn orExpr(p: *Parser) Error!usize {
        var left = try p.andExpr();
        while (p.eat("||")) left = try p.add(.{ .or_ = .{ left, try p.andExpr() } });
        return left;
    }

    fn andExpr(p: *Parser) Error!usize {
        var left = try p.unary();
        while (p.eat("&&")) left = try p.add(.{ .and_ = .{ left, try p.unary() } });
        return left;
    }

    fn unary(p: *Parser) Error!usize {
        if (p.eat("!")) return p.add(.{ .not = try p.unary() });
        if (p.eat("(")) {
            const inner = try p.orExpr();
            if (!p.eat(")")) return error.InvalidInput;
            return inner;
        }
        p.skip();
        const start = p.i;
        while (p.i < p.s.len and (std.ascii.isAlphanumeric(p.s[p.i]) or p.s[p.i] == '_' or p.s[p.i] == '.')) p.i += 1;
        if (p.i == start) return error.InvalidInput;
        return p.add(.{ .tag = p.s[start..p.i] });
    }
};

const max_free_tags = 16;

pub fn constraintSatisfiable(a: Allocator, expr: []const u8) Error!bool {
    var p: Parser = .{ .a = a, .s = expr };
    const top = try p.orExpr();
    p.skip();
    if (p.i != expr.len) return error.InvalidInput;
    var tags: std.ArrayList([]const u8) = .empty;
    for (p.nodes.items) |n| switch (n) {
        .tag => |t| {
            if (std.mem.eql(u8, t, "ignore")) continue;
            for (tags.items) |seen| {
                if (std.mem.eql(u8, seen, t)) break;
            } else try tags.append(a, t);
        },
        else => {},
    };
    if (tags.items.len > max_free_tags) return true;
    const count = @as(usize, 1) << @intCast(tags.items.len);
    var assignment: usize = 0;
    while (assignment < count) : (assignment += 1) {
        if (eval(p.nodes.items, top, tags.items, assignment)) return true;
    }
    return false;
}

fn eval(nodes: []const Node, n: usize, tags: []const []const u8, assignment: usize) bool {
    return switch (nodes[n]) {
        .tag => |t| for (tags, 0..) |tag, k| {
            if (std.mem.eql(u8, tag, t)) break (assignment >> @intCast(k)) & 1 == 1;
        } else false,
        .not => |x| !eval(nodes, x, tags, assignment),
        .and_ => |xs| eval(nodes, xs[0], tags, assignment) and eval(nodes, xs[1], tags, assignment),
        .or_ => |xs| eval(nodes, xs[0], tags, assignment) or eval(nodes, xs[1], tags, assignment),
    };
}
