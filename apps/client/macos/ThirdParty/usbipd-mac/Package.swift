// swift-tools-version:5.5
import PackageDescription

let package = Package(
    name: "usbipd-mac",
    platforms: [.macOS(.v11)],
    products: [
        .executable(name: "usbipd", targets: ["USBIPDCLI"]),
    ],
    dependencies: [],
    targets: [
        .executableTarget(name: "USBIPDCLI", dependencies: ["USBIPDCore", "Common"]),
        .target(
            name: "USBIPDCore",
            dependencies: ["Common"],
            linkerSettings: [.linkedFramework("Security")]
        ),
        .target(name: "Common", dependencies: []),
        .testTarget(
            name: "USBIPDCoreTests",
            dependencies: ["USBIPDCore", "Common"],
            path: "Tests/KiteclefTests",
            sources: ["ControlSocketTests.swift"]
        ),
    ]
)
