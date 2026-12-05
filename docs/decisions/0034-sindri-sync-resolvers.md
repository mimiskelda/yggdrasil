# 0034. Sindri sync: Wasm resolver plugins derive `BUILD.kdl` deps, `(keep)` marks what stays

- Status: Accepted
- Date: 2026-11-29

## Context

Every `BUILD.kdl` lists deps that the sources already state (imports, `package.json` dependencies), so each dependency is written twice and drifts. #275 asks for `sindri sync`, which derives deps (and missing targets) from the code the way Gazelle (Bazel) and `tailor` (Pants) do. The graph stays static and readable and rules stay pure and unchanged. The owner settled the shape in #275; #276 settled the open points below.

## Decision

1. **The command (owner).** `sindri sync [patterns] [--check]` takes the same patterns as `build` and `run`, and defaults to `//...`. `--check` writes nothing, prints what would change and exits 1 on drift. `sync` never runs implicitly from `build`, `run` or `query`.
2. **Opt-in plugins (owner).** Resolvers are declared in `WORKSPACE.kdl` as `sync { resolver "<name>" wasm="..." { include ...; exclude ... } }`, and one that is not declared never runs. The resolvers this repository ships use the same interface a third party would. Each is a Wasm module run in the Wasmtime host that runs rules.
3. **A pure contract (owner), versioned (resolver protocol v1).**
   - The guest exports `sindri_resolve`. A `files` request returns the globs of the files it wants.
   - Sindri reads the files those globs and the declared `include`/`exclude` select, and passes their paths and contents in a `resolve` request.
   - The resolver returns, per package directory, the targets that should exist: rule, name, srcs, globs, `provides` keys and deps. A dep is either `{"import": key}` or `{"dir", "name"}`, and Sindri maps both to labels.
   - The only host import is `sindri.rule_error`; every other import traps, so a resolver has no disk, network, clock or environment. The rule protocol is separate and unchanged.
   - The contract is specified in `apps/sindri/src/engine/sync.zig` and in the README.
4. **Keep and opt-out markers are KDL data, not comments (owner, option (a) of both questions).**
   - `deps (keep)"//:bun-workspace"` keeps a hand-written dep.
   - `(keep)ts_library "x" { ... }` leaves that target alone.
   - `package { sync #false }` opts the whole `BUILD.kdl` out.
   - Deps inside a `select` block are never removed.
   - Any other annotation on a target or a dep (a misspelt `(kep)`) fails `sync` and `sync --check` instead of being ignored.
5. **The rewriter edits by byte span.** `libs/zig/kdl` drops comments and has only a canonical printer, so its nodes and entries now record source spans (`span`, `name_span`, `children_span`). `sync` splices the source at those offsets:
   - It removes a stale arg, appends new deps after the last kept one in label order, and adds a `deps` line or appends a target where needed.
   - Everything it did not derive stays byte-identical.
   - The output is a pure function of the sources and the existing file, and a second run changes nothing.
6. **Where the Wasm comes from.** `wasm=` is a workspace-relative `.wasm` path or the label of a target whose one `.wasm` output is the module. A label is built through the normal pipeline, so it is cached like any action. The module's bytes go to the CAS, and its Cranelift compile is cached under `.sindri/cache/modules`, as for rules.
7. **Resolver language.** Any language that compiles to a wasm32 module with these exports works. Rules are Roc, but a resolver parses source text. The test resolver (`apps/sindri/src/engine/testdata/sync_fixture_resolver.zig`) is Zig built for `wasm32-freestanding`, and that is the suggested choice for #277.
8. **`--affected`.** `sync` is a command, not a target, so it has no affected set. The `sync` block in `WORKSPACE.kdl` is ignored when deciding whether `WORKSPACE.kdl` changed, like `tags`, because it changes no target's build. CI runs `sindri sync --check` unconditionally. A target's `BUILD.kdl` edits mark it affected as usual.

## Alternatives rejected

- **File contents in the rule input**, where a rule reads its `srcs` and returns extra deps (owner): analysis would become two-phase.
- **Engine-side resolvers in Zig**, like `bun.lock` behind `bun_packages` (owner): not extensible without changing Sindri.
- **An executable resolver, JSON over stdin and stdout** (owner): rejected for now because it could reach the disk and network. It may be added later.
- **A trailing `// keep` comment, Gazelle style** (owner, option (b)): it keeps every dep on that line and needs a comment-aware parser.
- **A separate `keep_deps "..."` child** (owner, option (c)): it splits one dep list in two and adds an attribute name that rules would see.
- **Opt-out only through the resolver's `exclude`** (owner, option (b)): the opt-out would live away from the file it affects.
- **A `// sindri:sync off` comment** (owner, option (c)): it is not KDL data, so the loader cannot validate it.
- **Regenerating a whole `deps` node, or the whole file, canonically:** it would drop comments and formatting inside nodes that `sync` did not derive.
- **Removing only the deps an earlier run added**, with no marker: it needs state that is not in the file, so a fresh clone would behave differently.

## Consequences

- Once a resolver manages a target, any dep it does not derive must be marked `(keep)` or it is removed. Adoption (#278) has to mark deps such as `//:bun-workspace`, or have the resolver return them.
- An import that nothing `provides` is skipped silently, as a third-party package is. A typo in an import key shows up as a missing dep, not as an error.
- Two resolvers that return the same target, or two targets that provide the same key, fail `sync`. So does a target whose rule kind differs from the resolver's.
- `srcs` and `globs` are written only when a target is created. Later srcs changes stay manual.
- The TypeScript resolver (#277) and adoption in this repository (#278) follow.

## Links

- #275, #276, #277, #278.
- [`apps/sindri/README.md`](../../apps/sindri/README.md#sync), `apps/sindri/src/engine/sync.zig`, `apps/sindri/src/engine/sync_runner.zig`.
