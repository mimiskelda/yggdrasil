# Terraform roots get plan, apply and destroy whenever they are missing

- Status: Accepted
- Date: 2026-12-10
- Supersedes: [2026-12-07-terraform-resolver-creates-check-and-plan-targets](2026-12-07-terraform-resolver-creates-check-and-plan-targets.md) (the creation rule for `plan` and `apply`, and "`terraform_destroy` is never created")

## Context

The Terraform plugin created `terraform_plan "plan"` and `terraform_apply "apply"` for a root module only when its directory had none of the Terraform command kinds yet, so that deleting one stuck: `sync` had no other way to know that a workspace did not want a target. `terraform_destroy` was never created. HM-270 asked for `terraform_destroy "destroy"` as a default next to `plan` and `apply`, and for a decision on whether it follows their creation rule. Since [decision `2026-12-10-sync-plugins-declare-their-rules`](2026-12-10-sync-plugins-declare-their-rules.md), a workspace can turn off any default rule with `skip "<rule>"` in the plugin's `sync` block, for the whole scope or for the directories an `in=` glob matches. The owner asked for the ideal behaviour, with earlier decisions superseded where needed, and chose this one (option A of the HM-270 question).

## Decision

- **A root gets `terraform_plan "plan"`, `terraform_apply "apply"` and `terraform_destroy "destroy"` whenever they are missing.** A root is still a module no other module in scope calls. The three rows use the same condition as `terraform_modules_vendor`, `fmt-check`, `fmt` and `validate`: `sync` creates a missing one on every run. The "already set up" check, and the list of kinds it read, is gone.
- **`skip` is the only opt-out.** A workspace that wants no destroy targets writes `skip "terraform_destroy"`; one that wants no command targets in examples writes `skip "terraform_plan" "terraform_apply" "terraform_destroy" in="infra/examples/**"`. A skip leaves existing targets alone, as the sync-plugins record says, so they are then deleted by hand.
- **`destroy` is safe to create by default** for the same reasons as `apply`: it declares `PublishInfo`, so a wildcard (`sindri run //...`) skips it, `sindri run --dry-run` runs `plan -destroy`, and it changes nothing until someone runs that one target by name.
- Names, attributes and deps are unchanged from the superseded record: the default name unless the directory has a target of that kind, nothing created when another target holds the name, only `deps ":<module>"`.

## Alternatives rejected

- **`destroy` under the old rule (only roots not yet set up):** every existing root would never get one, and roots would differ by when they were first synced.
- **`destroy` whenever missing, `plan` / `apply` under the old rule:** two creation rules in one table for targets of the same kind, and the old rule's one benefit (a deletion sticks) now has a better tool in `skip`.
- **Keeping "never create `terraform_destroy`":** the superseded record kept it out because a mistaken run is unrecoverable; `apply` can be just as destructive and already carries the same protections, and a workspace that does not want it now says so once in `WORKSPACE.kdl`.
- **Keeping "a deleted target stays deleted" through the `BUILD.kdl`:** a module that became a root later never got its targets, the absence of a target was a second, invisible source of truth, and a root whose other kinds were all suppressed lost even that. `skip` states the intent in one place.

## Consequences

- Breaking for an existing workspace, on its first `sync` with this plugin: every root gets a `destroy` target, and every `plan` or `apply` deleted by hand from a root comes back (`sync --check` reports them as drift). A module that became a root after it was set up gets all three. To prevent any of it, add the matching `skip` lines (with `in=` where only some directories should go without) before running `sync`.
- A root's existing target of a skipped rule no longer counts for anything; nothing reads "set up" any more.
- The `terraform_destroy` row also declares the rule, so a workspace whose rules lack `terraform_destroy` gets the missing-rule warning instead of an unloadable target.

## Links

- HM-270, HM-269
- [`libs/zig/plugin-terraform/README.md`](../../libs/zig/plugin-terraform/README.md), sections "Format, validate, plan, apply and destroy targets" and "Declared rules and skips"
