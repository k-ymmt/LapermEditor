// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "LapermEditor",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v26),
        .iOS(.v27),
    ],
    products: [
        .library(name: "LapermEditor", targets: ["LapermEditor"]),
        .library(name: "LapermCore", targets: ["LapermCore"]),
        .library(name: "LapermLinkPreview", targets: ["LapermLinkPreview"]),
        .library(name: "LapermWeb", targets: ["LapermWeb"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-markdown.git", from: "0.8.0"),
    ],
    targets: [
        .target(
            name: "LapermCore",
            dependencies: [
                .product(name: "Markdown", package: "swift-markdown"),
            ],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
        .target(
            name: "LapermEditor",
            dependencies: ["LapermCore", "LapermWeb"],
            resources: [.process("Resources")],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
        // Web から取りにいくときの共通の規則。Foundation のみ(エディタを使わない App Extension からも使える)。
        .target(
            name: "LapermWeb",
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
        // 標準の `LinkPreviewProvider`(ページを取りにいく)。使うアプリだけが依存する。
        .target(
            name: "LapermLinkPreview",
            dependencies: ["LapermEditor", "LapermWeb"],
            // The cache reads its files' modification dates (NSPrivacyAccessedAPICategoryFileTimestamp, C617.1).
            resources: [.copy("PrivacyInfo.xcprivacy")],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
        .testTarget(
            name: "LapermCoreTests",
            dependencies: ["LapermCore"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
        .testTarget(
            name: "LapermEditorTests",
            dependencies: ["LapermEditor"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
        .testTarget(
            name: "LapermWebTests",
            dependencies: ["LapermWeb"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
        .testTarget(
            name: "LapermLinkPreviewTests",
            dependencies: ["LapermLinkPreview"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
    ],
    swiftLanguageModes: [.v6]
)
