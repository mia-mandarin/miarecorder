// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MiaRecorder",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "MiaCore", targets: ["MiaCore"]),
        .executable(name: "MiaRecorderApp", targets: ["MiaRecorderApp"]),
        .executable(name: "MiaBenchmark", targets: ["MiaBenchmark"])
    ],
    targets: [
        .target(
            name: "MiaCore",
            path: "Sources/MiaCore",
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("Accelerate"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreServices")
            ]
        ),
        .executableTarget(
            name: "MiaRecorderApp",
            dependencies: ["MiaCore"],
            path: "Sources/MiaRecorderApp"
        ),
        .executableTarget(
            name: "MiaBenchmark",
            dependencies: ["MiaCore"],
            path: "Sources/MiaBenchmark"
        ),
        .testTarget(
            name: "MiaCoreTests",
            dependencies: ["MiaCore"],
            path: "Tests/MiaCoreTests"
        )
    ]
)
