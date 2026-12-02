// swift-tools-version: 5.9
import PackageDescription
import Foundation

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let vendorLibPath = "\(packageDir)/Vendor/lib"

let package = Package(
    name: "ChiakiCore",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "ChiakiCore",
            targets: ["ChiakiCore"]
        ),
        .library(
            name: "CChiaki",
            targets: ["CChiaki"]
        ),
        .executable(
            name: "DualStream",
            targets: ["DualStream"]
        )
    ],
    targets: [
        .target(
            name: "CChiaki",
            path: "Sources/CChiaki",
            publicHeadersPath: "include",
            linkerSettings: [
                .unsafeFlags([
                    "-L\(vendorLibPath)",
                    "-lchiaki_full"
                ]),
                .linkedLibrary("z"),
                .linkedFramework("CoreServices"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration")
            ]
        ),
        .target(
            name: "ChiakiCore",
            dependencies: ["CChiaki"],
            path: "Sources/ChiakiCore"
        ),
        .executableTarget(
            name: "DualStream",
            dependencies: ["ChiakiCore", "CChiaki"],
            path: "App",
            exclude: ["Info.plist", "DualStream.entitlements", "Resources"],
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("GameController"),
                .linkedFramework("CoreHaptics"),
                .linkedFramework("WebKit"),
                .linkedFramework("IOKit"),
                .linkedFramework("UserNotifications")
            ]
        ),
        .testTarget(
            name: "ChiakiCoreTests",
            dependencies: ["ChiakiCore"],
            path: "Tests/ChiakiCoreTests"
        )
    ]
)
