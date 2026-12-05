# 0209. Sindri worker-contract platform property

- Status: Accepted
- Date: 2026-12-04

## Context

The worker contract ([0145](0145-sindri-reapi-worker-contract.md)) lists the host tools a REAPI worker must ship to run this repository's actions. Nothing told a scheduler about it, so an action could land on any worker, and one missing `xz` or `git` failed it with an unhelpful tool error. [0159](0159-sindri-execution-platforms.md) gave the build an execution platform whose `WORKSPACE.kdl` properties are sent, sorted, in every remote action's `Command.platform` and `Action.platform`, and said the contract property would become one more `property` line (#767).

## Decision

- **Each platform of this repository's `execution` block sets `property "sindri-worker-contract" "<version>"`.** No engine code adds it: it goes through the execution-platform path of #852, so it is sent only under `--remote-executor`, sorted with the other properties, and never enters local action keys or remote-cache keys. REAPI action digests change once.
- **It is always sent for this repository, with no flag to turn it off.** The contract is the repository's (its rules and tests need the tools), not the engine's, so the workspace that owns it declares it. A workspace that does not want it leaves the line out; a cluster whose workers do not meet the contract should not run these actions, so there is nothing to opt out of here. A scheduler that ignores the property (or lists it `priority`) can still run actions anywhere.
- **The value is a whole-number version, bumped by one when the contract grows,** in the change that adds the requirement. `apps/sindri/README.md`, "Worker contract", keeps a table of which version means which contract; a worker advertises every version it meets. Shrinking the contract needs no bump.
- **One value, checked.** `scripts/worker-contract.test.ts` fails unless every execution platform sets the same value, it is the README table's last row, and the dev cluster's `nativelink-config.json` matches the property `exact` and its worker advertises that value.
- **The dev cluster's image installs the contract's tools** (`git xz-utils curl ca-certificates procps` on `debian:bookworm-slim`), so its worker's advertisement is true.

## Alternatives rejected

- A constant in Sindri merged into every remote action: puts a repository's tool list version into the generic engine, and contradicts 0159.
- A flag or a `WORKSPACE.kdl` switch to stop sending it: removing the `property` line already does that.
- Sending a hash of the tool list: a scheduler matches values `exact`, so a worker could not advertise that it meets several contracts in a readable way, and the README could not name them.

## Consequences

- Any NativeLink scheduler that runs these actions lists `sindri-worker-contract` in `supported_platform_properties`, or it fails matching with `Unknown platform property`.
- Adding a host tool to the contract means editing the README's tool list and table, both `property` lines, and the workers' advertised values; the test catches a partial bump.
- Running the dev cluster natively on arm64 with a disk-backed CAS stays #754.

## Links

- #767, #852, #754, #753; [0145](0145-sindri-reapi-worker-contract.md), [0159](0159-sindri-execution-platforms.md), [0195](0195-sindri-remote-executor-and-cache-client-details.md).
- [`apps/sindri/README.md`, "Worker contract"](../../apps/sindri/README.md#worker-contract).
