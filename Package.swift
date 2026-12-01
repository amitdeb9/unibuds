// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "UniBuds",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "UniBuds",
            path: "Sources/UniBuds",
            linkerSettings: [
                .linkedFramework("IOBluetooth"),
                .linkedFramework("CoreBluetooth"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
    ]
)
