# App integration contract

Package root: `Packages/PrinterFileTransfer`. Add it as a local Swift package and add product **PrinterFileTransfer** to the app target. The Swift import is `import PrinterFileTransfer`. Deployment minimums are iOS 26.0 / macOS 14.0; supplied binary architectures are arm64 only.

## Module and resource graph

```text
PrinterFileTransfer (Swift product/module)
  CameraTrustPolicy (Swift; X509 + SwiftASN1; pinned vendor-root resource)
  FTPControlProtocol (Swift)
  FTPListingProtocol (Swift; depends on FTPControlProtocol)
  CPrinterTransferTransport (C wrapper + audited transport)
    PrinterOpenSSL (binary module; one matching SSL+crypto static archive)
```

SwiftPM/Xcode must bundle `PrinterFileTransfer_CameraTrustPolicy.bundle` with `printer.cer`. The policy owns `Bundle.module` lookup and checks the exact pinned bundle hash; the app should not copy substitute roots or load this file from a user-selected path. The generated bundle name follows this package/target naming and is verified by the runtime check. Keep `Licenses/OpenSSL-LICENSE.txt` with the project's distribution/license assets.

The binary target is `Binary/PrinterOpenSSL.xcframework`, with these exact library and header paths:

| Platform | Combined static archive | Headers |
| --- | --- | --- |
| iOS 26 arm64 device | `ios-arm64/libPrinterOpenSSL.a` | `ios-arm64/Headers` |
| iOS 26 arm64 simulator | `ios-arm64-simulator/libPrinterOpenSSL.a` | `ios-arm64-simulator/Headers` |
| macOS 14 arm64 host tests | `macos-arm64/libPrinterOpenSSL.a` | `macos-arm64/Headers` |

Each path in the table is relative to the XCFramework root. Each headers directory declares the Clang module `PrinterOpenSSL`. The generated `SourceBuildManifest.json` binds the source archive, builder and deployed files to their SHA-256 hashes. The `xcframework_files` key lists generated files relative to the framework root. [Builder](../../scripts/build-printer-openssl.py)

Add the package product once. Its binary target automatically links the selected combined archive. An explicit app/Core link overlay must remove the old standalone `libcrypto.a` and must not add another separate modern libssl/libcrypto pair beside the package. Qualification executables built outside SwiftPM may link the selected combined archive explicitly. Preserve the baseline link contract and record the optional overlay separately; do not overwrite the original contract merely to make validation pass. Inspect the actual final app link inputs/map for exactly one selected combined archive and no old crypto archive.

## No-network runtime smoke

```swift
import PrinterFileTransfer

let report = try PrinterTransferRuntime.check()
```

This creates/frees an SSL context with a TLS 1.2 minimum, checks OpenSSL's SHA-256 of `abc`, checks the exact OpenSSL 3.5.9 runtime version, and loads/hash-checks/parses the pinned root bundle (five anchors). It returns `networkConnectionsOpened = 0` and `printerTransportQualified = false`. It takes no selection or credential and invokes no socket/FTP function. This is suitable for a simulator/app integration test; it does not qualify a TLS handshake, trust of a real printer, an upload, iPad networking, or background lifecycle.

## Workflow wiring

Construct `ImmutablePrintPackage(file:expectedSHA256:expectedByteCount:)` off the UI actor from the already approved artifact manifest. Do not recompute the expected digest from a changed source to bypass an integrity mismatch. Keep the snapshot value alive through upload and any separately authorized readback.

Create one `PrinterSelectionLease(serial:ipv4:generation:)` for the selected printer and invalidate it on selection/credential changes, disconnect, or teardown. Use one client for that session; a concurrent operation is immediately rejected. Wrap UI cancellation around the async upload task. Progress callbacks run on a serial utility worker and must return promptly; dispatch UI changes to the UI actor.

After `upload`, store the receipt together with the exact artifact and selection. Show FTP completion separately from printer acceptance. A readback receipt is useful only when `verification.matches(upload, selection: lease)` returns true. Any eventual print-submission workflow needs its own authorization/protocol/result checks; this module sends no print command.

On an uncertain write failure, do not retry or delete automatically. The current sanitized failure does not expose the generated owned filename; explicit future reconciliation may require an opaque attempt handle before that workflow is implemented. This limitation does not authorize a second write or an unbounded search.

## Packaging provenance

The source builder verifies the pinned OpenSSL archive and the checked-in license. It compiles each architecture, combines SSL and crypto into one static archive per slice and verifies object counts before packaging. The final manifest lives inside the generated XCFramework. [Rebuild instructions](../../docs/release/NATIVE_BUILD.md)

The packaging format follows [Apple's binary Swift package guidance](https://developer.apple.com/documentation/xcode/distributing-binary-frameworks-as-swift-packages) and [multiplatform XCFramework guidance](https://developer.apple.com/documentation/xcode/creating-a-multi-platform-binary-framework-bundle). The static library's Clang module name matches the SwiftPM binary target as required by the [SwiftPM module-map documentation](https://docs.swift.org/main/documentation/packagemanagerdocs/modulemaps/).
