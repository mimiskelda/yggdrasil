# setup-sindri guidelines

- After a prebuilt hit this action skips installing libcurl headers and the Wasmtime C API, so a job that compiles `apps/sindri` (it links Wasmtime; `WASMTIME_PACKAGES` in `compile-deps.mjs`) itself must pass `compile-deps: always` or list its selections in `compile-for` (`compile-deps.mjs` decides from their `--output=graph` queries). Otherwise the compile fails for a missing library.
- The prebuilt flow it relies on is described in [`apps/sindri/README.md`](../../../apps/sindri/README.md#prebuilt-binaries) and [decision 0004](../../../docs/decisions/0004-sindri-prebuilt-binaries.md).
