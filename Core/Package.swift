// swift-tools-version:5.9
// GlassesCore: the platform-independent half of the glasses app.
// Foundation only, so it builds and tests on Linux (WSL or CI) as well as iOS.
import PackageDescription

let package = Package(
    name: "GlassesCore",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [
        .library(name: "GlassesCore", targets: ["GlassesCore"]),
    ],
    targets: [
        .target(name: "GlassesCore"),
        .testTarget(name: "GlassesCoreTests", dependencies: ["GlassesCore"]),
    ]
)
