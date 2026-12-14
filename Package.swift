// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ramsqueeze",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(
            name: "RamSqueezeCore",
            targets: ["RamSqueezeCore"]
        ),
        .executable(
            name: "ramsqueeze",
            targets: ["ramsqueeze"]
        ),
    ],
    targets: [
        .target(
            name: "RamSqueezeCore",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
        .executableTarget(
            name: "ramsqueeze",
            dependencies: ["RamSqueezeCore"]
        ),
        .testTarget(
            name: "RamSqueezeCoreTests",
            dependencies: ["RamSqueezeCore"]
        ),
    ]
)
