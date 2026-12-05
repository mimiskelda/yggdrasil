# 0208. Rule output encoder: `append`, not `List.concat`, for optional keys

- Status: Accepted
- Date: 2026-12-04

## Context

Pull request #857 (issue #849, decision [0159](0159-sindri-execution-platforms.md)) added `exec : [Any, Target]` to `Rule.Action` and `Rule.RunSpec`. Every small rule's Wasm grew by about 12.7 KB (`genrule` 130,632 to 143,436 bytes), and the benchmark gate's `rule-change-analysis` scenario went from 57.1 to 63.7 MiB peak RSS, with `rule_compile` up 14.6%. The bisect on #849 put the growth on the record field itself. Issue #865 asked why, and whether every later field pays it again.

Measured with Roc 0.1.0, `roc build --no-cache --target=wasm32` (the default `--opt=speed`, as Sindri runs it). `--debug` builds keep the function names:

- The function count does not change (110 functions in `genrule`). The whole growth is in one function, the Zig builtin `roc_builtins_list_concat`, which goes from 2,533 to 14,191 bytes. Every other function changes by a few bytes.
- The field is not the cause. The cause is the encoder: `action_json` and `run_spec_json` added the optional key with `[...].concat(exec_members(exec))`, a `List.concat` over `(Str, JsonValue)` elements. Before #857, the only `List.concat` reachable from a small rule was over `List(U8)` (the JSON writer).
- Any `List.concat` over elements with a reference count makes the builtin about 14 KB: a single `["/bin/sh", "-c"].concat([cmd])` in `genrule` on the fixed encoder gives 143,648 bytes and the same 14,191-byte `list_concat`. The same concat over `List(U64)` costs about 650 bytes. It is a one-time step per rule, not a cost per call site or per field. The `--opt=speed` build inlines the element reference counting into the builtin; with `--opt=size` the builtin is 240 bytes.
- Rules that already reach such a concat (through `Action`, `Bun`, `Rust` or `Zig`) had paid the step before #857. Only the nine rules that had not grew by about 12.7 KB: `genrule`, `run_binary`, `run_test`, `github_release_asset`, `npm_publish`, `ts_library`, `rust_library`, `zig_library` and `zig_binary`.

Field costs, measured on `genrule` with the fix below (130,839 bytes):

| Change | `genrule` bytes | Cost |
| --- | --- | --- |
| Before #857 (838491f2) | 130,632 | |
| #857 as merged (`concat` encoder) | 143,436 | +12,804 |
| #857 with the `append` encoder | 130,839 | +207 |
| A second `Exec` field on `Action` and `RunSpec`, not encoded | 130,825 | -14 |
| The same second field, encoded with `append` | 131,010 | +171 |
| A field on `Output`, not encoded | 130,869 | +30 |

Wasm bytes per rule before #857 (838491f2), with #857 and with the fix:

| Rule | Before #857 | #857 | Fix |
| --- | --- | --- | --- |
| `genrule` | 130,632 | 143,436 | 130,839 |
| `github_release_asset` | 126,524 | 139,286 | 126,564 |
| `npm_publish` | 125,846 | 138,598 | 125,886 |
| `run_binary` | 112,218 | 124,983 | 112,258 |
| `run_test` | 117,924 | 130,686 | 117,964 |
| `rust_library` | 106,170 | 118,844 | 106,170 |
| `ts_library` | 106,170 | 118,844 | 106,170 |
| `zig_binary` | 106,170 | 118,844 | 106,170 |
| `zig_library` | 106,170 | 118,844 | 106,170 |

The other 42 rules changed by 36 to 4,734 bytes with #857 and by 0 to 4,854 bytes with the fix; they had paid the `list_concat` step already. Across all 51 rules, the total Wasm was 11,813,878 bytes before #857, 11,965,230 after it and 11,856,543 with the fix. The remaining 42,665 bytes are the execution-platform code itself (`Target.on_target`, the `Action` builder), mostly in the large rules.

## Decision

`Rule.roc` encodes the optional `exec` key with `with_exec`, which returns the member list unchanged for `Any` and appends `("exec", "target")` for `Target`. It does not call `List.concat`. The JSON is byte-identical, so neither action keys nor the rule protocol version change.

A record field on the protocol records costs nothing measurable. What costs about 12 KB per rule is the first `List.concat` over refcounted elements (strings, records, tag unions) that a rule can reach. Code in `Rule.roc`, which every rule links, avoids such a concat; use `append`, a literal list or a `match` that returns whole lists instead.

## Alternatives rejected

- One generic key/value encoder for all protocol records (issue #865, question 3): the cost was never per field or per record shape, so it would not recover anything.
- Building rules with `--opt=size`: it shrinks `list_concat` but makes other builds larger (a three-line repro app grows from 13,740 to 36,913 bytes), and it is a Sindri compile-flag change that this issue does not need.

## Consequences

- The nine small rules are back to between 0 and 207 bytes above their size before #857 (`genrule` +207, four others +40, four identical).
- A later protocol field that is optional on the wire is encoded the same way. A rule that needs `List.concat` over strings pays the step once, and it is shared with every other concat in that rule.
- The size of `list_concat` under `--opt=speed` is Roc compiler behaviour. The reproduction (a platform `rule : List(U8) -> List(U8)` and an app whose body is `Str.join_with([Str.from_utf8_lossy(input)].concat(["x"]), ",").to_utf8()`: 25,857 bytes with `concat`, 13,740 with `append`) is in the completion notice of #865 for the owner to report upstream.

## Links

- Issue #865, issue #849, pull request #857, decision [0159](0159-sindri-execution-platforms.md).
- `libs/roc/build-rules/platform/Rule.roc` (`action_json`, `run_spec_json`, `with_exec`).
