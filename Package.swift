// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Airband",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "Airband", targets: ["Airband"])
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")
    ],
    targets: [
        .executableTarget(
            name: "Airband",
            dependencies: [
                .product(name: "Sparkle", package: "Sparkle")
            ],
            path: "Sources/Airband",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("IOKit"),
                .linkedFramework("AppKit")
            ]
        ),
        .testTarget(
            name: "AirbandTests",
            dependencies: ["Airband"],
            path: "Tests/AirbandTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
