// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Coflat",
    platforms: [.macOS("27.0")],
    products: [.executable(name: "Coflat", targets: ["Coflat"])],
    targets: [
        .target(name: "DocumentCore"),
        .executableTarget(name: "Coflat", dependencies: ["DocumentCore"]),
        .testTarget(name: "DocumentCoreTests", dependencies: ["DocumentCore"])
    ],
    swiftLanguageModes: [.v5]
)
