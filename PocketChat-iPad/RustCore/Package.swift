// swift-tools-version: 5.10
import Foundation
import PackageDescription

// Keep the generated bindings in their own module. The Swift-only graph must
// contain neither a reference to a missing binary nor a visible FFI module.
let archive = "PocketCore.xcframework"
let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let hasCore = FileManager.default.fileExists(atPath: directory.appendingPathComponent(archive).path)
// Prebuilt iOS-only frameworks remain usable without exposing iOS binaries to host tests.
let slices = (try? FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent(archive).path)) ?? []
let hasHost = slices.contains { $0.hasPrefix("macos-") }
var modules: [Target] = [
    .target(name: "CArgon2", path: "CArgon2", sources: ["src"],
            publicHeadersPath: "include", cSettings: [.define("ARGON2_NO_THREADS")])
]
if hasCore {
    modules.append(.binaryTarget(name: "PocketCoreFFI", path: archive))
    modules.append(.target(
        name: "PocketCore", dependencies: ["PocketCoreFFI"], path: ".",
        exclude: [archive, "CArgon2", "PocketCoreFFI.h", "PocketCoreFFI.modulemap"],
        sources: ["PocketCore.swift"],
        linkerSettings: [.linkedFramework("Security"), .linkedFramework("SystemConfiguration")]
    ))
}

let package = Package(
    name: "RustCore",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [
        .library(name: "CArgon2", targets: ["CArgon2"]),
        .library(name: "PocketCoreHostSupport", targets: hasHost ? ["PocketCore"] : ["CArgon2"]),
        .library(name: "PocketCoreSupport", targets: hasCore ? ["PocketCore", "CArgon2"] : ["CArgon2"])
    ],
    targets: modules
)
