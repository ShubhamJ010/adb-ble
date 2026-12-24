// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AdbBle",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AdbBle", targets: ["AdbBle"]),
        .executable(name: "adbble-cli", targets: ["AdbBleCLI"]),
    ],
    targets: [
        .target(
            name: "AdbBleControl",
            path: "Sources/AdbBleControl"
        ),
        .executableTarget(
            name: "AdbBle",
            dependencies: ["AdbBleControl"],
            path: "Sources/AdbBle",
            linkerSettings: [
                .linkedFramework("NetFS"),
                .linkedFramework("QuickLookUI"),
                .linkedLibrary("sqlite3"),
            ]
        ),
        .executableTarget(
            name: "AdbBleCLI",
            dependencies: ["AdbBleControl"],
            path: "Sources/AdbBleCLI"
        ),
        .testTarget(
            name: "AdbBleTests",
            dependencies: ["AdbBle", "AdbBleControl"],
            path: "Tests/AdbBleTests"
        ),
    ]
)
