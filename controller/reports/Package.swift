// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "StudioReports",
    platforms: [.macOS(.v14)],
    products: [.library(name: "StudioReportCore", targets: ["StudioReportCore"]), .executable(name: "studio-report-reader", targets: ["StudioReportReader"])],
    dependencies: [
        .package(url: "https://github.com/apple/swift-certificates.git", exact: "1.21.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "5.0.3"),
        .package(url: "https://github.com/apple/swift-asn1.git", exact: "1.7.3")
    ],
    targets: [
        .target(name: "StudioReportCore", dependencies: [.product(name: "X509", package: "swift-certificates")]),
        .executableTarget(name: "StudioReportReader", dependencies: ["StudioReportCore"]),
        .testTarget(name: "StudioReportCoreTests", dependencies: ["StudioReportCore"], resources: [.copy("Fixtures")])
    ],
    swiftLanguageModes: [.v5]
)
