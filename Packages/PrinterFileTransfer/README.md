# PrinterFileTransfer

The Apple app uses this package for verified print-package transfers and printer file access. Its automated tests run against a local test server. A successful upload receipt and the printer starting a job are separate events.

## Contract

`ImmutablePrintPackage(file:expectedSHA256:expectedByteCount:)` requires the digest and byte count from the approved artifact manifest. It opens the regular source without following a final symlink, creates a unique private 0700 directory, and copies/hashes through a 64 KiB buffer into an exclusively created private file. It rejects metadata changes, length mismatches, and digest mismatches before any network operation. The maximum is 1 GiB, matching the current Core package bound. Preparation does disk I/O and belongs off the UI actor.

Before exposing the snapshot, preparation flushes the staged file, restricts it to 0400, opens a read-only descriptor, verifies the same inode, unlinks its pathname, and removes its staging directory. The resulting value retains only a private descriptor lease; it exposes no staging URL. Upload and readback use bounded `pread` chunks, so large archives are not copied into RAM. Copies of the value safely share the immutable lease; its final owner closes the descriptor. The original source can change or be removed without changing the snapshot. Upload additionally checks the digest while streaming.

The `Data` convenience initializer remains capped at 16 MiB for small/generated payloads and synthetic tests. Slicer integration should use the file initializer with its required manifest digest/count. This component does not validate 3MF semantics; the caller must approve that separately.

`PrinterSelectionLease` holds one exact serial, normalized IPv4 address, and selection generation. The app must invalidate the previous lease on selection change, credential revocation, disconnect, or teardown. Invalidation cancels attached active/queued operations. Already transmitted bytes cannot be recalled. Cancellation uses an atomic token, with transport polling capped at 50 ms, and closes both sockets on the owning worker thread. No concurrent access to an OpenSSL object is permitted.

`PrinterFileTransferClient.upload` opens one fresh implicit-TLS control connection to the selected IPv4 at port 990 and one protected data connection. The sequence is:

1. Fresh TLS 1.2 or newer, exact selected serial, fixed vendor anchors, existing audited certificate-profile/chain policy.
2. Bounded greeting, one `USER bblp`, at most one `PASS` after 331; no authentication retries.
3. `PBSZ 0`, `PROT P`, `TYPE I`, and `EPSV`. The existing restricted EPSV parser admits ports 50000–50100; the data address always equals the selected control address.
4. A generated `native-<UUID>.gcode.3mf` basename, one `STOR`, accepted 125/150, actual TLS session resumption, and exact inherited control leaf/current chain revalidation.
5. At most 64 KiB reads/writes from the immutable snapshot with streamed SHA-256 validation, TLS close notification in both directions, and final FTP 226.

The generated basename is relative to the authenticated login directory. There is no arbitrary filename/path input, CWD, overwrite API, append/resume, rename, delete, automatic cleanup, automatic retry, file-browser operation, or print-control command. UUID allocation prevents ordinary name reuse but **STOR does not provide an atomic no-clobber guarantee**. No claim of server-side exclusive creation is made.

The upload receipt means only that all local chunks were written, the protected data connection closed correctly, and the server returned 226. It explicitly reports `printerAccepted = false` and `contentVerified = false`. It is not evidence of durable media, valid 3MF, printer acceptance, queue acceptance, or a started print. Progress counts bytes confirmed by the local TLS write API; it is not a printer-side acknowledgement. A partially completed write can exceed the last reported chunk boundary.

Once `STOR` might have reached the server, any failure has `remoteWriteState = uncertain`, even when zero payload bytes were confirmed locally. After 226, the state is `completed226`. Nothing automatically retries or removes an uncertain remote file. Errors contain only bounded categories, reply codes, and byte counts; they omit protocol text, address, serial, certificate data, paths, and credentials. Swift string/allocator copies of credentials cannot be guaranteed erased; the engine drops its credential reference after login and zeroes its temporary wire buffer. Callers must avoid logging arguments, receipts' owned filenames, and credentials.

`verifyOwnedUpload` is a separately requested operation. It accepts only a successful upload's owned reference with the same lease and immutable package. A new authenticated/resumed protected session issues one `RETR` for that exact basename, compares every byte without saving downloaded content, rejects extra/missing/different bytes, and requires clean protected shutdown plus 226. Its receipt retains the exact owned reference; `matches(upload, selection:)` distinguishes two uploads of the same bytes and refuses stale/other selections. No `SIZE` result is treated as a digest or integrity proof; `SIZE` is not issued. This operation must be separately authorized by its caller's workflow.

The default budgets are 300 seconds overall and 15 seconds per blocked phase/chunk. Limits are validated and capped at 1800 seconds overall / 60 seconds idle. Shared parsing caps control bytes at 16 KiB, lines at 64, each line at 4 KiB, and replies at 12. Commands are not pipelined. Each client admits one operation at a time; a concurrent request fails immediately with `operationInProgress`, so cancellation is not trapped behind an older queued transfer. Callbacks execute on the client's serial utility worker and should return promptly; UI callers must dispatch to their UI actor.

## Storage browsing (separate client)

`PrinterStorageClient` (revision 4 sources, loopback-qualified only) browses the printer's storage with the same trust policy and transport as uploads; the upload client and its contract above are unchanged. Each operation opens one fresh implicit-TLS control session to the selected IPv4 on port 990 (fixed vendor roots + exact serial from the source chain, one `USER bblp` / at most one `PASS`), and at most one protected data session that must resume the control session's TLS session with the identical leaf. One operation runs per client; a concurrent one fails with `operationInProgress`.

- `list(_:mode:selection:accessCode:)`: `PBSZ 0`, `PROT P`, `TYPE I`, `EPSV` (50000–50100, selected address), then `MLSD` / `LIST` / `NLST` of one directory. `automatic` moves to the next command in a new session only when the server answers 500/501/502/504. Data ≤ 2 MiB, ≤ 4096 entries, reply text may contain UTF-8 but no control bytes. Every name must be one safe component (`PrinterStoragePath.isValidComponent`: no `/`, `\`, `.`/`..`, controls, bidi/format characters); anything else is skipped and counted. LIST times without a year/zone are read as UTC with the year inferred.
- `download(_:to:maximumBytes:selection:accessCode:progress:)`: the destination is created exclusively (0600, `O_NOFOLLOW`) before any network use and removed on any failure. `SIZE` (when implemented) is checked against the bound (default 200 MiB, cap 1 GiB) before `RETR`, and the received count must equal it; without `SIZE` the bound alone limits the transfer. The receipt carries the local SHA-256 (the printer supplies no digest).
- `readPrefix(_:maximumBytes:selection:accessCode:)`: at most `maximumBytes` (up to 8 MiB) from the start of one file, into memory. A sliced print file carries its plate pictures first, so the app's Device screen reads those without fetching the whole file. `SIZE` (when implemented) bounds the bytes; a file that ends within the bound must match it exactly. When the file is longer, the session ends at the bound without draining the rest, which is the same wire behaviour as a cancelled download. Read-only; loopback-qualified only.
- `delete(_:selection:accessCode:)`: one `DELE` (never `RMD`) of one file, gated by a single-use `PrinterStorageDeleteConfirmation`. After `DELE` may have reached the server a failure is `uncertain`, unless the server explicitly refused it (4xx/5xx).

Paths are relative to the login directory and every non-root argument is sent as `./<path>`, so a leading `-` or `~` can't become an option or a home-directory expansion. There is no rename, overwrite, upload, recursion or automatic retry. Live H2C behaviour (folder layout, MLSD/SIZE/DELE support, reply codes) is unverified; see the storage spec's unresolved items.

## Shared policy and dependency boundary

The package owns the `CameraTrustPolicy`, `FTPControlProtocol` and `FTPListingProtocol` targets. The C transport extends the shared certificate and session policy with upload writes, cancellable polling, phase deadlines and an offline runtime check. See the [integration guide](INTEGRATION.md).

From a clean checkout, build the pinned OpenSSL source with `python3 scripts/build-printer-openssl.py`. The script creates one combined SSL and crypto archive per arm64 platform under `Binary/PrinterOpenSSL.xcframework`. Its `SourceBuildManifest.json` records the source archive, builder, license and output file hashes. SwiftPM selects the matching platform slice. [Native build guide](../../docs/release/NATIVE_BUILD.md)

These qualified iOS archives have a deployment minimum of **iOS 26.0**, which this package matches; the host minimum is macOS 14. The runtime refuses any library version other than the qualified OpenSSL 3.5.9 build. Production app integration must remove its old standalone crypto link and use the package's coherent SSL+crypto slice exactly once, while retaining the vendor-root resource bundle. See [INTEGRATION.md](INTEGRATION.md) for exact wiring, slice paths, resource names, and the no-network runtime smoke API.

## Evidence and reproduction

Host tests require Python with TLS 1.3 support. Run the following command from the repository root after generating the framework. Tests use local listeners, a temporary test authority and synthetic credentials. Production callers use the package’s fixed trust anchors.

```sh
FTP_LOOPBACK_PYTHON=/absolute/path/to/modern/python3 \
  swift test --package-path Packages/PrinterFileTransfer -j 2
```

## Protocol and path provenance

The [pinned Bambu source](https://github.com/bambulab/BambuStudio/blob/56a57d00a591360cf41bf21383915ee5bf357be5/src/slic3r/GUI/Jobs/SendJob.cpp) at lines 220–224 gives a sliced project the `.gcode.3mf` suffix. Its FTP fallback passes selected IP, username/access code, and SSL through the closed network plugin; the public source does not establish the plugin's exact remote upload directory. The prior protected root listing does not establish a writable storage namespace. Accordingly, this package uses only a generated relative basename and makes no claim that H2C firmware will accept it or that it maps to a print-command URL.

[RFC 959](https://www.rfc-editor.org/rfc/rfc959.html), sections 2.2 and 4.1.3, define pathnames and STOR/RETR while leaving host filesystem conventions to the server. [RFC 4217](https://www.rfc-editor.org/rfc/rfc4217.html), sections 7, 10.2, 12.7, and 15.1.1, ground protected data, cached-session enforcement, transfer ordering, and control/data identity binding. [RFC 2428](https://www.rfc-editor.org/rfc/rfc2428.html), section 3, defines EPSV using the same network address as the control connection. The implementation's restricted port range, implicit 990 framing, filename prefix, budgets, and immutable-package workflow are client policy supported by the existing research/observations; they are not presented as universal RFC or firmware requirements.

Still required before a production claim: app dependency integration, on-iPad TLS/cancellation/background-lifecycle tests, independently reviewed public API wiring, and separately authorized printer upload/readback verification of a small reviewed file and its actual remote namespace. Print acceptance and print submission remain separate work.
