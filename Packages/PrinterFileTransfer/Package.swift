// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "PrinterFileTransfer",
    platforms: [.macOS(.v14), .iOS("26.0")],
    products: [.library(name: "PrinterFileTransfer", targets: ["PrinterFileTransfer"]),
               .library(name: "CameraTrustPolicy", targets: ["CameraTrustPolicy"]),
               .library(name: "StudioPairingCrypto", targets: ["StudioPairingCrypto"])],
    dependencies: [
        .package(url: "https://github.com/apple/swift-certificates.git", exact: "1.21.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "5.0.3"),
        .package(url: "https://github.com/apple/swift-asn1.git", exact: "1.7.3")
    ],
    targets: [
        .binaryTarget(name: "PrinterOpenSSL", path: "Binary/PrinterOpenSSL.xcframework"),
        .target(name: "CPakePairing", dependencies: ["PrinterOpenSSL"], publicHeadersPath: "include"),
        .target(name: "StudioPairingCrypto", dependencies: ["CPakePairing"]),
        .target(name: "CameraTrustPolicy", dependencies: [
            .product(name: "X509", package: "swift-certificates"),
            .product(name: "SwiftASN1", package: "swift-asn1")
        ], resources: [.copy("Resources/printer.cer")]),
        .target(name: "FTPControlProtocol"),
        .target(name: "FTPListingProtocol", dependencies: ["FTPControlProtocol"]),
        .target(name: "CPrinterTransferTransport", dependencies: ["PrinterOpenSSL"], publicHeadersPath: "include"),
        .target(name: "PrinterFileTransfer", dependencies: ["CameraTrustPolicy", "FTPControlProtocol", "FTPListingProtocol", "CPrinterTransferTransport"]),
        .testTarget(name: "PrinterFileTransferTests", dependencies: ["PrinterFileTransfer", "CameraTrustPolicy", "CPrinterTransferTransport"], resources: [.copy("Resources")])
    ],
    swiftLanguageModes: [.v5]
)
