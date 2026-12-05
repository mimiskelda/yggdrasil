# 0211. Comment ratchet: LuaLS annotations, Rust safety comments and generated fixtures are not counted

- Status: Accepted
- Date: 2026-12-04

## Context

[0160](0160-no-code-comments.md) counts every comment except a shebang, the license header and tool directives, and scans every tracked source file outside `gen/`. Three kinds of comment it still counted are read by tools, not people, or are not hand-written at all:

- LuaLS annotations (`---@class`, `---@field`, `---@param`, ...) give Lua editors their types; the generated Lua clients and `libs/ts/protoc-gen-rex-lua/runtime/exec_rpc.lua` are typed by nothing else.
- Clippy enforces Rust safety comments: `clippy::undocumented_unsafe_blocks` (set to warn in the root `Cargo.toml`, run with `-D warnings`) needs a `// SAFETY:` comment on every `unsafe` block, and `missing_safety_doc` a `# Safety` doc section on every public unsafe function. Deleting them fails `:clippy`.
- Some test fixtures are generator output that a test compares with a fresh run: `libs/ts/protoc-gen-rex-lua/testdata/golden/` (the generator's golden test) and `libs/roc/build-rules/testdata/consumer/gen/` (compared byte for byte with `//proto:generate` output). Their comments come from the generator; deleting them breaks the comparison.

## Decision

This supersedes the list of uncounted comments and the scanned files of 0160; the rest of 0160 stands.

- **Uncounted comments**: a shebang, the license header, tool directives (as in 0160), and:
  - LuaLS annotations in `.lua` files: a comment that starts with `---@`, and the inline `--[[@as ...]]` cast. A `---` comment without `@` is prose and counts.
  - Rust safety comments that clippy enforces: a `// SAFETY:` comment on its own lines (with the `//` lines that directly continue it) when the code after it opens an `unsafe` block or declares an `unsafe` item, and a `/// # Safety` doc section (up to the next `#` heading) on an `unsafe` fn, impl, trait or extern item. Only those lines: the rest of the doc comment counts.
- **Unscanned paths**: generated code, which is the root `gen/` and test fixtures that hold generator output: `libs/<lang>/<name>/testdata/golden/` and `libs/<lang>/<name>/testdata/<fixture>/gen/`. One pattern in `scripts/comment-ratchet.ts` (`GENERATED`) covers all three. A fixture directory takes one of those names only when a test compares it with generator output.

## Alternatives rejected

- Excluding a file by its `DO NOT EDIT` header: a hand-copied file could carry the header, and the consumer fixture's generated TypeScript has none.
- One path exception per fixture: each new golden fixture would need a change to the scanner; a naming rule does not.
- Exempting every Rust doc comment on an unsafe function: only the `# Safety` section is required by clippy.
- Exempting every `---` Lua comment: LuaLS reads `---` prose as a description, but editors need only the annotations for types; the prose is a comment like any other.

## Consequences

- The 172 counted lines under `libs/ts/protoc-gen-rex-lua` and `libs/rust` left the baseline.
- A golden or `gen/` fixture directory under `testdata/` is not scanned; do not put hand-written code there.
- KDL and comments inside embedded strings (such as WAT) are still not scanned, as 0160 says.

## Links

- Issue #872, and #871 (the pass that left these lines)
- [0160](0160-no-code-comments.md)
- `scripts/comments.ts`, `scripts/comment-ratchet.ts`, `.claude/skills/delete-comment/SKILL.md`
