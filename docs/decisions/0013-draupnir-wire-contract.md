# 0013. Draupnir wire contract: gRPC-web for unary REAPI calls, plain HTTP for large blobs

- Status: Superseded by 0027
- Date: 2026-11-28

## Context

Draupnir is the remote build cache that Sindri reads from and writes to: a Cloudflare Worker storing blobs and action results in R2. It is named for the ring that Sindri and Brokkr forged, which drips identical copies of itself. The server (`apps/draupnir`, #200) and the Sindri client (#190) are built separately and meet only at the wire contract below. This record is the authoritative copy for both; where either plan's copy differs, this record wins.

Workers serve gRPC by speaking gRPC-web in code, for unary and server-streaming calls only (Cloudflare's August 2026 announcement). Client streaming, which REAPI's `ByteStream.Write` needs, requires a Container. Cloudflare's edge translation from native gRPC to gRPC-web is in private beta.

## Decision

- **Transport.** The Worker speaks gRPC-web for unary RPCs and plain HTTP for large blobs. Sindri sends gRPC-web itself rather than relying on the edge translation.
- **Scope.** The CAS is shared across instance names; the action cache is scoped by instance name. Content-addressed blobs are safe to share. Poisoning lives in the action cache, so that is what a new instance name resets.
- **Integrity.** Every write is checked. The Worker hashes batch blobs itself. Streamed `PUT`s pass the expected SHA-256 to R2, which rejects a mismatch.
- **Action results.** `UpdateActionResult` is refused unless every referenced output blob exists, and unless the exit code is zero. `GetActionResult` does not re-check blobs; Sindri treats a missing blob as a miss.

### Wire contract

All requests carry `authorization: Bearer <token>`. SHA-256 is the only digest function. `<hex>` is 64 lowercase hex characters.

#### gRPC-web

`POST <base>/<package>.<Service>/<Method>` with `content-type: application/grpc-web+proto`. Trailers arrive in the `0x80` body frame, or in headers for a trailers-only response.

| Method | Behaviour |
| --- | --- |
| `build.bazel.remote.execution.v2.Capabilities/GetCapabilities` | Reports SHA-256, the batch limit, and action-cache update enabled for write tokens. |
| `…ActionCache/GetActionResult` | `NOT_FOUND` when absent. |
| `…ActionCache/UpdateActionResult` | `FAILED_PRECONDITION` if a referenced output blob is absent. `INVALID_ARGUMENT` for a non-zero exit code. |
| `…ContentAddressableStorage/FindMissingBlobs` | At most 500 digests per request, else `INVALID_ARGUMENT`. |
| `…ContentAddressableStorage/BatchUpdateBlobs` | Each blob at most 4 MiB, request at most 16 MiB. Per-blob status; a digest mismatch is `INVALID_ARGUMENT` for that blob. |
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

- Chunk `FindMissingBlobs` and the batch calls to the limits above.
- Upload output blobs before `UpdateActionResult`.
- Treat a missing blob behind an action result as a cache miss.

## Alternatives rejected

- A Container running an off-the-shelf REAPI cache: it needs the private-beta socket path and a Spectrum application, has ephemeral disk, and still needs R2.
- Native gRPC and `ByteStream`: Workers cannot serve client streaming, and native gRPC reaches a Worker only through the private-beta translation.
- For the scope, integrity and action-result rules: no alternatives were recorded.

## Consequences

- A request without a token gets nothing; reading needs at least a read-only token. This contract rule stands over the Sindri plan's "without a token the cache is read-only".
- Blobs above the size limit cannot be stored, and the client skips the action's `UpdateActionResult`.
- Native REAPI clients cannot use Draupnir unless Cloudflare's gRPC translation reaches general availability, and then only for the unary methods.
- Changing `--remote-instance-name` gives a clean action cache without re-uploading blobs.
- A live action result can still lose a blob to age-based expiry; the client's miss rule covers it.

## Links

- #200: Draupnir plan, whose Wire contract section this records.
- #190: Sindri remote cache client plan.
- #201: this record.
