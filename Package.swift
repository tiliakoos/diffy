// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "Diffy",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .executable(name: "Diffy", targets: ["Diffy"]),
        // Built as diffy-cli: a product named diffy would collide with Diffy on a
        // case-insensitive volume. The bundle scripts copy it to Contents/Helpers/diffy.
        .executable(name: "diffy-cli", targets: ["DiffyCLI"]),
        .library(name: "DiffyCore", targets: ["DiffyCore"])
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.7.0")
    ],
    targets: [
        .target(name: "DiffyCore"),
        .executableTarget(
            name: "Diffy",
            dependencies: [
                "DiffyCore",
                .product(name: "Sparkle", package: "Sparkle")
            ],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
            ]
        ),
        .executableTarget(
            name: "DiffyCLI",
            dependencies: ["DiffyCore"]
        ),
        .testTarget(
            name: "DiffyCoreTests",
            dependencies: ["DiffyCore"]
        ),
        .testTarget(
            name: "DiffyTests",
            dependencies: ["Diffy"]
        ),
        .testTarget(
            name: "DiffyCLITests",
            dependencies: ["DiffyCLI"]
        )
    ]
)
