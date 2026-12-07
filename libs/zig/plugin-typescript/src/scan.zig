const std = @import("std");
const Allocator = std.mem.Allocator;

const Token = union(enum) {
    ident: []const u8,
    string: ?[]const u8,
    punct: u8,
    other,
};

pub fn specifiers(a: Allocator, source: []const u8) ![]const []const u8 {
    const tokens = try tokenize(a, source);
    var out: std.ArrayList([]const u8) = .empty;
    for (tokens, 0..) |tok, i| {
        const word = switch (tok) {
            .ident => |w| w,
            else => continue,
        };
        if (i > 0 and isPunct(tokens[i - 1], '.')) continue;
        if (std.mem.eql(u8, word, "import")) {
            if (callArgument(tokens, i + 1)) |s| {
                try out.append(a, s);
            } else if (stringAt(tokens, i + 1)) |s| {
                try out.append(a, s);
            } else if (fromClause(tokens, i + 1)) |s| {
                try out.append(a, s);
            }
        } else if (std.mem.eql(u8, word, "export")) {
            if (i + 1 >= tokens.len) continue;
            const reexport = isPunct(tokens[i + 1], '*') or isPunct(tokens[i + 1], '{') or isIdent(tokens[i + 1], "type");
            if (!reexport) continue;
            if (fromClause(tokens, i + 1)) |s| try out.append(a, s);
        } else if (std.mem.eql(u8, word, "require")) {
            if (callArgument(tokens, i + 1)) |s| try out.append(a, s);
        }
    }
    std.mem.sort([]const u8, out.items, {}, lessThan);
    var unique: std.ArrayList([]const u8) = .empty;
    for (out.items) |s| {
        if (unique.items.len == 0 or !std.mem.eql(u8, unique.items[unique.items.len - 1], s)) try unique.append(a, s);
    }
    return unique.items;
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

fn callArgument(tokens: []const Token, i: usize) ?[]const u8 {
    if (i + 2 >= tokens.len or !isPunct(tokens[i], '(')) return null;
    const s = stringAt(tokens, i + 1) orelse return null;
    if (!isPunct(tokens[i + 2], ')') and !isPunct(tokens[i + 2], ',')) return null;
    return s;
}

fn fromClause(tokens: []const Token, start: usize) ?[]const u8 {
    var i = start;
    while (i < tokens.len) : (i += 1) {
        switch (tokens[i]) {
            .ident => |w| {
                if (std.mem.eql(u8, w, "from")) {
                    if (stringAt(tokens, i + 1)) |s| return s;
                }
            },
            .punct => |c| switch (c) {
                ',', '*' => {},
                '{' => i = matchingBrace(tokens, i) orelse return null,
                else => return null,
            },
            else => return null,
        }
    }
    return null;
}

fn matchingBrace(tokens: []const Token, open: usize) ?usize {
    var depth: usize = 0;
    for (tokens[open..], open..) |tok, i| {
        if (isPunct(tok, '{')) depth += 1;
        if (isPunct(tok, '}')) {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

fn stringAt(tokens: []const Token, i: usize) ?[]const u8 {
    if (i >= tokens.len) return null;
    return switch (tokens[i]) {
        .string => |s| s,
        else => null,
    };
}

fn isIdent(tok: Token, word: []const u8) bool {
    return switch (tok) {
        .ident => |w| std.mem.eql(u8, w, word),
        else => false,
    };
}

fn isPunct(tok: Token, c: u8) bool {
    return switch (tok) {
        .punct => |p| p == c,
        else => false,
    };
}

const Brace = enum { block, substitution };

fn tokenize(a: Allocator, src: []const u8) ![]const Token {
    var tokens: std.ArrayList(Token) = .empty;
    var braces: std.ArrayList(Brace) = .empty;
    var i: usize = 0;
    if (std.mem.startsWith(u8, src, "#!")) i = lineEnd(src, 0);
    while (i < src.len) {
        const c = src[i];
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            i += 1;
        } else if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            i = lineEnd(src, i);
        } else if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i = if (std.mem.indexOfPos(u8, src, i + 2, "*/")) |e| e + 2 else src.len;
        } else if (c == '\'' or c == '"') {
            i = try quoted(a, &tokens, src, i);
        } else if (c == '`') {
            i = try template(a, &tokens, &braces, src, i + 1, true);
        } else if (c == '}' and braces.items.len > 0 and braces.items[braces.items.len - 1] == .substitution) {
            _ = braces.pop();
            i = try template(a, &tokens, &braces, src, i + 1, false);
        } else if (c == '/' and regexAllowed(tokens.items)) {
            i = regexEnd(src, i + 1);
            try tokens.append(a, .other);
        } else if (isIdentStart(c)) {
            const start = i;
            while (i < src.len and isIdentPart(src[i])) i += 1;
            try tokens.append(a, .{ .ident = src[start..i] });
        } else if (std.ascii.isDigit(c)) {
            while (i < src.len and (isIdentPart(src[i]) or src[i] == '.')) i += 1;
            try tokens.append(a, .other);
        } else {
            if (c == '{') try braces.append(a, .block);
            if (c == '}' and braces.items.len > 0) _ = braces.pop();
            try tokens.append(a, .{ .punct = c });
            i += 1;
        }
    }
    return tokens.items;
}

fn lineEnd(src: []const u8, from: usize) usize {
    return std.mem.indexOfScalarPos(u8, src, from, '\n') orelse src.len;
}

fn quoted(a: Allocator, tokens: *std.ArrayList(Token), src: []const u8, open: usize) !usize {
    const quote = src[open];
    var escaped = false;
    var i = open + 1;
    while (i < src.len) : (i += 1) {
        switch (src[i]) {
            '\\' => {
                escaped = true;
                i += 1;
            },
            '\n' => {
                try tokens.append(a, .{ .string = null });
                return i;
            },
            else => if (src[i] == quote) {
                try tokens.append(a, .{ .string = if (escaped) null else src[open + 1 .. i] });
                return i + 1;
            },
        }
    }
    try tokens.append(a, .{ .string = null });
    return src.len;
}

fn template(a: Allocator, tokens: *std.ArrayList(Token), braces: *std.ArrayList(Brace), src: []const u8, start: usize, whole: bool) !usize {
    var escaped = false;
    var i = start;
    while (i < src.len) : (i += 1) {
        switch (src[i]) {
            '\\' => {
                escaped = true;
                i += 1;
            },
            '`' => {
                const literal = whole and !escaped;
                try tokens.append(a, if (literal) .{ .string = src[start..i] } else .other);
                return i + 1;
            },
            '$' => if (i + 1 < src.len and src[i + 1] == '{') {
                try tokens.append(a, .other);
                try braces.append(a, .substitution);
                return i + 2;
            },
            else => {},
        }
    }
    try tokens.append(a, .other);
    return src.len;
}

fn regexAllowed(tokens: []const Token) bool {
    if (tokens.len == 0) return true;
    return switch (tokens[tokens.len - 1]) {
        .punct => |p| p != ')' and p != ']',
        .ident => |w| for ([_][]const u8{ "return", "typeof", "instanceof", "in", "of", "new", "delete", "void", "throw", "case", "do", "else", "yield", "await" }) |k| {
            if (std.mem.eql(u8, w, k)) break true;
        } else false,
        .string, .other => false,
    };
}

fn regexEnd(src: []const u8, start: usize) usize {
    var in_class = false;
    var i = start;
    while (i < src.len) : (i += 1) {
        switch (src[i]) {
            '\\' => i += 1,
            '[' => in_class = true,
            ']' => in_class = false,
            '\n' => return i,
            '/' => if (!in_class) {
                i += 1;
                while (i < src.len and isIdentPart(src[i])) i += 1;
                return i;
            },
            else => {},
        }
    }
    return src.len;
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$' or c >= 0x80;
}

fn isIdentPart(c: u8) bool {
    return isIdentStart(c) or std.ascii.isDigit(c);
}

fn expectSpecifiers(source: []const u8, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const got = try specifiers(arena.allocator(), source);
    try std.testing.expectEqual(expected.len, got.len);
    for (expected, got) |e, g| try std.testing.expectEqualStrings(e, g);
}

test "static imports and re-exports in every clause form" {
    try expectSpecifiers(
        \\import a from "default";
        \\import * as ns from 'namespace';
        \\import { b, c as d } from "named";
        \\import e, { f } from "mixed"
        \\import "side-effect";
        \\export * from "star";
        \\export * as g from "star-as";
        \\export { h } from "reexport";
        \\export { i };
        \\export class X {}
        \\const from = "not-a-clause";
        \\import json from "./data.json" with { type: "json" };
        \\import {
        \\  j,
        \\  k,
        \\} from "multiline";
    , &.{ "./data.json", "default", "mixed", "multiline", "named", "namespace", "reexport", "side-effect", "star", "star-as" });
}

test "type-only imports and exports" {
    try expectSpecifiers(
        \\import type { A } from "type-named";
        \\import type B from "type-default";
        \\import { type C, D } from "inline-type";
        \\export type { E } from "type-reexport";
        \\export type * from "type-star";
        \\type F = typeof import("type-query");
    , &.{ "inline-type", "type-default", "type-named", "type-query", "type-reexport", "type-star" });
}

test "dynamic import and require with a literal" {
    try expectSpecifiers(
        \\const a = await import("dynamic");
        \\const b = await import(`template`, { with: { type: "json" } });
        \\const c = require('required');
        \\import d = require("import-equals");
    , &.{ "dynamic", "import-equals", "required", "template" });
}

test "specifiers it cannot resolve statically are ignored" {
    try expectSpecifiers(
        \\const a = await import(name);
        \\const b = await import(`./locale/${lang}.ts`);
        \\const c = require("./" + name);
        \\const d = import.meta.resolve("meta");
        \\obj.import("method");
        \\obj.require("method");
        \\const e = { import: "key", require: "key" };
    , &.{});
}

test "imports inside comments, strings and template literals are ignored" {
    try expectSpecifiers(
        \\// import a from "line-comment";
        \\/* import b from "block-comment";
        \\   require("block-comment") */
        \\const c = "import d from 'in-string'";
        \\const e = 'require("in-string")';
        \\const f = `
        \\  import g from "in-template";
        \\  ${import("in-substitution")}
        \\  export * from "in-template";
        \\`;
        \\const h = /import i from "in-regex"/g;
        \\const j = x / 2; import k from "after-division";
        \\import real from "real"; // import l from "trailing"
    , &.{ "after-division", "in-substitution", "real" });
}

test "an apostrophe in JSX text does not hide the next line" {
    try expectSpecifiers(
        \\const a = <p>Don't stop</p>;
        \\import b from "after-jsx";
    , &.{"after-jsx"});
}
