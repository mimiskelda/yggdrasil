# plugin-terraform

The Terraform / OpenTofu [plugin](../../../apps/sindri/README.md#plugins). It is a Wasm module with two capabilities: `sync` (sync protocol 3), which finds Terraform and OpenTofu modules, creates a `terraform_module` target for each, derives each target's `srcs` and its deps on the local modules it calls, and creates the format, validate, test, plan, apply, destroy and module vendoring targets next to it; and `store` (store protocol 4), which turns a `.terraform.lock.hcl` into an offline provider mirror ([Store](#store)). It is pure: Sindri reads the files and passes them in, and the plugin has no disk, network, clock or environment. Design and rejected alternatives: [decision 0229](../../../docs/decisions/0229-terraform-sync-resolver.md), [decision `2026-12-07-terraform-resolver-creates-check-and-plan-targets`](../../../docs/decisions/2026-12-07-terraform-resolver-creates-check-and-plan-targets.md) and [decision `2026-12-10-terraform-roots-get-plan-apply-and-destroy`](../../../docs/decisions/2026-12-10-terraform-roots-get-plan-apply-and-destroy.md); the rules are in [`libs/zig/build-rules`](../build-rules/README.md#terraform--opentofu).

```kdl
// WORKSPACE.kdl
plugin "terraform" wasm="//libs/zig/plugin-terraform:wasm" {
    sync {
        include "infra/**"
    }
}
```

`include` has to cover every module a `source` can name: the resolver sees only the files in scope, so a call of a module outside it produces no dep.

## Pinning a released module

A workspace without these sources pins the module a release carries instead of building it. Every release of `plugin-terraform` (tags `plugin-terraform-v<version>`, from `2.0.0` on) carries `plugin-terraform.wasm` and `plugin-terraform.wasm.sha256`; until `1.0.0` the library was `sync-terraform`, whose release `sync-terraform-v1.0.0` carries `sync-terraform.wasm` and `sync-terraform.wasm.sha256` ([decision 0222](../../../docs/decisions/0222-pinned-sync-resolver-modules.md)); the sha256 is the first word of the `.sha256` asset:

```kdl
// WORKSPACE.kdl
plugin "terraform" url="https://github.com/mimiskelda/yggdrasil/releases/download/plugin-terraform-v<version>/plugin-terraform.wasm" sha256="<sha256>" {
    sync {
        include "infra/**"
    }
}
```

To move it to another release, run `sindri pin plugin terraform <version> --from='https://github.com/mimiskelda/yggdrasil/releases/download/plugin-terraform-v{}/plugin-terraform.wasm'` ([Sindri README, Pin](../../../apps/sindri/README.md#pin)).

## What it reads

`.tf`, `.tofu`, `.tf.json` and `.tofu.json` files (module calls and the providers a module needs), `.tftest.hcl` and `.tftest.json` files, only to see where a module's tests are ([Tests](#tests)), `BUILD.kdl` files (for the names and kinds of existing targets, and the `dir` of a `terraform_modules_vendor`), `.terraform.lock.hcl` files, only to see that a module has one (below), and `modules.json` files, only to see that a module's remote modules are vendored ([Remote modules](#remote-modules)). Variable files (`.tfvars`) and templates are not read. Sindri never enters hidden directories, so the `.terraform` directory of downloaded modules is never seen. A vendored tree, `<module>/terraform_modules/` (or the vendor target's `dir`), is third-party code: no file in it makes a module, a target, a lock or a dep. Only a directory with Terraform files owns one: a `BUILD.kdl` in a directory without them (the workspace root of a repository whose modules sit below it) hides nothing.

## Modules and targets

- **A module** is a directory that holds at least one `.tf`, `.tofu`, `.tf.json` or `.tofu.json` file, as Terraform defines it. Subdirectories are modules of their own, except those at or below the module's `tests` directory ([Tests](#tests)). Root and child modules are not told apart.
- **One `terraform_module` per module.** It is the `terraform_module` in that directory's `BUILD.kdl` named after the directory, else the first `terraform_module` there. If there is none, `sync` creates `terraform_module "<directory name>"` (`"root"` at the workspace root) with one `glob` per extension the module uses (`*.tf`, `*.tofu`, `*.tf.json`, `*.tofu.json`). If another rule's target already has that name, `sync` fails with a conflict, as for the other resolvers: add a `terraform_module` with another name to the `BUILD.kdl` and `sync` keeps it.
- **`sync` keeps its `srcs` in line** with the module's files, as for the other resolvers. A module's own lock file, `.terraform.lock.hcl` in its directory, is one of them, as a literal (`srcs ".terraform.lock.hcl" { glob "*.tf" }`), so the cached actions of its targets see it and run again when it changes, and the `terraform_module` defines the plugin's provider store from it ([Store](#store)); a lock file in a directory with no module files belongs to no target. A file the module reads that is not Terraform (a `templatefile` template, a policy JSON) is marked `(keep)`: `srcs (keep)"templates/user-data.sh"`.

## Format, validate, test, plan, apply and destroy targets

Next to each `terraform_module` the resolver returns the targets of the [Terraform rules](../build-rules/README.md#terraform--opentofu), each with only `deps ":<module>"`, and `modules` on a `validate` whose module's remote modules are vendored (below; [decision `2026-12-10-terraform-roots-get-plan-apply-and-destroy`](../../../docs/decisions/2026-12-10-terraform-roots-get-plan-apply-and-destroy.md)):

```kdl
// infra/live/BUILD.kdl, a root module that needs no downloaded provider
terraform_module "live" { ... }
terraform_fmt_check "fmt-check" {
    deps ":live"
}
terraform_fmt "fmt" {
    deps ":live"
}
terraform_validate "validate" {
    deps ":live"
}
terraform_plan "plan" {
    deps ":live"
}
terraform_apply "apply" {
    deps ":live"
}
terraform_destroy "destroy" {
    deps ":live"
}
```

| Target | Created for | If you delete it |
|:--|:--|:--|
| `terraform_fmt_check "fmt-check"`, `terraform_fmt "fmt"` | every module | the next `sync` creates it again |
| `terraform_validate "validate"` | a module that, with every local module it calls, needs nothing downloaded, or needs only providers pinned by the module's own lock file and remote modules vendored in its directory (below) | created again while that holds |
| `terraform_test "test"` | a module that gets `validate` and has a test file in `tests/` ([Tests](#tests)) | created again while that holds |
| `terraform_plan "plan"`, `terraform_apply "apply"`, `terraform_destroy "destroy"` | a root: a module no other module in scope calls | created again while it is a root; to keep one away, [skip](#declared-rules-and-skips) its rule |
| `terraform_modules_vendor "modules-vendor"` | a root that, with every local module it calls, calls a remote module, and calls no unresolvable or computed `source` ([Remote modules](#remote-modules)) | created again while that holds |

- **Roots.** A module that is called and also applied directly (a shared module with its own `plan`) is not a root: write its `plan` / `apply` / `destroy` by hand and `sync` keeps them. An example or test directory that calls its module (`examples/basic` with `source = "../.."`) is a root and gets `plan`, `apply` and `destroy`; so does a module whose only callers are outside the resolver's `include`, and a module that becomes a root later (its caller removed). Running them is what changes anything. `sync` creates a missing one on every run, so deleting a target is not how to turn it off: skip its rule in the plugin's `sync` block, for the whole scope or with `in=` for the directories that should not have it (`skip "terraform_plan" "terraform_apply" "terraform_destroy" in="infra/examples/**"`), and then delete the existing targets by hand.
- **`validate` and downloads.** `terraform_validate` runs offline: it finds a provider only in the store its `terraform_module` defines from the module's own `.terraform.lock.hcl` ([Store](#store)), mounted as `terraform_providers` through `deps ":<module>"`, and a remote module only in a vendored tree named by its `modules` attribute ([Remote modules](#remote-modules)). So the resolver creates it for a module that needs nothing downloaded, for one whose downloaded providers its own lock file pins, and for one whose remote modules are vendored in its directory (with `modules`); there is no `WORKSPACE.kdl` `store` node and no `providers` attribute ([decision `2026-12-10-target-defined-plugin-stores`](../../../docs/decisions/2026-12-10-target-defined-plugin-stores.md)):

  ```kdl
  // infra/live/BUILD.kdl, a root module that needs downloaded providers
  terraform_module "live" {
      srcs ".terraform.lock.hcl" {
          glob "*.tf"
      }
  }
  terraform_validate "validate" {
      deps ":live"
  }
  ```

  A lock covers the whole configuration, so a module whose local child modules need providers is covered by its own lock. A module that needs providers and has no lock file of its own gets no `validate` (a child module is covered only through its callers' locks, which do not validate it on its own), nor does one that calls a remote module, directly or through a local module, without `<module>/terraform_modules/modules.json`, and neither does one that calls an unresolvable or computed `source`, calls itself or sits in a call cycle, lock file or vendored tree or not. `modules` is written only when `sync` creates the target; on an existing `validate` it is left as it is. A module needs a download when it uses a provider other than the built-in `terraform` one, found from: the type of each top-level `resource`, `data` and `ephemeral` block (its prefix up to the first `_`: `aws_s3_bucket` needs `aws`, `terraform_data` needs nothing), each `provider "<name>"` block, each entry of `terraform { required_providers { ... } }` (except `terraform` with no object or with `source = "terraform.io/builtin/terraform"`), and each `data` block inside a `check` block. It also needs one when it calls a remote module (a registry, git, HTTP or S3 `source`, any literal that does not start with `./` or `../`), or a module that needs a download; that one is vendored. A call that is neither a remote module nor a local module in scope (a non-literal `source`, a path outside the workspace or the `include`, a directory with no module files), a call of itself and a call cycle cannot be validated at all. A `validate` that exists for a module that later gains a provider stays, and fails in `sindri check` until the module has a lock file of its own: run `tofu providers lock` in the module, commit `.terraform.lock.hcl` and run `sync`, which adds it to the module's `srcs`.
- **Names.** Per kind, the resolver uses the target of that kind named after the default (`fmt-check`, `fmt`, `validate`, `test`, `plan`, `apply`, `destroy`, `modules-vendor`), else the first target of that kind in the `BUILD.kdl`, and keeps its `deps` in line (mark a hand-written dep `(keep)`). Only with none does it create one with the default name, and only if no other target there has that name (a `genrule "fmt"`, or the module itself in a directory called `plan`); otherwise it creates none of that kind and `sync` does not fail.
- **No `toolchain` or `binary`.** The targets use the rules' defaults (`opentofu`, `tofu`). A workspace on HashiCorp Terraform adds `toolchain "terraform"` and `binary "terraform"` to them by hand; `sync` keeps only `srcs` and `deps` in line and leaves other attributes alone. A workspace that replaces `terraform_plan`, `terraform_apply` or `terraform_destroy` with a rule of its own under the same name gets the same targets.
- **Wildcards.** `sindri check //...` runs every `fmt-check` and `validate`, and `sindri test //...` every `test`. `sindri run //...` runs every `fmt` and `plan` (which needs the backend's credentials); `apply` and `destroy` declare `PublishInfo`, so a wildcard skips them, and `sindri run --dry-run //infra/live:destroy` runs `plan -destroy`.

## Declared rules and skips

The plugin answers Sindri's `declare` request with the rules it can emit ([decision `2026-12-10-sync-plugins-declare-their-rules`](../../../docs/decisions/2026-12-10-sync-plugins-declare-their-rules.md)). The companions come from one table in `src/resolve.zig`, which both creates their targets and declares them, so a new companion is one row there:

| Rule | Kind | Default name | When |
|:--|:--|:--|:--|
| `terraform_module` | required | the directory name (`root` at the workspace root) | every directory with Terraform files |
| `terraform_fmt_check` | default | `fmt-check` | every directory with Terraform files |
| `terraform_fmt` | default | `fmt` | every directory with Terraform files |
| `terraform_validate` | default | `validate` | a module whose local module calls all resolve, whose providers are pinned by its own lock file and whose remote modules are vendored |
| `terraform_test` | default | `test` | a module with a test file in its tests directory for which terraform_validate is created |
| `terraform_plan` | default | `plan` | a root module: one no other module in scope calls |
| `terraform_apply` | default | `apply` | as `terraform_plan` |
| `terraform_destroy` | default | `destroy` | as `terraform_plan` |
| `terraform_modules_vendor` | default | `modules-vendor` | a root module that calls a remote module, itself or through its local modules |

A rule the workspace lacks is skipped with a warning (a missing `terraform_module` fails `sync`). To turn a companion off, skip it in the plugin's `sync` block:

```kdl
plugin "terraform" wasm="//libs/zig/plugin-terraform:wasm" {
    sync {
        include "infra/**"
        skip "terraform_destroy"
        skip "terraform_plan" "terraform_apply" "terraform_modules_vendor" in="infra/modules/**"
    }
}
```

- `skip "<rule>"` covers the whole scope; `in="<glob>"` covers the module directories it matches (`infra/modules/**` covers `infra/modules` itself).
- The plugin returns no target of a skipped rule in a directory the skip covers, neither a new one nor one the `BUILD.kdl` already has. An existing target of a skipped rule is left alone, not removed: `sync` treats it as hand-written and no longer keeps its `deps` in line. Delete it by hand to remove it.
- A workspace that does not want destroy targets writes `skip "terraform_destroy"`; one that wants them only for some roots adds `in=`.
- `terraform_module` cannot be skipped: use `exclude` to keep the plugin out of directories.

## Tests

OpenTofu runs a module's `tests/*.tftest.hcl` (and `*.tftest.json`) with `tofu test`, and loads helper modules a `run` block names (`module { source = "./tests/helper" }`). The resolver treats the module's `tests` directory as part of the module's tests ([decision `2026-12-15-terraform-test-rule-and-test-only-directories`](../../../docs/decisions/2026-12-15-terraform-test-rule-and-test-only-directories.md)):

```kdl
// infra/modules/kms-key/BUILD.kdl, a module with tests/key.tftest.hcl and tests/evaluator/main.tf
terraform_module "kms-key" {
    srcs ".terraform.lock.hcl" {
        glob "*.tf"
    }
}
terraform_fmt_check "fmt-check" {
    srcs {
        glob "tests/**/*.tf" "tests/**/*.tftest.hcl"
    }
    deps ":kms-key"
}
terraform_validate "validate" {
    deps ":kms-key"
}
terraform_test "test" {
    srcs {
        glob "tests/**"
    }
    deps ":kms-key"
}
```

- **Test-only directories.** Every directory at or below `<module>/tests` belongs to the module's tests: no `terraform_module` or other target is created there, its module calls (a helper's `source = "../.."`) make no dep and do not make the module a called one, and a lock file there defines nothing. Fixtures may be `.tf` files. A `tests` directory whose parent has no Terraform files is an ordinary module. `sync` never deletes targets, so a `BUILD.kdl` an older `sync` wrote under `tests/` stays until it is deleted by hand.
- **`test`.** Created, with `srcs { glob "tests/**" }` and `deps ":<module>"`, for a module with at least one `*.tftest.hcl` or `*.tftest.json` directly in `tests/` that gets `validate`: its tests need the same offline `init`, and `mock_provider` needs the real provider from the module's own lock file. It gets `modules` when `validate` does. Test files beside the module's `.tf` files are not read; put them in `tests/`. `srcs` are written when the target is created and left alone afterwards.
- **`fmt-check`.** For a module with `.tf`, `.tofu` or `.tftest.hcl` files under `tests/`, `sync` keeps them in the `fmt-check` target's `srcs`, as one `glob "tests/**/*<ext>"` per extension, so its check covers them ([`terraform_fmt_check`](../build-rules/README.md#terraform--opentofu)). The `srcs` of a module's `fmt-check` without such files are left as they are.

## Remote modules

`validate` cannot download a remote module, so the module's remote modules are vendored into the workspace and committed; git history is their pin ([decision `2026-12-07-terraform-remote-modules-vendored`](../../../docs/decisions/2026-12-07-terraform-remote-modules-vendored.md)).

- **Vendoring.** A root whose calls, through its local modules too, reach a remote module gets `terraform_modules_vendor "modules-vendor"`. Run it and commit what it writes: `sindri run //infra/live:modules-vendor` runs `tofu get` with the network and writes the installed modules, with a `modules.json` manifest, to `infra/live/terraform_modules/`. Run it again after changing a `source` or `version`, or to pick up a new upstream release.
- **What `sync` then does.** With `<module>/terraform_modules/modules.json` there, the module's `terraform_module` gets `glob "terraform_modules/**"` in its `srcs` (removed again when the tree is gone), and a created `validate` gets `modules "terraform_modules"`. It copies the manifest into its data directory and runs `init -get=false` offline. Nothing in the vendored tree gets targets of its own.
- **Another directory.** `dir` on the vendor target moves the tree: with `terraform_modules_vendor "modules-vendor" { dir "vendor/tf"; deps ":live" }` in `infra/live/BUILD.kdl`, `sync` looks for `infra/live/vendor/tf/modules.json`, adds `glob "vendor/tf/**"` and writes `modules "vendor/tf"`. The resolver reads the first `terraform_modules_vendor` in the directory's `BUILD.kdl`; a `dir` that does not pass the rule's check (letters, digits, `.`, `_`, `-` and `/`; no empty component, none starting with `.`, none named `node_modules` or `sindri-out`, which Sindri's globs skip) fails `sync`.
- **Stale or partial trees.** A tree that misses a call or no longer satisfies a `version` fails `validate` with OpenTofu's error ("Module not installed", "Module version requirements have changed") and the command to run. A module that changes its remote calls after a `validate` was created keeps that `validate` with its attributes; fix them by hand, or delete the target and run `sync`.
- **Plan and apply** are unchanged: they run `init` in the workspace with the network and fetch the modules themselves.
- **Wildcards.** The vendor target carries `PublishInfo`, so `sindri run //...` skips it, as it skips `apply`.

## Module calls and deps

The parser is not a full HCL parser. It tokenizes the file, skipping comments (`#`, `//`, `/* */`), quoted strings with their `${ }` and `%{ }` templates, and heredocs, and walks the block structure. It reads only top-level `module "<name>" { ... }` blocks and, in each, the first top-level `source` attribute (and, for `validate`, the provider blocks listed above). A `source` inside a nested block, in another block type, or anywhere in a string, comment or heredoc is not seen. `.tf.json` files are read with a JSON parser (`{"module": {"<name>": {"source": "..."}}}`, objects or arrays of them).

| `source` | Dep |
|:--|:--|
| `"./modules/network"`, `"../shared/dns"` | the `terraform_module` of that directory, resolved against the calling module's directory |
| `"hashicorp/consul/aws"`, `"git::https://..."`, `"github.com/..."`, `"https://..."`, `"s3::..."` | none: remote modules are fetched by `terraform init`, or vendored ([Remote modules](#remote-modules)), not built |
| a local path that leaves the workspace, names a directory with no module files or outside the resolver's scope, or names the module itself | none, as an unresolvable relative import gets none in the other resolvers |
| not a plain string literal (`var.path`, `"./${var.dir}"`, a function call, a heredoc) | none: Terraform itself requires a literal |

An invalid `.tf.json` or `BUILD.kdl` fails `sync` with the file's path; malformed HCL never does, the parser recovers at the next line or block.

## Build and test

```sh
./sindri run //libs/zig/plugin-terraform:test        # unit tests (native)
./sindri build //libs/zig/plugin-terraform:wasm      # the module, sindri-out/libs/zig/plugin-terraform/plugin-terraform.wasm
./sindri run //libs/zig/plugin-terraform:sync-test   # sync, build and --affected on a fixture workspace
./sindri run //libs/zig/plugin-terraform:fmt-check
```

- `src/hcl.zig`: the module-call scanner (HCL and JSON).
- `src/resolve.zig`: modules, targets and deps.
- `src/root.zig`: the JSON protocol (`declare` and `resolve`).
- `src/wasm.zig`: the exports Sindri calls, through [sindri-plugin](../sindri-plugin/README.md).

## Store

A [`terraform_module`](../build-rules/README.md#terraform--opentofu) whose `srcs` hold its own `.terraform.lock.hcl` defines a store of this plugin from it, identified by the module target's label, which turns the lock into an OpenTofu filesystem mirror; its `terraform_validate` mounts it as `terraform_providers` (`$SINDRI_TOOLCHAIN_TERRAFORM_PROVIDERS`) through `deps ":<module>"` ([decision `2026-12-10-terraform-module-defines-its-provider-store`](../../../docs/decisions/2026-12-10-terraform-module-defines-its-provider-store.md)). The plugin node must be named `terraform`, and needs no child for it:

```kdl
// WORKSPACE.kdl
plugin "terraform" url="https://github.com/mimiskelda/yggdrasil/releases/download/plugin-terraform-v<version>/plugin-terraform.wasm" sha256="<sha256>"
```

- **What it reads.** One lock file, the module's own: each `provider "<host>/<namespace>/<type>"` block of the lock: `version` and its `zh:` and `h1:` hashes. Comments and other attributes are skipped; a malformed lock fails the store with its path and line.
- **Rounds.** Round 0 fetches each provider host's service discovery document (`https://<host>/.well-known/terraform.json`); round 1 fetches `<providers.v1><namespace>/<type>/<version>/download/<os>/<arch>` for the execution platform (Zig's `macos`/`aarch64` become `darwin`/`arm64`, `x86_64` becomes `amd64`); the reply then lists each provider's zip by `download_url` and `shasum`, unpacked into `<host>/<namespace>/<type>/<version>/<os>_<arch>/`. No host is built in: each comes from the lock. A loopback host (`127.0.0.1[:port]`, `localhost`) is discovered over http, for tests.
- **Verification.** A `shasum` that is not one of the provider's `zh:` hashes fails: `provider <address> <version>: <lock> has no zh: hash for <os>_<arch>; run `tofu providers lock -platform=<os>_<arch>` (add every platform you build on) and commit the lock`. After Sindri unpacks the zips, the check round computes each provider's `h1:` (Go's dirhash) and fails the same way when the lock lacks it, because OpenTofu needs it to load the provider. Sindri itself refuses any archive whose sha256 the lock does not contain.
- **Errors.** A registry without the platform (404), a non-200 status, a discovery document without `providers.v1` or a malformed download response fails naming the provider or host and the URL.

