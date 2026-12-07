const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Rule = struct {
    base: []const u8,
    pattern: []const u8,
    negated: bool,
    dir_only: bool,
    anchored: bool,
};

pub fn parse(a: Allocator, base: []const u8, source: []const u8) ![]const Rule {
    var rules: std.ArrayList(Rule) = .empty;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        var line = std.mem.trimEnd(u8, raw, "\r");
        line = trimTrailingSpaces(line);
        if (line.len == 0 or line[0] == '#') continue;
        var rule: Rule = .{ .base = base, .pattern = line, .negated = false, .dir_only = false, .anchored = false };
        if (rule.pattern[0] == '!') {
            rule.negated = true;
            rule.pattern = rule.pattern[1..];
        }
        if (rule.pattern.len > 0 and rule.pattern[rule.pattern.len - 1] == '/') {
            rule.dir_only = true;
            rule.pattern = rule.pattern[0 .. rule.pattern.len - 1];
        }
        if (std.mem.indexOfScalar(u8, rule.pattern, '/')) |_| rule.anchored = true;
        if (rule.pattern.len > 0 and rule.pattern[0] == '/') rule.pattern = rule.pattern[1..];
        if (rule.pattern.len == 0) continue;
        try rules.append(a, rule);
    }
    return rules.items;
}

fn trimTrailingSpaces(line: []const u8) []const u8 {
    var end = line.len;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        switch (line[i]) {
            ' ' => if (end == line.len) {
                end = i;
            },
            '\\' => {
                i += 1;
                if (i == line.len) return line;
                end = line.len;
            },
            else => end = line.len,
        }
    }
    return line[0..end];
}

pub fn isIgnored(rules: []const Rule, path: []const u8, is_dir: bool) bool {
    var i = rules.len;
    while (i > 0) {
        i -= 1;
        if (matches(rules[i], path, is_dir)) return !rules[i].negated;
    }
    return false;
}

fn matches(rule: Rule, path: []const u8, is_dir: bool) bool {
    if (rule.dir_only and !is_dir) return false;
    const rel = if (rule.base.len == 0) path else blk: {
        if (path.len <= rule.base.len or !std.mem.startsWith(u8, path, rule.base) or path[rule.base.len] != '/') return false;
        break :blk path[rule.base.len + 1 ..];
    };
    if (!rule.anchored) {
        const base_name = if (std.mem.lastIndexOfScalar(u8, rel, '/')) |s| rel[s + 1 ..] else rel;
        return matchSegment(rule.pattern, base_name);
    }
    return matchSegments(rule.pattern, rel);
}

const Split = struct { head: []const u8, rest: ?[]const u8 };

fn splitFirst(s: []const u8) Split {
    if (std.mem.indexOfScalar(u8, s, '/')) |i| return .{ .head = s[0..i], .rest = s[i + 1 ..] };
    return .{ .head = s, .rest = null };
}

fn matchSegments(pattern: ?[]const u8, path: ?[]const u8) bool {
    var pat = pattern;
    var rest = path;
    var star: ?struct { pat: ?[]const u8, rest: ?[]const u8 } = null;
    while (true) {
        if (pat) |ps| {
            const p = splitFirst(ps);
            if (std.mem.eql(u8, p.head, "**")) {
                if (p.rest != null) {
                    star = .{ .pat = p.rest, .rest = rest };
                    pat = p.rest;
                    continue;
                }
                if (rest != null) return true;
            } else if (rest) |rs| {
                const s = splitFirst(rs);
                if (matchSegment(p.head, s.head)) {
                    pat = p.rest;
                    rest = s.rest;
                    continue;
                }
            }
        } else if (rest == null) return true;
        const st = star orelse return false;
        const next = splitFirst(st.rest orelse return false).rest;
        star = .{ .pat = st.pat, .rest = next };
        pat = st.pat;
        rest = next;
    }
}

fn matchSegment(pat: []const u8, text: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_pi: ?usize = null;
    var star_ti: usize = 0;
    while (ti < text.len) {
        if (pi < pat.len and pat[pi] == '*') {
            while (pi < pat.len and pat[pi] == '*') pi += 1;
            star_pi = pi;
            star_ti = ti;
            continue;
        }
        if (pi < pat.len) {
            if (matchOne(pat, pi, text[ti])) |next| {
                pi = next;
                ti += 1;
                continue;
            }
        }
        const sp = star_pi orelse return false;
        star_ti += 1;
        ti = star_ti;
        pi = sp;
    }
    while (pi < pat.len and pat[pi] == '*') pi += 1;
    return pi == pat.len;
}

fn matchOne(pat: []const u8, pi: usize, c: u8) ?usize {
    switch (pat[pi]) {
        '?' => return pi + 1,
        '\\' => {
            if (pi + 1 < pat.len) return if (pat[pi + 1] == c) pi + 2 else null;
            return if (c == '\\') pi + 1 else null;
        },
        '[' => if (matchClass(pat, pi, c)) |r| return if (r.matched) r.next else null,
        else => {},
    }
    return if (pat[pi] == c) pi + 1 else null;
}

const ClassMatch = struct { matched: bool, next: usize };

fn matchClass(pat: []const u8, open: usize, c: u8) ?ClassMatch {
    var i = open + 1;
    var negate = false;
    if (i < pat.len and (pat[i] == '!' or pat[i] == '^')) {
        negate = true;
        i += 1;
    }
    var matched = false;
    var first = true;
    while (i < pat.len) {
        if (pat[i] == ']' and !first) return .{ .matched = matched != negate, .next = i + 1 };
        first = false;
        var lo = pat[i];
        if (lo == '\\' and i + 1 < pat.len) {
            i += 1;
            lo = pat[i];
        }
        i += 1;
        var hi = lo;
        if (i + 1 < pat.len and pat[i] == '-' and pat[i + 1] != ']') {
            hi = pat[i + 1];
            if (hi == '\\' and i + 2 < pat.len) {
                i += 1;
                hi = pat[i + 1];
            }
            i += 2;
        }
        if (lo <= c and c <= hi) matched = true;
    }
    return null;
}

const testing = std.testing;

fn ignored(source: []const u8, path: []const u8, is_dir: bool) !bool {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    return isIgnored(try parse(arena.allocator(), "", source), path, is_dir);
}

test "an unanchored pattern matches a basename at any depth" {
    try testing.expect(try ignored("dist\n", "dist", true));
    try testing.expect(try ignored("dist\n", "libs/ts/a/dist", true));
    try testing.expect(try ignored("*.log\n", "a/b/c.log", false));
    try testing.expect(!try ignored("dist\n", "libs/distant", true));
    try testing.expect(!try ignored("*.log\n", "a/b/c.log.txt", false));
}

test "a trailing slash matches directories only" {
    try testing.expect(try ignored("out/\n", "a/out", true));
    try testing.expect(!try ignored("out/\n", "a/out", false));
}

test "a leading or middle slash anchors the pattern to its file's directory" {
    try testing.expect(try ignored("/build\n", "build", true));
    try testing.expect(!try ignored("/build\n", "a/build", true));
    try testing.expect(try ignored("a/*.ts\n", "a/x.ts", false));
    try testing.expect(!try ignored("a/*.ts\n", "a/b/x.ts", false));
    try testing.expect(!try ignored("a/*.ts\n", "z/a/x.ts", false));
    try testing.expect(try ignored(".vuepress/dist\n", ".vuepress/dist", true));
}

test "double-star segments" {
    try testing.expect(try ignored("**/cache\n", "cache", true));
    try testing.expect(try ignored("**/cache\n", "x/y/cache", true));
    try testing.expect(try ignored("a/**/b\n", "a/b", true));
    try testing.expect(try ignored("a/**/b\n", "a/x/y/b", true));
    try testing.expect(try ignored("a/**\n", "a/x/y", false));
    try testing.expect(!try ignored("a/**\n", "a", true));
    try testing.expect(try ignored("**/dist/**\n", "libs/a/dist/x.d.ts", false));
}

test "the last matching rule wins, so a negation re-includes" {
    try testing.expect(!try ignored(".env.*\n!.env.example\n", ".env.example", false));
    try testing.expect(try ignored(".env.*\n!.env.example\n", ".env.local", false));
    try testing.expect(try ignored("!keep.ts\n*.ts\n", "keep.ts", false));
}

test "comments, blank lines, escapes and trailing spaces" {
    try testing.expect(!try ignored("# dist\n\n", "dist", true));
    try testing.expect(try ignored("\\#hash\n", "#hash", false));
    try testing.expect(try ignored("\\!bang\n", "!bang", false));
    try testing.expect(try ignored("dist   \r\n", "dist", true));
    try testing.expect(try ignored("sp\\ \n", "sp ", false));
    try testing.expect(!try ignored("sp\\ \n", "sp", false));
}

test "character classes and question marks" {
    try testing.expect(try ignored("report.[0-9]*.json\n", "report.2024.json", false));
    try testing.expect(!try ignored("report.[0-9]*.json\n", "report.x.json", false));
    try testing.expect(try ignored("[!a]b\n", "cb", false));
    try testing.expect(!try ignored("[!a]b\n", "ab", false));
    try testing.expect(try ignored("f?o\n", "fxo", false));
    try testing.expect(try ignored("[ab\n", "[ab", false));
}

test "a nested file's rules apply under its directory and override its parents'" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rules = try std.mem.concat(a, Rule, &.{
        try parse(a, "", "*.gen.ts\n"),
        try parse(a, "libs/a", "!keep.gen.ts\n/local\n"),
    });
    try testing.expect(isIgnored(rules, "libs/b/keep.gen.ts", false));
    try testing.expect(!isIgnored(rules, "libs/a/keep.gen.ts", false));
    try testing.expect(!isIgnored(rules, "libs/a/sub/keep.gen.ts", false));
    try testing.expect(isIgnored(rules, "libs/a/local", true));
    try testing.expect(!isIgnored(rules, "libs/a/sub/local", true));
    try testing.expect(!isIgnored(rules, "libs/ab/local", true));
}

test "an escaped backslash does not protect a trailing space" {
    try testing.expect(try ignored("foo\\\\ \n", "foo\\", false));
    try testing.expect(!try ignored("foo\\\\ \n", "foo\\ ", false));
    try testing.expect(try ignored("foo\\  \n", "foo ", false));
    try testing.expect(try ignored("foo\\\\\\  \n", "foo\\ ", false));
}

fn repeated(a: std.mem.Allocator, part: []const u8, n: usize, tail: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..n) |_| try out.appendSlice(a, part);
    try out.appendSlice(a, tail);
    return out.items;
}

test "anchored rules match beyond 64 pattern and 256 path segments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const deep = try repeated(a, "d/", 300, "x.zig");
    try testing.expect(try ignored("d/**/x.zig\n", deep, false));
    try testing.expect(!try ignored("e/**/x.zig\n", deep, false));
    try testing.expect(!try ignored("*.zig\n!d/**/x.zig\n", deep, false));
    try testing.expect(try ignored("**/d/x.zig\n", deep, false));

    const long_rule = try repeated(a, "d/", 70, "x.zig\n");
    try testing.expect(try ignored(long_rule, try repeated(a, "d/", 70, "x.zig"), false));
    try testing.expect(!try ignored(long_rule, try repeated(a, "d/", 69, "x.zig"), false));
    try testing.expect(!try ignored(long_rule, try repeated(a, "d/", 71, "x.zig"), false));
    try testing.expect(!try ignored(try std.mem.concat(a, u8, &.{ "*.zig\n!", try repeated(a, "*/", 70, "x.zig\n") }), try repeated(a, "d/", 70, "x.zig"), false));
}

test "many double-star segments match without deep recursion" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stars = try repeated(a, "**/", 100_000, "x\n");
    try testing.expect(try ignored(stars, "x", false));
    try testing.expect(try ignored(stars, "a/b/x", false));
    try testing.expect(!try ignored(stars, "a", false));
    try testing.expect(!try ignored(stars, "a/xa", false));
    try testing.expect(!try ignored("a/**/**\n", "a", true));
    try testing.expect(try ignored("a/**/**\n", "a/b", false));
    try testing.expect(try ignored("a/**/b/**/c\n", "a/b/x/b/c", false));
    try testing.expect(!try ignored("a/**/b/**/c\n", "a/c/b", false));
}
