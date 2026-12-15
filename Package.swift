// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SayDo",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SayDoCore", targets: ["SayDoCore"]),
        .executable(name: "SayDo", targets: ["SayDo"]),
    ],
    targets: [
        .target(
            name: "SayDoCore",
            path: "Sources/SayDoCore"
        ),
        .executableTarget(
            name: "SayDo",
            dependencies: ["SayDoCore"],
            path: "Sources/SayDo"
        ),
        .testTarget(
            name: "SayDoCoreTests",
            dependencies: ["SayDoCore"],
            path: "Tests/SayDoCoreTests"
        ),
    ],
    swiftLanguageModes: [.v6]
)
