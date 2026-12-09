const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ InvalidInput, OutOfMemory };

pub const Line = struct {
    verb: []const u8,
    args: []const []const u8,
    number: usize,
};

pub const Replace = struct {
    old_path: []const u8,
    old_version: ?[]const u8,
    new_path: []const u8,
    new_version: ?[]const u8,
    local: bool,
    line: usize,
};

pub const Requirement = struct {
    path: []const u8,
    version: []const u8,
};

pub const GoMod = struct {
    module: []const u8,
    go: ?[]const u8 = null,
    requires: []const Requirement = &.{},
    excludes: []const Requirement = &.{},
    replaces: []const Replace,
    fingerprint: []const u8,
};

const Kind = enum { word, string, open, close, punct };

const Token = struct {
    kind: Kind,
    text: []const u8,
};

pub fn lex(a: Allocator, path: []const u8, contents: []const u8, message: *[]const u8) Error![]const Line {
    var lines: std.ArrayList(Line) = .empty;
    var block: ?[]const u8 = null;
    var block_line: usize = 0;
    var i: usize = 0;
    var number: usize = 1;
    while (true) {
        var tokens: std.ArrayList(Token) = .empty;
        while (i < contents.len and contents[i] != '\n') {
            const c = contents[i];
            if (c == ' ' or c == '\t' or c == '\r') {
                i += 1;
                continue;
            }
            if (c == '/' and i + 1 < contents.len and contents[i + 1] == '/') {
                while (i < contents.len and contents[i] != '\n') i += 1;
                break;
            }
            switch (c) {
                '(' => {
                    try tokens.append(a, .{ .kind = .open, .text = "(" });
                    i += 1;
                },
                ')' => {
                    try tokens.append(a, .{ .kind = .close, .text = ")" });
                    i += 1;
                },
                '[', ']', '{', '}', ',' => {
                    try tokens.append(a, .{ .kind = .punct, .text = contents[i .. i + 1] });
                    i += 1;
                },
                '"' => {
                    var j = i + 1;
                    while (j < contents.len and contents[j] != '"' and contents[j] != '\n') {
                        j += if (contents[j] == '\\') 2 else 1;
                    }
                    if (j >= contents.len or contents[j] != '"') return fail(a, message, path, number, "unterminated quoted string", .{});
                    const value = unquote(a, contents[i + 1 .. j]) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.InvalidInput => return fail(a, message, path, number, "invalid quoted string {s}", .{contents[i .. j + 1]}),
                    };
                    try tokens.append(a, .{ .kind = .string, .text = value });
                    i = j + 1;
                },
                '`' => {
                    var j = i + 1;
                    while (j < contents.len and contents[j] != '`' and contents[j] != '\n') j += 1;
                    if (j >= contents.len or contents[j] != '`') return fail(a, message, path, number, "unterminated raw string", .{});
                    try tokens.append(a, .{ .kind = .string, .text = contents[i + 1 .. j] });
                    i = j + 1;
                },
                else => {
                    var j = i;
                    while (j < contents.len) : (j += 1) {
                        const d = contents[j];
                        if (std.mem.findScalar(u8, " \t\r\n()[]{},\"`", d) != null) break;
                        if (d == '/' and j + 1 < contents.len and contents[j + 1] == '/') break;
                    }
                    try tokens.append(a, .{ .kind = .word, .text = contents[i..j] });
                    i = j;
                },
            }
        }

        const toks = tokens.items;
        if (toks.len > 0) {
            if (block) |verb| {
                if (toks.len == 1 and toks[0].kind == .close) {
                    block = null;
                } else {
                    for (toks) |t| if (t.kind == .open or t.kind == .close) return fail(a, message, path, number, "unexpected {s} in {s} block", .{ t.text, verb });
                    try lines.append(a, .{ .verb = verb, .args = try texts(a, toks), .number = number });
                }
            } else {
                if (toks[0].kind != .word) return fail(a, message, path, number, "expected a directive, found {s}", .{toks[0].text});
                if (toks.len == 2 and toks[1].kind == .open) {
                    block = toks[0].text;
                    block_line = number;
                } else if (toks.len == 3 and toks[1].kind == .open and toks[2].kind == .close) {} else {
                    for (toks) |t| if (t.kind == .open or t.kind == .close) return fail(a, message, path, number, "unexpected {s}", .{t.text});
                    try lines.append(a, .{ .verb = toks[0].text, .args = try texts(a, toks[1..]), .number = number });
                }
            }
        }

        if (i >= contents.len) break;
        i += 1;
        number += 1;
    }
    if (block) |verb| return fail(a, message, path, block_line, "{s} block is not closed", .{verb});
    return lines.items;
}

fn texts(a: Allocator, toks: []const Token) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, toks.len);
    for (toks, out) |t, *o| o.* = t.text;
    return out;
}

pub fn unquote(a: Allocator, body: []const u8) Error![]const u8 {
    if (std.mem.findScalar(u8, body, '\\') == null) return body;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < body.len) {
        const c = body[i];
        if (c != '\\') {
            try out.append(a, c);
            i += 1;
            continue;
        }
        if (i + 1 >= body.len) return error.InvalidInput;
        const e = body[i + 1];
        i += 2;
        switch (e) {
            'a' => try out.append(a, 0x07),
            'b' => try out.append(a, 0x08),
            'f' => try out.append(a, 0x0c),
            'n' => try out.append(a, '\n'),
            'r' => try out.append(a, '\r'),
            't' => try out.append(a, '\t'),
            'v' => try out.append(a, 0x0b),
            '\\', '"', '\'' => try out.append(a, e),
            'x' => {
                if (i + 2 > body.len) return error.InvalidInput;
                try out.append(a, std.fmt.parseInt(u8, body[i .. i + 2], 16) catch return error.InvalidInput);
                i += 2;
            },
            '0'...'7' => {
                if (i + 2 > body.len) return error.InvalidInput;
                try out.append(a, std.fmt.parseInt(u8, body[i - 1 .. i + 2], 8) catch return error.InvalidInput);
                i += 2;
            },
            'u', 'U' => {
                const n: usize = if (e == 'u') 4 else 8;
                if (i + n > body.len) return error.InvalidInput;
                const cp = std.fmt.parseInt(u21, body[i .. i + n], 16) catch return error.InvalidInput;
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &buf) catch return error.InvalidInput;
                try out.appendSlice(a, buf[0..len]);
                i += n;
            },
            else => return error.InvalidInput,
        }
    }
    return out.items;
}

pub fn isDirectoryPath(p: []const u8) bool {
    if (std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) return true;
    if (std.mem.startsWith(u8, p, "./") or std.mem.startsWith(u8, p, "../") or std.mem.startsWith(u8, p, "/")) return true;
    if (std.mem.startsWith(u8, p, ".\\") or std.mem.startsWith(u8, p, "..\\")) return true;
    return p.len >= 2 and p[1] == ':' and std.ascii.isAlphabetic(p[0]);
}

pub fn parseReplace(a: Allocator, path: []const u8, line: Line, message: *[]const u8) Error!Replace {
    const args = line.args;
    const arrow = for (args, 0..) |arg, k| {
        if (std.mem.eql(u8, arg, "=>")) break k;
    } else return fail(a, message, path, line.number, "replace needs \"=>\": want \"replace <module> [<version>] => <module> <version>\" or \"=> <directory>\"", .{});
    if (arrow == 0 or arrow > 2 or args.len - arrow - 1 == 0 or args.len - arrow - 1 > 2)
        return fail(a, message, path, line.number, "malformed replace: want \"replace <module> [<version>] => <module> <version>\" or \"=> <directory>\"", .{});
    const old_version: ?[]const u8 = if (arrow == 2) args[1] else null;
    const new_path = args[arrow + 1];
    const new_version: ?[]const u8 = if (args.len - arrow - 1 == 2) args[arrow + 2] else null;
    const local = isDirectoryPath(new_path);
    if (local and new_version != null) return fail(a, message, path, line.number, "replacement directory {s} must not have a version", .{new_path});
    if (!local and new_version == null) return fail(a, message, path, line.number, "replacement module {s} without a version must be a directory path starting with ./ or ../", .{new_path});
    return .{ .old_path = args[0], .old_version = old_version, .new_path = new_path, .new_version = new_version, .local = local, .line = line.number };
}

pub fn appendFingerprint(a: Allocator, out: *std.ArrayList(u8), line: Line) Allocator.Error!void {
    try out.appendSlice(a, line.verb);
    for (line.args) |arg| {
        try out.append(a, 0);
        try out.appendSlice(a, arg);
    }
    try out.append(a, '\n');
}

fn want(a: Allocator, message: *[]const u8, path: []const u8, line: Line, n: usize, form: []const u8) Error!void {
    if (line.args.len != n) return fail(a, message, path, line.number, "malformed {s}: want \"{s}\"", .{ line.verb, form });
}

pub fn parse(a: Allocator, path: []const u8, contents: []const u8, message: *[]const u8) Error!GoMod {
    const lines = try lex(a, path, contents, message);
    var module: ?[]const u8 = null;
    var go: ?[]const u8 = null;
    var requires: std.ArrayList(Requirement) = .empty;
    var excludes: std.ArrayList(Requirement) = .empty;
    var replaces: std.ArrayList(Replace) = .empty;
    var fingerprint: std.ArrayList(u8) = .empty;
    for (lines) |line| {
        const verb = line.verb;
        if (std.mem.eql(u8, verb, "module")) {
            try want(a, message, path, line, 1, "module <path>");
            if (module != null) return fail(a, message, path, line.number, "repeated module directive", .{});
            module = line.args[0];
        } else if (std.mem.eql(u8, verb, "go") or std.mem.eql(u8, verb, "toolchain")) {
            try want(a, message, path, line, 1, if (verb.len == 2) "go <version>" else "toolchain <name>");
            if (verb.len == 2) go = line.args[0];
        } else if (std.mem.eql(u8, verb, "require") or std.mem.eql(u8, verb, "exclude")) {
            try want(a, message, path, line, 2, if (verb[0] == 'r') "require <module> <version>" else "exclude <module> <version>");
            const r: Requirement = .{ .path = line.args[0], .version = line.args[1] };
            try (if (verb[0] == 'r') &requires else &excludes).append(a, r);
            continue;
        } else if (std.mem.eql(u8, verb, "replace")) {
            try replaces.append(a, try parseReplace(a, path, line, message));
            continue;
        } else if (std.mem.eql(u8, verb, "retract")) {
            if (line.args.len == 0) return fail(a, message, path, line.number, "malformed retract: want \"retract <version>\" or \"retract [<low>, <high>]\"", .{});
            continue;
        } else if (std.mem.eql(u8, verb, "tool") or std.mem.eql(u8, verb, "ignore")) {
            try want(a, message, path, line, 1, if (verb[0] == 't') "tool <package>" else "ignore <path>");
        } else if (std.mem.eql(u8, verb, "godebug")) {
            if (line.args.len == 0) return fail(a, message, path, line.number, "malformed godebug: want \"godebug <key>=<value>\"", .{});
        }
        try appendFingerprint(a, &fingerprint, line);
    }
    return .{
        .module = module orelse return failFile(a, message, path, "no module directive"),
        .go = go,
        .requires = requires.items,
        .excludes = excludes.items,
        .replaces = replaces.items,
        .fingerprint = fingerprint.items,
    };
}

pub const Summary = struct {
    go: ?[]const u8,
    requires: []const Requirement,
};

pub fn summarize(a: Allocator, path: []const u8, contents: []const u8, message: *[]const u8) Error!Summary {
    const lines = try lex(a, path, contents, message);
    var go: ?[]const u8 = null;
    var requires: std.ArrayList(Requirement) = .empty;
    for (lines) |line| {
        if (std.mem.eql(u8, line.verb, "go") and line.args.len == 1) go = line.args[0];
        if (std.mem.eql(u8, line.verb, "require") and line.args.len == 2) try requires.append(a, .{ .path = line.args[0], .version = line.args[1] });
    }
    return .{ .go = go, .requires = requires.items };
}

pub fn fail(a: Allocator, message: *[]const u8, path: []const u8, line: usize, comptime fmt: []const u8, args: anytype) Error {
    message.* = try std.fmt.allocPrint(a, "{s}:{d}: " ++ fmt, .{ path, line } ++ args);
    return error.InvalidInput;
}

fn failFile(a: Allocator, message: *[]const u8, path: []const u8, text: []const u8) Error {
    message.* = try std.fmt.allocPrint(a, "{s}: {s}", .{ path, text });
    return error.InvalidInput;
}
