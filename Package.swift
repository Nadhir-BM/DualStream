// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DualStream",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "DualStreamKit",
            targets: ["DualStreamKit"]
        ),
        .executable(
            name: "DualStream",
            targets: ["DualStream"]
        )
    ],
    targets: [
        .target(
            name: "DualStreamCrypto",
            path: "Sources/DualStreamCrypto",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-O3"])
            ]
        ),
        .target(
            name: "DualStreamKit",
            dependencies: ["DualStreamCrypto"],
            path: "Sources/DualStreamKit",
            linkerSettings: [
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("Network"),
                .linkedFramework("Security")
            ]
        ),
        .executableTarget(
            name: "DualStream",
            dependencies: ["DualStreamKit", "DualStreamCrypto"],
            path: "App",
            exclude: ["Info.plist", "DualStream.entitlements", "Resources"],
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalFX"),
                .linkedFramework("Network"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("GameController"),
                .linkedFramework("CoreHaptics"),
                .linkedFramework("WebKit"),
                .linkedFramework("IOKit"),
                .linkedFramework("UserNotifications")
            ]
        ),
        .testTarget(
            name: "DualStreamKitTests",
            dependencies: ["DualStreamKit", "DualStreamCrypto"],
            path: "Tests/DualStreamKitTests"
        ),
        .testTarget(
            name: "DualStreamAppTests",
            dependencies: ["DualStream"],
            path: "Tests/DualStreamAppTests"
        )
    ]
)
