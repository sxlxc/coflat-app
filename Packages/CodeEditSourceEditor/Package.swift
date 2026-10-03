// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CodeEditSourceEditor",
    platforms: [.macOS(.v13)],
    products: [.library(name: "CodeEditSourceEditor", targets: ["CodeEditSourceEditor"])],
    dependencies: [
        .package(path: "../CodeEditTextView"),
        .package(url: "https://github.com/apple/swift-collections.git", from: "1.1.0"),
        .package(url: "https://github.com/CodeEditApp/CodeEditLanguages.git", exact: "0.1.20"),
        .package(url: "https://github.com/ChimeHQ/TextFormation", from: "0.8.2")
    ],
    targets: [
        .target(name: "CodeEditSourceEditor", dependencies: [
            "CodeEditTextView", "CodeEditLanguages", "TextFormation", "PandocMarkdown", "PandocMarkdownInline",
            .product(name: "_RopeModule", package: "swift-collections")
        ], resources: [.copy("PandocQueries")]),
        .target(name: "PandocMarkdown", cSettings: [.headerSearchPath(".")]),
        .target(name: "PandocMarkdownInline", cSettings: [.headerSearchPath(".")])
    ],
    swiftLanguageModes: [.v5]
)
