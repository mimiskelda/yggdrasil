# kdl

Zero-dependency KDL parser library for Zig, backed by `std.heap.ArenaAllocator`.

## Features

- Nodes with positional arguments, `key=value` properties, and nested `{ ... }` children blocks
- Quoted strings (with escapes), multiline strings (`"""`), raw strings (`#"..."#`), and bare identifiers
- Integers (decimal, `0x`, `0o`, `0b`, `_` separators), floats, booleans (`true`/`false`/`#true`/`#false`), and `null`/`#null`
- Single-line (`//`), nested multi-line (`/* ... */`), and slashdash (`/-`) comments
- Line continuations (`\`), semicolons (`;`), and optional type annotations `(type)`
- Source spans: byte offsets of every node (`span`, `name_span`, `children_span`), argument and property, so a caller can edit the source in place and keep its comments and formatting (`sindri sync` does)

## Usage

```zig
const std = @import("std");
const kdl = @import("kdl");

var doc = try kdl.parse(allocator, source);
defer doc.deinit();

for (doc.nodes) |node| {
    // node.name, node.args, node.properties, node.children
}
```

Parse failures are reported as a specific `kdl.ParseError` (for example
`error.UnterminatedString`, `error.InvalidNumber`, `error.ExpectedNodeName`).
`kdl.parseReporting(allocator, source, &info)` also stores in `info.offset` the
byte offset the error points at (the opening `{` of an unclosed children block,
the start of an unterminated string or comment, the entry that failed);
`kdl.locate(source, offset)` turns an offset into a 1-based line and column
(counted in code points) with the text of that line, and `kdl.describe(err)`
gives a short message for each error.

## Verification

```sh
./sindri run //libs/zig/kdl:test       # unit, corpus round-trip and fuzz tests
./sindri run //libs/zig/kdl:fmt-check
./sindri run //apps/sindri:test        # Sindri depends on this library
```

`src/testdata/` holds copies of the repo's own `WORKSPACE.kdl` and `BUILD.kdl`
files; the tests parse them, round-trip them through a canonical printer and
fuzz them with seeded truncations and byte mutations.

The tests exercise the public API only: `parse`, `parseReporting`, `locate` and the accessors on its result.
