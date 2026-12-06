// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "VideoCutter",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "VideoCutter",
            path: "Sources/VideoCutter",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
