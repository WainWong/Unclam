// swift-tools-version: 6.0
import Foundation
import PackageDescription

let cltTestingPlugin = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
let testSwiftSettings: [SwiftSetting] = FileManager.default.fileExists(atPath: cltTestingPlugin)
    ? [.unsafeFlags(["-load-plugin-library", cltTestingPlugin])]
    : []

let package = Package(
    name: "Unclam",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "UnclamCore", targets: ["UnclamCore"]),
        .executable(name: "Unclam", targets: ["Unclam"])
    ],
    targets: [
        .target(
            name: "UnclamCore",
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("AppKit"),
                .linkedFramework("IOKit")
            ]
        ),
        .executableTarget(
            name: "Unclam",
            dependencies: ["UnclamCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .testTarget(
            name: "UnclamCoreTests",
            dependencies: ["UnclamCore"],
            swiftSettings: testSwiftSettings
        )
    ]
)
