# 0027. Draupnir wire contract: R2 fan-out capped at 500 per request

- Status: Accepted
- Date: 2026-11-29

## Context

Decision 0013 is the wire contract between Draupnir (`apps/draupnir`) and Sindri's remote cache client. It capped `FindMissingBlobs` at 500 digests, but the batch calls only by bytes and `UpdateActionResult` not at all. Each entry or referenced blob is one R2 call. A 16 MiB batch of tiny blobs holds well over 100,000 entries, while Workers Paid allows 10,000 subrequests per invocation by default, R2 binding calls included, and at most six in flight at once (Workers limits page, read 2026-11-29). The owner asked that per-request R2 fan-out stay bounded (comment on #196). Sindri chunks batch calls by bytes only.

This record supersedes 0013 and is now the authoritative copy of the contract for both the Worker and the Sindri client. Everything in 0013 stands except the rows marked below.

## Decision

The owner chose, on 2026-11-29:

- `BatchUpdateBlobs` and `BatchReadBlobs` take at most 500 entries; `UpdateActionResult` may reference at most 500 distinct blobs. Over either cap, the whole call is `INVALID_ARGUMENT`. 500 matches the `FindMissingBlobs` cap, so one number bounds every call.
- Transport, scope, integrity and action-result rules are unchanged from 0013.

How decision 0017's order of checks applies to the limits that need the request body (the digest count, the entry count, the batch byte total): the Worker checks the header limits (`Content-Length` on `PUT`, the gRPC-web body length), then the token, then the per-token rate limiters, and only then reads and decodes the body and checks these limits, still before any R2 call. Reading up to 17 MiB of body before the token check would let any caller with a token-shaped header spend the Worker's CPU.

### Wire contract

All requests carry `authorization: Bearer <token>`. SHA-256 is the only digest function. `<hex>` is 64 lowercase hex characters.

#### gRPC-web

`POST <base>/<package>.<Service>/<Method>` with `content-type: application/grpc-web+proto`. Trailers arrive in the `0x80` body frame, or in headers for a trailers-only response.

| Method | Behaviour |
| --- | --- |
| `build.bazel.remote.execution.v2.Capabilities/GetCapabilities` | Reports SHA-256, the batch limit, and action-cache update enabled for write tokens. |
| `…ActionCache/GetActionResult` | `NOT_FOUND` when absent. |
| `…ActionCache/UpdateActionResult` | `FAILED_PRECONDITION` if a referenced output blob is absent. `INVALID_ARGUMENT` for a non-zero exit code, or for more than 500 distinct referenced blobs (the empty blob does not count). |
| `…ContentAddressableStorage/FindMissingBlobs` | At most 500 digests per request, else `INVALID_ARGUMENT`. |
| `…ContentAddressableStorage/BatchUpdateBlobs` | At most 500 entries, else `INVALID_ARGUMENT`. Each blob at most 4 MiB, request at most 16 MiB. Per-blob status; a digest mismatch is `INVALID_ARGUMENT` for that blob. |
| `…ContentAddressableStorage/BatchReadBlobs` | Same limits. Per-blob `NOT_FOUND`. |

Auth failures: `UNAUTHENTICATED` for a missing or unknown token, `PERMISSION_DENIED` for a write with a read-only token.

#### HTTP blobs

For blobs over 4 MiB.

| Request | Responses |
| --- | --- |
| `PUT <base>/blobs/sha256/<hex>` with `Content-Length`, raw body | `201` stored, `200` already present, `400` digest mismatch or bad path, `411` no length, `413` over the size limit, `401`, `403` |
| `GET <base>/blobs/sha256/<hex>` | `200` with `Content-Length` and the raw body, `404`, `401` |
| `HEAD <base>/blobs/sha256/<hex>` | `200` with `Content-Length`, `404`, `401` |

The size limit defaults to 95 MiB and is a Worker variable, because the platform cap depends on the domain's Cloudflare plan (100 MB on Free and Pro).

#### Client obligations

- Chunk `FindMissingBlobs` and the batch calls to the limits above, by count as well as by bytes.
- Skip `UpdateActionResult` for an action whose result references more than 500 distinct blobs.
- Upload output blobs before `UpdateActionResult`.
- Treat a missing blob behind an action result as a cache miss.


## Alternatives rejected

- No count cap, relying on bounded concurrency and the platform's subrequest limit: one request could still run into the limit and fail with an exception, and costs R2 operations up to it.
- A cap that answers entries past the 500th with a per-blob `RESOURCE_EXHAUSTED`: the client would need retry logic for a partial answer, where a cap it chunks to needs none.
- For 0013's transport, scope, integrity and action-result rules, see 0013.

## Consequences

- Until Sindri also chunks by count (#238), a batch of more than 500 small blobs is refused and Sindri treats it as a failed upload, so that action is not cached.
- An action with more than 500 distinct output blobs is never cached.
- The rest of 0013's consequences stand.

## Links

- #196: the Worker, and the owner's comment on fan-out; #238: Sindri chunking by count; #190: Sindri remote cache client; #200: Draupnir plan.
- Decisions 0013 (superseded by this record) and 0017 (abuse protection, order of checks).
