// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "StudioPrinterLink",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "studio-printer-link", targets: ["StudioPrinterLink"])],
    dependencies: [
        .package(path: "../reports"),
        .package(path: "../../Packages/PrinterFileTransfer"),
        .package(url: "https://github.com/apple/swift-certificates.git", exact: "1.21.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "5.0.3"),
        .package(url: "https://github.com/apple/swift-asn1.git", exact: "1.7.3")
    ],
    targets: [
        .target(name: "StudioPrinterLinkCore", dependencies: [
            .product(name: "StudioReportCore", package: "reports"),
            .product(name: "X509", package: "swift-certificates"),
            .product(name: "PrinterFileTransfer", package: "PrinterFileTransfer"),
            .product(name: "CameraTrustPolicy", package: "PrinterFileTransfer"),
            .product(name: "StudioPairingCrypto", package: "PrinterFileTransfer")
        ]),
        .executableTarget(name: "StudioPrinterLink", dependencies: ["StudioPrinterLinkCore"]),
        .testTarget(name: "StudioPrinterLinkCoreTests", dependencies: [
            "StudioPrinterLinkCore", .product(name: "CameraTrustPolicy", package: "PrinterFileTransfer")
        ])
    ],
    swiftLanguageModes: [.v5]
)
