# Sync plugins declare their rules, and the workspace can skip them

- Status: Accepted
- Date: 2026-12-10
- Supersedes: [0034](0034-sindri-sync-resolvers.md) (the `files` request of point 3), [2026-12-07-sindri-plugins-sync-and-store](2026-12-07-sindri-plugins-sync-and-store.md) (the sync capability at protocol 1, and `sync` holding only `include` and `exclude`)

## Context

`sindri sync` wrote every target a plugin returned without looking at the workspace's rules. A workspace that declared the Terraform plugin but had no `terraform_apply` rule got a `terraform_apply "apply"` target; `sync --check` passed, and the first command that loaded the package failed with `no rule 'terraform_apply' for target ...`. A workspace could not turn off a plugin's default targets either: the `sync` block took only `include` and `exclude`, the resolve request carried only files, and the rules a plugin could emit were private to it (Terraform's `companions` table). HM-269 asked for the complete design, with a protocol bump, breaking changes and superseded records all acceptable, and explicitly not an engine-only filter on the plugin's reply.

## Decision

**Sync protocol 2.** The `sync` capability is `2` in the `sindri_plugin` handshake; the handshake itself (`sindri_plugin` protocol 1) and the `store` and `affected` capabilities do not change. Sindri speaks only protocol 2 and rejects a protocol-1 plugin with the message it already gives (`offers sync protocol 1, but this Sindri speaks sync protocol 2; update the plugin`).

**A `declare` request replaces `files`.** Sindri's first `sindri_resolve` call is `{"protocol": 2, "request": "declare", "stores": [...]}`, and the plugin answers with everything it can do:

```json
{"protocol": 2,
 "files": ["**/*.tf", "**/BUILD.kdl"],
 "rules": [
   {"rule": "terraform_module", "kind": "required", "when": "every directory with Terraform files"},
   {"rule": "terraform_apply", "kind": "default", "name": "apply", "when": "a root module that is not set up yet"},
   {"rule": "rust_deps", "kind": "existing", "when": "a rust_deps target the root BUILD.kdl declares"}
 ],
 "options": [{"name": "example", "type": "string", "about": "what it does"}]}
```

- `kind` is one of three. `required`: a rule the plugin cannot work without, the source group other targets import through (`terraform_module`, `ts_library`, `rust_library`, `go_library` and `go_workspace`, which every Go target depends on). `default`: a target the plugin creates by default. `existing`: a rule the plugin only maintains, for targets the `BUILD.kdl` already has.
- `name` is the default target name, given when there is one (a `default` rule's companion name; a source group's name comes from the code). `when` says, for a person, when the plugin emits it.
- `"rule": "*"` with `kind: "existing"` declares that the plugin maintains targets of any rule that already exist (plugin-typescript's pass-through targets). It is the only wildcard.
- `options` lists the options the plugin accepts: a name, a `type` (`string`, `strings` or `bool`) and an `about` line. None of the four plugins declares one yet; the field and its validation exist so that the first one needs no protocol change.

**The `sync` block is typed and checked against the declaration.**

```kdl
plugin "terraform" wasm="..." {
    sync {
        include "infra/**"
        skip "terraform_destroy"
        skip "terraform_apply" "terraform_plan" in="infra/modules/**"
        option "example" "value"
    }
}
```

`skip` takes one or more rule names and an optional `in=`, one workspace-relative glob of package directories (as `include` matches them: `infra/modules/**` covers `infra/modules` itself); without `in=` the skip covers the whole scope. `option "<name>" <value>...` sets a declared option. `WORKSPACE.kdl` parsing checks the syntax; once the plugin has answered `declare`, Sindri checks the rest and fails `sync`, naming the plugin, for a skip of a rule the plugin does not declare, a skip of a `required` rule (use `exclude` to keep a plugin out of directories), an option it does not declare, an option given twice, or a value of the wrong type. A skip naming a rule only the `*` declaration covers is accepted.

**One effective skip set per plugin, computed before resolving.** Sindri lists the workspace's rules (the base rules plus the [overlay](0235-sindri-workspace-local-rule-overlay.md), as `sindri query --rules` does) and compares them with the declaration:

- a `required` rule the workspace does not provide fails `sync`: no target of that plugin could load, and the targets other plugins import through would be missing;
- a `default` rule it does not provide is skipped in the whole scope with a warning on stderr naming the plugin and the rule, and saying both fixes (add the rule, or add `skip "<rule>"` to the plugin's `sync` block);
- an `existing` rule it does not provide is skipped silently: the plugin would create nothing, and a `BUILD.kdl` that already has such a target fails to load with or without `sync`;
- a rule skipped in config is skipped silently, whether or not the workspace has it.

**The plugin receives the skip set and applies it.** The resolve request is `{"protocol": 2, "request": "resolve", "files": [...], "stores": [...], "skip": [{"rule": "terraform_apply", "in": ["**"]}], "options": {"example": "value"}}`, with one `skip` entry per skipped rule and every glob it is skipped in (`**` for the whole scope). `skip` and `options` are always present. The plugin neither returns a skipped target nor points a dep at one, and logic that reads existing targets (Terraform's "this module is already set up") reads the `BUILD.kdl` as it is. `sindri-plugin`'s `sync` module holds the request and declaration types and `Skips.has(rule, dir)`, with Sindri's glob matcher, so every plugin matches `in` the same way.

**Sindri verifies the reply.** A target whose rule the plugin did not declare, or whose rule is skipped in its directory, fails `sync` naming the plugin, the target and the rule. A target of an `existing` rule (or one only `*` covers) that the `BUILD.kdl` does not already have fails `sync` too. So `sync` never writes a target that cannot load, and a plugin that ignores the skip set is caught instead of trusted.

**A skip leaves existing targets alone.** A target of a skipped rule that is already in a `BUILD.kdl` is neither removed nor maintained: the plugin does not return it, so `sync` treats it as hand-written. Delete it by hand to remove it. `sync` has never deleted a target, and a skip is a statement about what `sync` creates, not about what the author wrote.

**A workspace with no rules source cannot run `sync`.** Without `rules_dir`, a `rules` archive or `--rules-dir`, no target loads, so there is nothing to check the declarations against and nothing `sync` could write correctly; `sync` fails and says how to add one.

**`sync --check` stays about drift.** Warnings print to stderr and never fail `sync` or `sync --check`. `sync --strict` (with or without `--check`) prints them and then fails before any plugin resolves.

**Landing.** The `./sindri` launcher compiles Sindri from source whenever its sources differ from a released binary, so CI and every branch run the new engine. This repository's `WORKSPACE.kdl` builds all three of its sync plugins from labels (`wasm="//libs/zig/plugin-...:wasm"`), so CI's `sync --check` pairs the new engine with the new plugins; no released module speaks the old protocol here. A workspace that pins released modules by `url=` and `sha256=` (hoddmimir) moves in one change: a Sindri release and a release of each sync plugin it uses, then `sindri pin plugin` for each. Mixing them fails `sync` at the handshake with a message saying which side to update.

## Alternatives rejected

- **An engine-only filter on the plugin's reply** (drop targets whose rule the workspace lacks): the plugin's own output would no longer be consistent: a dropped target can still be a dep of another one, and a plugin's "already set up" logic would decide on targets that will never be written. The owner rejected it.
- **Declaring the rules in the `sindri_plugin` handshake:** the handshake is shared by every capability and is answered for `store` and `affected` too; the rules belong to the sync capability, and the `files` request was already the sync declaration step. Merging them into `declare` adds no call.
- **Treating a missing `default` rule as an error:** a workspace that lacks one optional rule (no `rust_clippy`) would be unable to sync anything; a warning with two fixes keeps it working, and `--strict` makes it an error where that is wanted.
- **Warning for missing `existing` rules:** every workspace without, say, `rust_deps` would see a warning for a target it never had.
- **Allowing a skip of a `required` rule, or a per-directory one:** the plugin's other targets depend on it; `exclude` already keeps a plugin out of directories.
- **Removing an existing target when its rule is skipped:** `sync` would delete hand-reviewed targets on a config edit, and a missing rule (the warning case) would delete targets that the author must fix anyway.
- **Running `sync` without a rules check when the workspace has no rules source:** it would write targets that cannot load, the bug this change fixes.
- **Letting the engine resolve `in=` globs to concrete directories:** packages are known only after resolving; sending the globs, with a shared matcher in `sindri-plugin`, keeps one meaning.
- **Untyped options passed through as raw KDL:** a misspelt option would be ignored silently, the same failure as a misspelt skip.

## Consequences

- Breaking for downstream workspaces: Sindri and every sync plugin are released and pinned together; a `sync` block with any child other than `include`, `exclude`, `skip` and `option` is still rejected; a workspace with no rules source can no longer run `sync`; and a plugin's default target whose rule the workspace lacks is no longer written (a warning names it).
- Making Terraform's `terraform_destroy` a default (HM-270) is one row in the plugin's `companions` table, which also produces its declaration.
- A third-party plugin implements `declare` and applies `skip`; Sindri checks the rest.

## Links

- HM-269 (this change), HM-270 (a `terraform_destroy` default)
- [`apps/sindri/README.md`](../../apps/sindri/README.md), sections Plugins and Sync
- [`libs/zig/sindri-plugin/README.md`](../../libs/zig/sindri-plugin/README.md)
