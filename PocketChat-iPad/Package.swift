// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "PocketBrowserCore",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [.library(name: "PocketBrowserCore", targets: ["PocketBrowserCore"])],
    dependencies: [.package(path: "RustCore")],
    targets: [
        .target(
            name: "PocketBrowserCore",
            dependencies: [
                .product(name: "CArgon2", package: "RustCore"),
                .product(name: "PocketCoreHostSupport", package: "RustCore", condition: .when(platforms: [.macOS])),
                .product(name: "PocketCoreSupport", package: "RustCore", condition: .when(platforms: [.iOS]))
            ],
            path: "PocketChatIPad/Core/Portable"
        ),
        .testTarget(name: "PocketBrowserCoreTests", dependencies: ["PocketBrowserCore"])
    ]
)
