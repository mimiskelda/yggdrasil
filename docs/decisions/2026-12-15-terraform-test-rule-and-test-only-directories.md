# terraform_test runs tofu test offline, and a module's tests directory is test-only

- Status: Accepted
- Date: 2026-12-15

## Context

hoddmimir is moving its infrastructure components to OpenTofu modules, each with plan-only `tofu test` files under `tests/` that use `mock_provider`. A mocked provider still needs the real provider plugin for its schema. The build rules had `terraform_fmt_check` and `terraform_validate` but nothing that runs `tofu test`, so every module carried a hand-written `genrule` that mounted the module's provider store and ran a shell script (`fmt -check -recursive`, offline `init`, `tofu test`), and a `run_test` so that `sindri test` selected it (Regent issue HM-473).

Some of those modules keep `.tf` files under `tests/`: a helper module that a `run` block loads with `module { source = "./tests/evaluator" }`, or fixtures. Each directory with Terraform files was a module to the sync plugin, so it got its own `BUILD.kdl` with `terraform_module`, `fmt` and `fmt-check` (and, as a module no other module calls, `plan`, `apply` and `destroy`); its call of `../..` made the module under test "called", so that module lost its own `plan`, `apply` and `destroy`. One port avoided fixtures as `.tf` files for that reason.

## Decision

- **Rule.** `terraform_test` declares `DefaultInfo` and `TestInfo`. It is the same cached, sandboxed, network-blocked action as `terraform_validate`, with the same offline `init` (the module's store as `terraform_providers` when its `terraform_module` defines one, else an empty plugin directory; `modules` for vendored remote modules; the same hint on failure, naming `terraform_test`), followed by `<binary> -chdir=<dir> test -no-color`. Its inputs are the module's files and its own `srcs`; `sync` writes `srcs { glob "tests/**" }`, which takes the test files, the helper modules and the fixtures. It accepts `toolchain` and `binary`, and refuses `providers` as `terraform_validate` does. It does not check formatting.
- **Formatting.** `terraform_fmt_check` also runs `<binary> fmt -check -diff -recursive <dir>/tests` when `<dir>/tests` is among its inputs, and `terraform_fmt` runs `<binary> fmt [args] -recursive <dir>/tests` when the directory exists. `sync` keeps the formatted files under `tests/` (`*.tf`, `*.tofu`, `*.tftest.hcl`) in the `fmt-check` target's `srcs`, as one `glob "tests/**/*<ext>"` per extension found; it returns those files only for a module that has some, so the `srcs` of every other `fmt-check` stay as they are.
- **Test-only directories.** Every directory at or below `<module>/tests`, where `<module>` holds Terraform files, belongs to that module's tests: the plugin makes no `terraform_module` or other target there, its module calls make no dep and no caller, and a lock file there defines nothing. Its files are inputs of the module's `test` and checked by its `fmt-check`. A `tests` directory whose parent has no Terraform files is an ordinary module directory.
- **When sync writes it.** `terraform_test "test"` is created for a module with at least one `*.tftest.hcl` or `*.tftest.json` directly in `tests/` (OpenTofu's default test directory, which `tofu test` reads without recursing) for which `sync` also creates `terraform_validate`: its local calls resolve, its providers are pinned by its own lock file, and its remote modules are vendored. That is wider than "has a lock file": a module that needs only built-in providers runs offline without one. It gets `modules` when its `validate` does. Like the other companions, it is skipped with `skip "terraform_test"`, an existing one is kept under its name, and none is created when another target holds the name `test`.

## Alternatives rejected

- **Test helper directories as packages**, with the module's `test` depending on their `terraform_module`s: they are not reusable modules, their `plan`, `apply` and `destroy` targets are wrong, and their call of the module under test would keep taking that module's own `plan`, `apply` and `destroy` away. A glob enters subpackages anyway, so `tests/**` already makes their files inputs.
- **Formatting the tests inside `terraform_test`**, as the hoddmimir script did: a formatting failure would then be a test failure, and `sindri check` would not see it.
- **Test files beside the module's `.tf` files** (`*.tftest.hcl` in the module directory, which `tofu test` also runs): not read by `sync` and not inputs of the generated target. Modules keep their tests in `tests/`; a target that wants them adds them to `srcs` by hand.
- **Creating `test` for every module with a lock file and a `tests` directory, as the issue first put it**, without the rest of `validate`'s conditions: a module whose `init` cannot run offline would fail its test on every run.

## Consequences

- `terraform_fmt_check` can newly fail on a workspace whose `tests/` files are inputs of the check and badly formatted, which happens after `sync` adds them; that is breaking for the rules release, and the parity goldens of `terraform_fmt_check` and `terraform_fmt` change. `terraform_validate`'s output does not change.
- A workspace that already has `BUILD.kdl` files under a module's `tests/` keeps them, since `sync` never deletes targets: delete them by hand. A module that was "called" only from its tests becomes a root again and gets `plan`, `apply` and `destroy` unless a `skip` covers it.
- Overlay rules built on `sr.terraform` get `testStepsWith`, `offlineInitSteps`, `cachedTestWith`, `fmtSteps` and `rejectProvidersFor`; `fmtCheckSteps` gains the tests step.

## Links

- Regent issue HM-473.
- [2026-12-10-terraform-module-defines-its-provider-store](2026-12-10-terraform-module-defines-its-provider-store.md), [2026-12-10-terraform-roots-get-plan-apply-and-destroy](2026-12-10-terraform-roots-get-plan-apply-and-destroy.md).
- `libs/zig/build-rules/terraform_test.zig`, `libs/zig/sindri-rule/src/terraform.zig`, `libs/zig/plugin-terraform/src/resolve.zig`.
