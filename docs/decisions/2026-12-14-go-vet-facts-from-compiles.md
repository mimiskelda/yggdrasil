# Go vet facts come from each package's compile

- Status: Accepted
- Date: 2026-12-14
- Supersedes: [2026-12-14-go-rules-compile-per-package](2026-12-14-go-rules-compile-per-package.md) (its rejection of passing analysis facts between packages)

## Context

Since per-package compiles ([2026-12-14-go-rules-compile-per-package](2026-12-14-go-rules-compile-per-package.md)), `go_vet` vets a package against its direct imports' export data with an empty `PackageVetx`, so analyzers that read facts about other packages lost their findings: a call to a printf wrapper defined in another package with a bad format passed vet (HM-371). `go vet` runs `go tool vet` with `VetxOnly` on every dependency, the standard library included, writes each package's facts (`.vetx`) and hands each package its direct imports' facts, which carry their own dependencies' facts. rules_go's nogo does the same per `go_library`.

Sindri runs every action of every target it evaluates, in order within a target, and a dependent waits for all of a dep target's actions. So a separate facts action in `go_library` would run on every build anyway and lengthen the chain every dependent waits on.

## Decision

- **`go_library`** writes `<package>/<name>.vetx` from its compile action: the builder runs `go tool vet` with `VetxOnly` over the package's non-test files alongside `go tool compile`, against the same export data, with its direct imports' facts (`-vetx`, `-ext-vetx`, `-std-vetx`). `GoPackageInfo` gains `vetx`.
- **`go_workspace`'s standard library action** also writes `<name>.std.vetx.tar`, the facts of every standard library package (vetted in import order from the export data it just compiled, as `go vet` does). It adds about 3 s on 46 cores, once per toolchain.
- **The third-party action** writes `<path>.vetx` beside each import path's export data and archives, from a `VetxOnly` run per package of the closure after its compile; `GoThirdPartyInfo` gains `vetx:<path>`.
- **`go_vet`** passes its direct imports' facts (workspace, third-party and standard library) in `PackageVetx`; the external test package gets the internal test package's facts from the internal vet run of the same action, as `go vet` does.
- A `VetxOnly` run succeeds on a type error (the compile reports it) and writes empty facts.

`TestVetSeesPrintfWrappersOfAnotherPackageThroughItsFacts` (`//libs/zig/sindri-rule:go-builder-check`) compiles a package with a printf wrapper and vets a package that calls it with a bad format: vet passes without the facts and fails with them. Two compiles of the same package give the same facts file, so an unchanged package keeps its dependents cached.

## Alternatives rejected

- **A separate facts action in `go_library`:** it would run on every build regardless (the engine runs every action of a target) and, chained after the compile, delay every dependent's compile; inside the compile action it runs concurrently with `go tool compile`.
- **Facts in `go_vet` targets:** a `go_vet` target does not depend on its imports' `go_vet` targets, so they cannot feed each other.
- **Skipping standard library facts:** `go vet` computes them, and they cost one cached action per toolchain.

## Consequences

- A dependent's compile now also reads its imports' facts, so a change to a package that changes its facts but not its export data re-runs its importers' compiles; facts follow from the code the export data describes, so this is rare.
- The gap left by an external test that imports a workspace package which itself imports the package under test (vetted against that package's ordinary export data, not a test-variant recompile) stays.

## Links

- HM-371; HM-367 and [2026-12-14-go-rules-compile-per-package](2026-12-14-go-rules-compile-per-package.md).
