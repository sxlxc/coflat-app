// swift-tools-version: 6.0
import PackageDescription

// The pinned source editor imports this module but uses none of its symbols.
// Override the upstream asset-catalog package to retain command-line-only builds.
let package = Package(
    name: "CodeEditSymbols",
    platforms: [.macOS(.v13)],
    products: [.library(name: "CodeEditSymbols", targets: ["CodeEditSymbols"])],
    targets: [.target(name: "CodeEditSymbols")]
)
