# sync-terraform

The `terraform` resolver for [`sindri sync`](../../../apps/sindri/README.md#sync). It is a Wasm module (resolver protocol v1) that finds Terraform and OpenTofu modules, creates a `terraform_module` target for each, and derives each target's `srcs` and its deps on the local modules it calls. It is pure: Sindri reads the files and passes them in, and the resolver has no disk, network, clock or environment. Design and rejected alternatives: [decision 0229](../../../docs/decisions/0229-terraform-sync-resolver.md); the rule is in [`libs/roc/build-rules`](../../roc/build-rules/README.md#rules).

```kdl
// WORKSPACE.kdl
sync {
    resolver "terraform" wasm="//libs/zig/sync-terraform:wasm" {
        include "infra/**"
    }
}
```

`include` has to cover every module a `source` can name: the resolver sees only the files in scope, so a call of a module outside it produces no dep.

## Pinning a released module

A workspace without these sources pins the module a release carries instead of building it. Every release of `sync-terraform` carries `sync-terraform.wasm` and `sync-terraform.wasm.sha256` ([decision 0222](../../../docs/decisions/0222-pinned-sync-resolver-modules.md)); the sha256 is the first word of the `.sha256` asset:

```kdl
// WORKSPACE.kdl
sync {
    resolver "terraform" url="https://github.com/mimiskelda/yggdrasil/releases/download/sync-terraform-v<version>/sync-terraform.wasm" sha256="<sha256>" {
        include "infra/**"
    }
}
```

To move it to another release, run `sindri pin resolver terraform <version> --from='https://github.com/mimiskelda/yggdrasil/releases/download/sync-terraform-v{}/sync-terraform.wasm'` ([Sindri README, Pin](../../../apps/sindri/README.md#pin)).

## What it reads

`.tf`, `.tofu`, `.tf.json` and `.tofu.json` files, and `BUILD.kdl` files (for the names of existing targets). Variable files (`.tfvars`), lock files (`.terraform.lock.hcl`) and templates are not read. Sindri never enters hidden directories, so the `.terraform` directory of downloaded modules is never seen.

## Modules and targets

- **A module** is a directory that holds at least one `.tf`, `.tofu`, `.tf.json` or `.tofu.json` file, as Terraform defines it. Subdirectories are modules of their own. Root and child modules are not told apart.
- **One `terraform_module` per module.** It is the `terraform_module` in that directory's `BUILD.kdl` named after the directory, else the first `terraform_module` there. If there is none, `sync` creates `terraform_module "<directory name>"` (`"root"` at the workspace root) with one `glob` per extension the module uses (`*.tf`, `*.tofu`, `*.tf.json`, `*.tofu.json`). If another rule's target already has that name, `sync` fails with a conflict, as for the other resolvers: add a `terraform_module` with another name to the `BUILD.kdl` and `sync` keeps it.
- **`sync` keeps its `srcs` in line** with the module's files, as for the other resolvers. A file the module reads that is not Terraform (a `templatefile` template, a policy JSON) is marked `(keep)`: `srcs (keep)"templates/user-data.sh"`.

## Module calls and deps

The parser is not a full HCL parser. It tokenizes the file, skipping comments (`#`, `//`, `/* */`), quoted strings with their `${ }` and `%{ }` templates, and heredocs, and walks the block structure. It reads only top-level `module "<name>" { ... }` blocks and, in each, the first top-level `source` attribute. A `source` inside a nested block, in another block type, or anywhere in a string, comment or heredoc is not seen. `.tf.json` files are read with a JSON parser (`{"module": {"<name>": {"source": "..."}}}`, objects or arrays of them).

| `source` | Dep |
|:--|:--|
| `"./modules/network"`, `"../shared/dns"` | the `terraform_module` of that directory, resolved against the calling module's directory |
| `"hashicorp/consul/aws"`, `"git::https://..."`, `"github.com/..."`, `"https://..."`, `"s3::..."` | none: remote modules are fetched by `terraform init`, not built |
| a local path that leaves the workspace, names a directory with no module files or outside the resolver's scope, or names the module itself | none, as an unresolvable relative import gets none in the other resolvers |
| not a plain string literal (`var.path`, `"./${var.dir}"`, a function call, a heredoc) | none: Terraform itself requires a literal |

An invalid `.tf.json` or `BUILD.kdl` fails `sync` with the file's path; malformed HCL never does, the parser recovers at the next line or block.

## Build and test

```sh
./sindri run //libs/zig/sync-terraform:test        # unit tests (native)
./sindri build //libs/zig/sync-terraform:wasm      # the module, sindri-out/libs/zig/sync-terraform/sync-terraform.wasm
./sindri run //libs/zig/sync-terraform:sync-test   # sync, build and --affected on a fixture workspace
./sindri run //libs/zig/sync-terraform:fmt-check
```

- `src/hcl.zig`: the module-call scanner (HCL and JSON).
- `src/resolve.zig`: modules, targets and deps.
- `src/root.zig`: the JSON protocol.
- `src/wasm.zig`: the exports Sindri calls.
