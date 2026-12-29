// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "PetalTinyASR",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [.library(name: "TinyASR", targets: ["TinyASR"])],
    targets: [
        .target(
            name: "TinyASR",
            path: "PetalKit/Sources/TinyASR",
            resources: [.copy("Resources/Zipformer.metal"), .copy("Resources/TinyASR-LICENSE.txt")]
        ),
    ]
)
