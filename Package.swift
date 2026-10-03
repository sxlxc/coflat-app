// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Coflat",
    platforms: [.macOS("27.0")],
    products: [.executable(name: "Coflat", targets: ["Coflat"])],
    dependencies: [
        .package(path: "Packages/CodeEditSymbols"),
        .package(url: "https://github.com/CodeEditApp/CodeEditSourceEditor.git",
                 revision: "1fa4d3c3ffba007482111466cb9721416f97ae00")
    ],
    targets: [
        .target(name: "DocumentCore"),
        .executableTarget(name: "Coflat", dependencies: ["DocumentCore", "CodeEditSourceEditor"]),
        .testTarget(name: "DocumentCoreTests", dependencies: ["DocumentCore"])
    ],
    swiftLanguageModes: [.v5]
)
