// swift-tools-version: 6.2

import Foundation
import PackageDescription

let librarySwiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
]

let package = Package(
    name: "SwiduxMixpanelAnalytics",
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
        .tvOS(.v18),
        .watchOS(.v11),
        .visionOS(.v2),
        .macCatalyst(.v18),
    ],
    products: [
        .library(name: "SwiduxMixpanelAnalytics", targets: ["SwiduxMixpanelAnalytics"])
    ],
    dependencies: [
        .package(url: "https://github.com/HeirloomLogic/Swidux", branch: "main"),
        .package(url: "https://github.com/mixpanel/mixpanel-swift", from: "7.2.0"),
    ],
    targets: [
        .target(
            name: "SwiduxMixpanelAnalytics",
            dependencies: [
                .product(name: "SwiduxAnalytics", package: "Swidux"),
                .product(name: "Mixpanel", package: "mixpanel-swift"),
            ],
            swiftSettings: librarySwiftSettings
        ),
        .testTarget(
            name: "SwiduxMixpanelAnalyticsTests",
            dependencies: [
                "SwiduxMixpanelAnalytics",
                .product(name: "Swidux", package: "Swidux"),
                .product(name: "SwiduxAnalytics", package: "Swidux"),
            ],
            swiftSettings: librarySwiftSettings
        ),
        .testTarget(
            name: "SwiduxMixpanelMainActorConsumerTests",
            dependencies: [
                "SwiduxMixpanelAnalytics",
                .product(name: "Swidux", package: "Swidux"),
                .product(name: "SwiduxAnalytics", package: "Swidux"),
            ],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
    ]
)

// MARK: - Dev-only tooling
//
// Dev-only tooling (the Persnoop swift-format linter and the DocC command plugin) must not
// leak into downstream consumers' dependency graphs. A build-tool plugin attached to a
// shipping target follows that target into every consumer — as a forced "trust and enable"
// prompt in Xcode, not merely a wasted checkout. SwiftPM has no first-class dev
// dependencies, so gate them on a gitignored `.dev-tooling` sentinel, present only in this
// package's own working clone (and created as a CI step, before the first resolve).
//
// `#filePath` anchors the lookup to this manifest's directory, independent of the current
// working directory. Attaching the plugin here, after the package is constructed, keeps the
// target list above free of gating noise.
//
// Toggling the sentinel on an already-evaluated package requires `swift package purge-cache`:
// SwiftPM caches the evaluated manifest keyed on its source text alone, so a gate that reads
// an external file is invisible to that cache key.

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let devSentinel = packageDir.appendingPathComponent(".dev-tooling").path

if FileManager.default.fileExists(atPath: devSentinel) {
    package.dependencies += [
        .package(
            url: "https://github.com/apple/swift-docc-plugin",
            revision: "647c708be89f834fa6a6d4945442793a77ddf5b6"
        ),
        .package(
            url: "https://github.com/HeirloomLogic/Persnicket",
            revision: "06bda7e73c3e4d1358f1e612225716bfaf17cca6"
        ),
    ]
    for target in package.targets where target.type != .plugin && target.type != .binary {
        target.plugins = (target.plugins ?? []) + [.plugin(name: "Persnoop", package: "Persnicket")]
    }
}
