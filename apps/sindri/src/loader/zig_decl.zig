const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

pub const Error = error{ MissingDeclaration, InvalidDeclaration, OutOfMemory };

pub fn parseTree(a: Allocator, source: []const u8) Allocator.Error!Ast {
    return Ast.parse(a, try a.dupeSentinel(u8, source, 0), .{});
}

pub fn publicConst(tree: *const Ast, name: []const u8) Error!Ast.Node.Index {
    var found: ?Ast.Node.Index = null;
    for (tree.rootDecls()) |node| {
        const decl = tree.fullVarDecl(node) orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(decl.ast.mut_token + 1), name)) continue;
        if (decl.visib_token == null or tree.tokenTag(decl.ast.mut_token) != .keyword_const) continue;
        if (found != null) return error.InvalidDeclaration;
        found = node;
    }
    const node = found orelse return if (tree.errors.len > 0) error.InvalidDeclaration else error.MissingDeclaration;
    const decl = tree.fullVarDecl(node).?;
    if (decl.extern_export_token != null or decl.comptime_token != null) return error.InvalidDeclaration;
    const first = tree.firstToken(node);
    const semicolon = tree.lastToken(node) + 1;
    if (tree.tokenTag(semicolon) != .semicolon) return error.InvalidDeclaration;
    for (tree.errors) |e| if (e.token >= first and e.token < semicolon) return error.InvalidDeclaration;
    return decl.ast.init_node.unwrap() orelse error.InvalidDeclaration;
}

pub fn stringList(a: Allocator, tree: *const Ast, node: Ast.Node.Index) Error![]const []const u8 {
    const list = if (tree.nodeTag(node) == .address_of) tree.nodeData(node).node else node;
    var buf: [2]Ast.Node.Index = undefined;
    const items: []const Ast.Node.Index = if (tree.fullArrayInit(&buf, list)) |init|
        init.ast.elements
    else if (tree.fullStructInit(&buf, list)) |init|
        (if (init.ast.fields.len == 0) &.{} else return error.InvalidDeclaration)
    else
        return error.InvalidDeclaration;
    const names = try a.alloc([]const u8, items.len);
    for (items, names) |item, *name| {
        if (tree.nodeTag(item) != .string_literal) return error.InvalidDeclaration;
        name.* = std.zig.string_literal.parseAlloc(a, tree.tokenSlice(tree.nodeMainToken(item))) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidLiteral => return error.InvalidDeclaration,
        };
        if (name.len == 0) return error.InvalidDeclaration;
    }
    return names;
}

pub fn integer(comptime T: type, tree: *const Ast, node: Ast.Node.Index) error{InvalidDeclaration}!T {
    if (tree.nodeTag(node) != .number_literal) return error.InvalidDeclaration;
    return switch (std.zig.parseNumberLiteral(tree.tokenSlice(tree.nodeMainToken(node)))) {
        .int => |v| std.math.cast(T, v) orelse error.InvalidDeclaration,
        else => error.InvalidDeclaration,
    };
}
