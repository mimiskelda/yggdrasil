# Checked-pin cache entries are keyed by the archive URL

- Status: Accepted
- Date: 2026-12-09
- Supersedes: [2026-12-09-go-modules-from-a-plugin-store](2026-12-09-go-modules-from-a-plugin-store.md) (the key of the checked-pin cache)

## Context

A `checked` download is indexed under `cache/pins/checked/<sha256 of the pin and format>` once a check round accepts it, and any later store whose archive carries the same `checked` text and format reuses that blob without the network. The `checked` text is whatever string the plugin chose that occurs in a lock file; nothing ties it to the bytes. Two stores, from the same plugin or from different plugins, can name the same text for different archives. The second then unpacks the first one's blob, its check round rejects it, and the install fails until the entry is dropped and the archive is fetched again. HM-231 (from an automated review) raised this.

## Decision

The checked-pin key is `sha256("sindri-checked-pin-v2\0" ++ length-prefixed(checked text, format, url))`. An entry is reused only for the URL its blob was downloaded from, so a blob a store fetched can serve another store only when that store asks for the same URL, which would have returned the same bytes. The domain moves to `v2`, so entries written under the old key are never read; they age out through `sindri cache gc`.

## Alternatives rejected

- **Adding the plugin module's sha256 to the key:** every plugin release would download every `checked` archive again, and stores of one plugin could still share a text for different archives. The URL alone settles both.
- **Adding the store name:** the same module in two stores of one workspace (or two workspaces sharing the store directory) would be downloaded twice.

## Consequences

- The first install after this change downloads each `checked` archive once more.
- The same module fetched from two mirrors is cached twice.
- The check round still verifies every `checked` archive, from the network or from the index.

## Links

- `apps/sindri/src/engine/package_store.zig` (`checkedPinKey`), `apps/sindri/src/engine/plugin_store.zig`, `apps/sindri/README.md` ("Checked pins").
