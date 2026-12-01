import Darwin
import StudioPrinterLinkCore

let arguments = Array(CommandLine.arguments.dropFirst())
#if DEBUG
if arguments == ["--setup-preview"] {
    exit(MainActor.assumeIsolated { CompanionSetupPreviewRuntime.run() })
}
if arguments.first == "--setup-snapshots" {
    exit(MainActor.assumeIsolated { CompanionSetupPreviewRuntime.snapshots(arguments) })
}
#endif
if arguments.isEmpty || arguments == ["--enroll-credential"] {
    // Executable entry runs on the main thread. No configuration/network runtime
    // is constructed when the owner explicitly opens the local setup dialog.
    exit(MainActor.assumeIsolated { LinkEnrollmentRuntime.run() })
}
exit(LinkRuntime.run(arguments: arguments))
