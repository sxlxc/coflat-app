// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Coflat",
    platforms: [.macOS("27.0")],
    products: [.executable(name: "Coflat", targets: ["Coflat"])],
    dependencies: [
        .package(path: "Packages/CodeEditSourceEditor")
    ],
    targets: [
        .target(name: "DocumentCore"),
        .executableTarget(name: "Coflat", dependencies: ["DocumentCore", "CodeEditSourceEditor"]),
        .testTarget(name: "DocumentCoreTests", dependencies: ["DocumentCore"]),
        .testTarget(name: "CodeEditorTests", dependencies: ["Coflat", "CodeEditSourceEditor", "DocumentCore"])
    ],
    swiftLanguageModes: [.v5]
)
