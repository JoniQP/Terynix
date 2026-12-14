// swift-tools-version:5.7
import PackageDescription

// A SwiftPM view of the emulation layer, so the unit tests run with ONE command and no Xcode project:
//
//     cd VirtualPC        # the folder that contains this file
//     swift test
//
// Everything under VirtualPC/Emulation imports only Foundation (checked: no SwiftUI, no Combine, no
// references to the app's models), so it builds as a plain library. The SwiftUI app itself is NOT part of
// this package — it is built from an Xcode project exactly as described in README.md. The library is
// called VirtualPC on purpose: the tests say `@testable import VirtualPC`, which then works unchanged
// both here and in an Xcode unit-test bundle.
let package = Package(
    name: "VirtualPC",
    platforms: [.macOS(.v12), .iOS(.v16)],
    products: [
        .library(name: "VirtualPC", targets: ["VirtualPC"])
    ],
    targets: [
        .target(
            name: "VirtualPC",
            path: "VirtualPC/Emulation"
        ),
        .testTarget(
            name: "VirtualPCTests",
            dependencies: ["VirtualPC"],
            path: "VirtualPCTests"
        ),
    ]
)
