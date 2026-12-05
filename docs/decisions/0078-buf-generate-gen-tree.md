# 0078. buf_generate writes gen/BUILD.kdl and its deps

- Status: Accepted
- Date: 2026-11-30

## Context

`//gen:tree` (`gen/BUILD.kdl`) is the input of `//proto:generate-check` that holds the committed generated code. Since [0058](0058-sindri-glob-excludes.md) it globs `**`, but its deps on the generated packages (`//gen/lua/*`, `//gen/ts/*`) stayed hand-written, so a new generated package needed a dep there by hand, and a missing one only weakened `--affected` silently.

## Decision

- The generator owns `gen/BUILD.kdl`. `routeGenerated` (`libs/roc/build-rules/buf-generate-routing.ts`) emits it beside the packages, with one dep per `gen/<lang>/<name>` package it routes output into, sorted, one per line. It always emits the file, without `deps` when nothing is generated.
- `isGeneratedPath` no longer exempts `gen/BUILD.kdl`, so `//proto:generate` rewrites it and `-- --check` reports drift in it like any generated file.

## Alternatives rejected

- Deriving the deps with `sindri sync`: its TypeScript resolver derives deps from imports, and `//gen:tree` imports nothing; the generator already knows the packages.
- A CI check that the hand-written deps match the packages: still hand-written, and a second place that knows the package layout.

## Consequences

- A new generated package gets its `//gen:tree` dep from `./sindri run //proto:generate`; a hand edit to `gen/BUILD.kdl` fails `//proto:generate-check`.
- The file's comment and excludes live in the generator; changing them means changing `buf-generate-routing.ts` and regenerating.

## Links

- #361, [0032](0032-buf-build-rules.md), [0058](0058-sindri-glob-excludes.md), `libs/roc/build-rules/buf-generate-routing.ts`, `gen/BUILD.kdl`
