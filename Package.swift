// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SIPKit",
    platforms: [.iOS(.v18), .macOS(.v14)],
    products: [
        .library(name: "SIPKit", targets: ["SIPKit"]),
        .library(name: "SIPKitMedia", targets: ["SIPKitMedia"]),
        .library(name: "SIPKitAudio", targets: ["SIPKitAudio"]),
        .library(name: "SIPKitCallKit", targets: ["SIPKitCallKit"]),
        .library(name: "SIPKitPhone", targets: ["SIPKitPhone"]),
        .executable(name: "sipkit-probe", targets: ["SIPKitProbe"]),
    ],
    targets: [
        .binaryTarget(name: "COpus", path: "Artifacts/Opus.xcframework"),
        .target(name: "OpusControl", dependencies: ["COpus"]),
        .target(name: "SIPKit"),
        .target(name: "SIPKitMedia", dependencies: ["SIPKit", "COpus", "OpusControl"]),
        .target(name: "SIPKitAudio", dependencies: ["SIPKitMedia"]),
        .target(name: "SIPKitCallKit", dependencies: ["SIPKit", "SIPKitAudio", "SIPKitMedia"]),
        .target(name: "SIPKitPhone", dependencies: ["SIPKit", "SIPKitAudio", "SIPKitMedia", "SIPKitCallKit"]),
        .executableTarget(name: "SIPKitProbe", dependencies: ["SIPKit", "SIPKitMedia"]),
        .testTarget(name: "SIPKitTests", dependencies: ["SIPKit"]),
        .testTarget(name: "SIPKitMediaTests", dependencies: ["SIPKitMedia"]),
        .testTarget(name: "SIPKitAudioTests", dependencies: ["SIPKitAudio"]),
        .testTarget(name: "SIPKitPhoneTests", dependencies: ["SIPKitPhone", "SIPKit", "SIPKitMedia"]),
    ]
)
