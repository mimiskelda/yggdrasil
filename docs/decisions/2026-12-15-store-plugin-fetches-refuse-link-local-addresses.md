# Store plugin fetches refuse link-local addresses and https downgrades

- Status: Accepted
- Date: 2026-12-15

## Context

A store plugin chooses the URLs Sindri fetches: up to 4 fetch rounds of 64 URLs each, whose bodies (up to 1 MiB) it reads and may use to choose the next round's URLs, and the archive URLs of its plan. Redirects are followed. A malicious or compromised plugin could therefore use Sindri to read endpoints on the build machine's network, such as a cloud metadata service at `169.254.169.254` that hands out credentials. The plugin is pinned by sha256 in `WORKSPACE.kdl` by the owner and already writes executable files into its store, so this is hardening, not a security boundary. A lockfile can also steer a plugin (plugin-terraform takes its registry host from the lock file).

Plugins and tests legitimately fetch from `http://127.0.0.1` registries, and private registries on RFC 1918 addresses are a normal setup.

## Decision

The `Fetcher` used for a store plugin's fetch rounds and for its plan's archives sets `refuse_link_local`. With it, Sindri refuses to connect to `169.254.0.0/16` and `fe80::/10`, including the IPv4-mapped IPv6 form `::ffff:169.254.x.y`:

- The check runs on the address curl is about to connect to, after DNS resolution, in curl's open-socket callback (`CURLOPT_OPENSOCKETFUNCTION`), so a refused address is never connected to. A hostname that resolves to a link-local address is refused like a literal, a DNS answer that changes between a check and the connect cannot sidestep it, and every redirect hop is checked, since each new connection opens a socket.
- curl's pre-request callback (`CURLOPT_PREREQFUNCTION`) checks the connected peer again before each request is sent, which covers a connection that the pooled curl handle kept from an earlier, unguarded transfer.
- When a name resolves to several addresses, a refused one is skipped and curl tries the others; the fetch fails only if no allowed address connects.

The refusal fails with `error.LinkLocalAddress`, is not retried, and the diagnostic names the URL, the address and the reason: `failed to fetch http://169.254.169.254/index.json: LinkLocalAddress (refused to connect to 169.254.169.254:80: a store plugin's fetch may not reach a link-local address (169.254.0.0/16, fe80::/10), where cloud metadata services listen)`.

A redirect from https to http was already refused for every `Fetcher` download, store plugins included: a transfer that starts on https allows only https redirects (`CURLOPT_REDIR_PROTOCOLS_STR`). curl reported it as `curl 1: Unsupported protocol` and Sindri retried it. A refused redirect now fails with `error.RedirectRefused`, is not retried, and names its target and the rule: `refused the redirect to http://…: a fetch that starts on https may only be redirected to https`. This changes the error, not the policy, for hash-pinned downloads too.

## Alternatives rejected

- Resolving the host first and checking the answer: the connect resolves again, so a DNS answer that changes in between (DNS rebinding) passes the check; redirects would need the same treatment by hand.
- Checking only in the pre-request callback: it runs after the TCP connect and TLS handshake, so Sindri would still open connections to the refused address.
- Following redirects in Sindri instead of curl, to check each hop's scheme itself: curl's redirect protocol option already enforces the rule, and the open-socket callback already checks each hop's address.
- Blocking loopback and RFC 1918 addresses too: tests and plugin-terraform rely on `http://127.0.0.1` registries, and private registries are legitimate. Blocking them needs an opt-in the owner chooses; it is a follow-up issue, as is a per-store host allowlist in `WORKSPACE.kdl`, which changes the workspace grammar.

## Consequences

- Through an HTTP proxy (curl honours `http_proxy`, `https_proxy` and `all_proxy`), Sindri connects to the proxy, and the proxy resolves and connects to the target, so the check sees only the proxy's address and does not refuse a link-local target behind it.
- A hermetic test of an https to http redirect needs an https server, and neither Zig's standard library nor the curl package's exposed headers provide one; the tests drive the same refused-redirect path from an http origin (a redirect to `ftp://`), and `redirectProtocols` is tested for the https rule.
- Hash-pinned downloads (`http_archive`, package stores) and the remote cache and executor clients do not refuse link-local addresses: their URLs come from the workspace owner, not from a plugin.

## Links

- `apps/sindri/src/cas/fetch.zig`, `apps/sindri/src/engine/plugin_store.zig`
- HM-242, from HM-231
