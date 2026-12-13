// swift-tools-version:5.8
import PackageDescription

let package = Package(
    name: "MicWatch",
    platforms: [
        .macOS(.v13)
    ],
    targets: [
        .executableTarget(
            name: "MicWatch",
            path: "Sources/MicWatch",
            swiftSettings: [
                .unsafeFlags(["-parse-as-library"])
            ]
        ),
        .testTarget(
            name: "MicWatchTests",
            dependencies: ["MicWatch"],
            path: "Tests/MicWatchTests"
        )
    ]
)
