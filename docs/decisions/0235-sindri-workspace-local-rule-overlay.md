# 0235. Sindri overlays workspace-local rules on the base rules, one explicit override per rule

- Status: Accepted
- Date: 2026-12-07

## Context

A consuming workspace takes its rules from one base source: a pinned archive or a `rules_dir` ([0148](0148-sindri-rules-from-a-pinned-archive.md)). hoddmimir issue 1065 (a sub-issue of the packaged rules epic, hoddmimir issue 786) asks for workspace-local rules beside a remote base: rules the base does not have, and a local replacement for one stock rule (for example a `terraform_plan` whose command one service needs changed) without forking the rest. The owner asked for the source to be chosen per rule, defaulting to the remote. Related: hoddmimir issue 838 (consumer-supplied Buf layout and npm policy).

Constraints:

- `sindri sync` resolvers write targets by rule kind (`terraform_module` today), and generated `BUILD.kdl` files name rule kinds, so a replacement must keep the name.
- Every rule compiles against a platform and speaks its protocol (0148 §7). An archive's tree in the store is read-only, and a `rules_dir` is a checkout.
- Workspaces without an overlay must not pay for it: same keys, no extra listing or hashing.

## Decision

**Syntax.** A top-level node in `WORKSPACE.kdl`, next to the base source:

```kdl
rules { http_archive url="..." sha256="..." }
rules_overlay "tools/sindri-rules" {
    override "terraform_plan"
    override "terraform_apply"
}
```

- One base stays (archive, `rules_dir`, or the `--rules-dir`/`SINDRI_RULES_DIR` override, which replaces the base only; the overlay still applies). At most one `rules_overlay`. It needs a base, checked when the rules are resolved so that the override alone can supply it: otherwise "names a `rules_overlay` but no base rules".
- The path is a directory inside the workspace, relative to its root: not absolute, no `..` escape, not `.`. It must be reached without a symlink and must neither contain nor lie inside the base rules directory: either would let a file change under another path than the one `--affected` classifies, or put overlay files into the base's context digest.
- Children: only `override "<rule>"`, one rule name each (lowercase letters, digits, `_`, starting with a letter), no duplicates. The block is optional.

**Overlay contents.**

- Each top-level `<name>.roc` whose name starts with a lowercase letter is a rule.
- A top-level `.roc` file whose name starts with an uppercase letter is a helper module the overlay rules may import (`import Helper`); it is not a rule.
- Dot files and non-`.roc` files are ignored by rule loading; they are ordinary workspace files.
- A `platform` entry is an error: an overlay never replaces the platform or `host.wasm`.
- A symlinked `.roc` file is an error, for the same `--affected` reason.

**Resolution, per rule.** Every rule comes from the base unless listed.

- An overlay rule whose name the base lacks is added.
- An overlay rule with a base rule's name replaces it only when `WORKSPACE.kdl` lists `override "<name>"`.
- Load errors, each naming the rule: a same-named overlay file without the override (``overlay rule 'x' (tools/r/x.roc) has the name of a base rule (...); add `override "x"` ... or rename the file``); an override with no overlay file; an override naming a rule the base does not have (`remove the override line to add ... as a new rule`). Shadowing is never silent.
- Replacement is by name, so sync resolvers and generated `BUILD.kdl` files work unchanged.

**Writing and compiling overlay rules.**

- Overlay rules are written exactly like base rules: header `platform "platform/main.roc"`, `pf.*` platform modules (the base's helpers live there, such as `pf.Bun`, `pf.Cmd`); rules never import other rules.
- Sindri composes a tree in the shared store at `<store>/rules/overlay-<hex>/`: copies of the overlay's `.roc` files and a `platform` symlink to the base root's `platform/`. `<hex>` is a sha256 over a recipe string, the base root's absolute path and every overlay `.roc` file (name, contents). The tree is content-keyed, created once (temporary directory, rename, `.composed` marker), and `sindri cache gc` treats it as any rules tree (least recently used, whole tree). roc compiles overlay rules from there.
- Verified: the Wasm roc produces from the composed tree is byte-identical to compiling the same source inside the base tree.

**Helper scripts.** Overlay rules can use the base's `rule_scripts` mount (unchanged, 0148 §5). They get no mount of their own: files of their own reach actions as ordinary workspace inputs through label attributes the target names, which are declared inputs locally, in the sandbox and under remote execution. Rule compilation is always local and the composed tree lives in the store, so nothing about it reaches a remote worker; compiled Wasm is shared through the remote cache by compile key ([0141](0141-sindri-compiled-rules-in-the-remote-cache.md)).

**Protocol.** Overlay rules compile against the base's platform, so they speak its protocol by construction; the version is read from the base's `platform/Rule.roc` as before (0148 §7). When a base bump breaks an overlay rule, the compile failure reads:
`overlay rule 'terraform_plan' (tools/sindri-rules/terraform_plan.roc) for //infra:plan does not compile against the platform of the base rules (the rules archive pinned in WORKSPACE.kdl, rule protocol 2): update the overlay rule for the base, or pin base rules it supports`, followed by roc's output with the store path rewritten to the overlay directory.

**Cache keys.**

- Base rules keep exactly today's rules context digest (over the base root only) and compile keys. A workspace without an overlay computes nothing new: no cold rebuild, no slowdown.
- An overlay rule's compile key is the usual `sha256(rule source ‖ context)`, with context = `sha256("sindri-rules-overlay-v1\0" ‖ base context digest ‖ each helper module, length-prefixed name and contents)`. Editing one overlay rule changes only its key; editing a helper module changes every overlay rule's key; nothing in the overlay changes a base rule's key.
- The remote rule key (0141) derives from the compile key, so base and overlay results never mix; identical bytes give identical keys and identical Wasm.
- Evaluation keys hash the Wasm digest and actions are keyed on what evaluation outputs, so targets of an untouched kind keep byte-identical action keys with or without the overlay. An overlay edit re-evaluates only that rule's targets, and changes their action keys only if their actions change.

**`--affected`** ([0225](0225-sindri-affected-rules-dir-global-inputs.md)). The overlay is always inside the workspace.

- A changed top-level `<overlay>/<name>.roc` affects the targets whose rule is `<name>` and their reverse dependencies, not everything.
- A change to any other `.roc` file under the overlay (a helper module, or anything nested) is a global input.
- Other files there are ordinary package sources.
- Adding or removing an `override` line is a `WORKSPACE.kdl` change and marks everything, as today. With `--rules-dir`/`SINDRI_RULES_DIR`, everything is affected, as before.

**Visibility.** `sindri query --rules` lists every rule, base and overlay, sorted by name, one line each: `<rule>\t<source>\t<file>`, where source is `base`, `overlay (added)` or `overlay (overrides base)` and file is shown relative to the workspace (the base root path for an archive). `--output=json` prints `[{"rule":..,"source":"base|overlay|override","file":..}]`. It takes no target patterns. `declared_providers` selection ([0109](0109-sindri-rule-declared-providers.md)), `--provides` and `sindri test` read the effective rule's file.

**Other commands.**

- `sindri pin rules` ([0226](0226-sindri-pin-command.md)) still rewrites only the base pin. After fetching the new archive it warns per override the new base no longer has: `warning: rules_overlay overrides 'x', but the new rules have no rule 'x'; loading fails until the override line is removed from WORKSPACE.kdl`.
- `--all-rules` compiles overlay rules too; overridden base rules are compiled from the overlay.

**Several remotes later.** 0148 reserved `repository "<name>" { http_archive ... }`. The extension: `rules` may name several repositories; the base stays the default source of every rule; a per-rule line generalises `override` with a source (`rule "terraform_plan" from="corp"`, or `override "terraform_plan" from="<repository>"`), compiled against that repository's platform with its own context digest, under the same explicit, never-silent contract. The overlay is then the source named by a local directory.

## Alternatives rejected

- **Several complete remote sources chosen per rule, now:** no consumer needs it yet. Every rule needs a platform and a protocol, and mixing platforms across sources needs per-source contexts and a resolution order; the overlay keeps one platform.
- **Implicit shadowing by file name alone:** a base release that adds a rule named like a local one would silently change which rule builds. The explicit `override` makes that a load error.
- **Overriding under a new rule name and editing `BUILD.kdl`:** sync resolvers write targets by rule kind and would rewrite the edits back; every generated `BUILD.kdl` would need editing.
- **A wholesale local fork (`rules_dir` at a copy):** forks every rule to change one, and stops receiving base updates.
- **Attributes on the stock rule for every customisation:** the stock rules cannot anticipate every service, and each knob is protocol surface to maintain.
- **Rewriting the overlay rule's header to an absolute platform path:** authors would see a different file from the one compiled, and error lines would not match.
- **Asking authors to write `platform "../<base>/platform/main.roc"`:** an archive in the store has no stable path.
- **Copying the platform into the overlay:** it drifts from the base and could replace `host.wasm`.
- **A `platform` symlink in the workspace overlay directory:** it pollutes the checkout and is machine-specific.
- **Putting overlay files into the base tree:** an archive's tree is read-only, and a `rules_dir` checkout would be polluted.
- **A second helper-script mount for the overlay:** overlay files are already in the workspace and reach actions as declared inputs; a mount would need its own digest and reserved name.
- **One context digest over all overlay rules:** editing one overlay rule would recompile all of them.

## Consequences

- Overlay helper modules must be capitalised and rule names lowercase.
- A workspace without `rules_overlay` behaves and keys exactly as before.
- The store gains `rules/overlay-<hex>/` trees.
- A base bump can break an overlay rule; the error says which rule and which side to update, and `sindri pin rules` warns about overrides the new base drops.

## Links

- hoddmimir issue 1065 (this work), a sub-issue of hoddmimir issue 786 (packaged rules epic); related: hoddmimir issue 838.
- Decisions [0109](0109-sindri-rule-declared-providers.md), [0141](0141-sindri-compiled-rules-in-the-remote-cache.md), [0142](0142-sindri-prefetch-compiled-rules.md), [0143](0143-sindri-concurrent-rule-compiles.md), [0145](0145-sindri-reapi-worker-contract.md), [0148](0148-sindri-rules-from-a-pinned-archive.md), [0225](0225-sindri-affected-rules-dir-global-inputs.md), [0226](0226-sindri-pin-command.md).
- `apps/sindri/src/loader/workspace.zig` (`parseRulesOverlay`), `src/engine/rules_source.zig` (`loadOverlay`, `composeOverlayTree`, `overlayContextDigest`, `listRules`), `src/roc_host/rule_cache.zig` (`contextFor`), `src/engine/pipeline.zig` (`RulePaths`), `src/engine/rule_decls.zig`, `src/engine/selection.zig`, `src/engine/pin.zig`.
