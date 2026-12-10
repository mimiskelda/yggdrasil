# Sindri reads rule declarations with the Zig parser

- Status: Accepted
- Date: 2026-12-09
- Supersedes: [2026-12-08-sindri-rules-in-zig](2026-12-08-sindri-rules-in-zig.md) (only "Read without evaluating": reading `declared_providers` and `protocol_version` as text from a declaration starting a line), [0205](0205-sindri-loader-details.md) (points 4 and 5, and the consequence that `declared_providers` must be a literal at the start of a line)

## Context

Sindri reads a rule's `declared_providers` and the library's `protocol_version` without compiling anything, so that selecting targets by provider stays parse-only. It scraped them from the source text: a line starting `pub const declared_providers =`, then a `.{ ... }` tuple of unescaped string literals and nothing else, and one line `pub const protocol_version = <integer>;`. That rejected valid Zig the compiler and `sindri_rule` accept, such as a type annotation (`pub const protocol_version: u32 = 4;`, `pub const declared_providers: []const []const u8 = &.{"DefaultInfo"};`), a comment inside the list, an escaped character or an indented top-level declaration, and the error told the author only the one form it took. An automated review of Sindri (tracker issue HM-224) reported it.

## Decision

Sindri parses the file with `std.zig.Ast` (no new dependency, still no compile or evaluation) and takes the one top-level `pub const` of that name (`loader/zig_decl.zig`):

- `declared_providers` is an array or anonymous list initializer (`.{ ... }`, `&.{ ... }`, `[_][]const u8{ ... }`, `.{}`), with or without a type annotation, whose items are non-empty string literals; escapes are decoded and comments ignored.
- `protocol_version` is one integer literal that fits a `u32`, with or without a type annotation.
- A second top-level declaration of the name, any other initializer, or a parse error inside the declaration is invalid; a file without the declaration that does not parse is invalid rather than missing, since Sindri cannot tell. Parse errors elsewhere in the file do not stop Sindri from reading the declaration, as before.

## Alternatives rejected

- Widen the text scraper for each new form: every form the compiler accepts would need its own case, and comments and string escapes are exactly what a tokenizer is for.
- Compile or evaluate the rule to read the list: selection must stay parse-only ([0109](0109-sindri-rule-declared-providers.md)).

## Consequences

- Any form `sindri_rule`'s comptime check accepts for a list of literals, Sindri accepts too, and the error names the form expected without "at the start of a line".
- Parsing costs about 20 µs per rule file against about 2 µs for the scraper (66 build rules, ReleaseFast), around 1.3 ms for a process that reads every rule once.
- A computed list (a constant, a concatenation) is still rejected.

## Links

- `apps/sindri/src/loader/zig_decl.zig`, `rule_decl.zig`, `rule_protocol.zig`
