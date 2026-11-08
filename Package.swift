// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Closy",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift.git", exact: "1.1.1"),
    ],
    targets: [
        .executableTarget(
            name: "Closy",
            dependencies: [.product(name: "WhisperKit", package: "argmax-oss-swift")],
            path: "Sources/Closy",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
