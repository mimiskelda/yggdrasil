# Sindri verifies a local blob's hash while uploading it

- Status: Accepted
- Date: 2026-12-10

## Context

The local CAS names each blob by its SHA-256, but a blob file can still be changed in place by a process running as the user. The batch upload path read a small blob with `LocalCas.getBytes`, which re-hashes it, but a blob above the batch threshold was streamed to the remote cache, by ByteStream `Write` or by HTTP `PUT`, without being hashed. A blob changed in place could reach the remote cache under its original digest (HM-241).

## Decision

- Both large-blob paths hash the blob as they stream it and check the hash before they send its last bytes: ByteStream withholds the `finish_write` request, and the HTTP `PUT` aborts before the body is complete, so the server never commits a blob of the wrong content. The upload fails with `error.CorruptBlob`.
- When an upload finds a blob whose content does not match its digest, on either path, Sindri deletes it from the local CAS (`LocalCas.evict`), so later builds no longer treat it as present and rebuild or re-fetch it.
- An HTTP rewind to offset 0 restarts the hash; any other seek leaves the stream unverifiable and the upload fails.

## Alternatives rejected

- Hash the blob file before uploading it: reads each large blob twice and leaves a window between the check and the upload in which the file can change.
- Verify every local read (`contains`, `openBlob`) in full: hashes each input on every action, which costs too much for a defence-in-depth check; it is left for a separate change.

## Consequences

- Uploads hash each large blob once, in the same pass that reads it; there is no extra read.
- A corrupt blob fails the upload that meets it, as any other upload error does.

## Links

- HM-241, from HM-226 (review 6.1).
