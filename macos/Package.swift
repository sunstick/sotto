// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SottoApp",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "Sotto", targets: ["SottoApp"]),
    ],
    targets: [
        .executableTarget(
            name: "SottoApp",
            path: "Sources/SottoApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreAudio"),
                .linkedLibrary("sqlite3"),
            ]
        ),
    ]
)
