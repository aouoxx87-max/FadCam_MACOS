// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "FadCastReceiver", platforms: [.macOS(.v14)],
    products: [.library(name: "CastCore", targets: ["CastCore"]), .executable(name: "FadCastProbeReceiver", targets: ["FadCastProbeReceiver"])],
    dependencies: [
        .package(url: "https://github.com/apple/swift-certificates.git", exact: "1.8.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "3.12.3"),
        .package(url: "https://github.com/apple/swift-asn1.git", exact: "1.3.1")
    ],
    targets: [
        .target(name: "RouteTable"),
        .target(name: "CastCore", dependencies: ["RouteTable", .product(name: "X509", package: "swift-certificates"), .product(name: "SwiftASN1", package: "swift-asn1")]),
        .executableTarget(name: "FadCastProbeReceiver", dependencies: ["CastCore"], path: "App", exclude: ["Info.plist", "Receiver.entitlements", "Receiver.xcconfig"]),
        .testTarget(name: "CastCoreTests", dependencies: ["CastCore"])
    ])
