// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AdbBle",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AdbBle", targets: ["AdbBle"]),
    ],
    targets: [
        .executableTarget(
            name: "AdbBle",
            path: "Sources/AdbBle",
            linkerSettings: [.linkedFramework("NetFS")]
        ),
        .testTarget(
            name: "AdbBleTests",
            dependencies: ["AdbBle"],
            path: "Tests/AdbBleTests"
        ),
    ]
)
