// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Fortress",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "fortressd",
            path: "Sources/fortressd",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "FortressGUI",
            path: "Sources/FortressGUI",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
