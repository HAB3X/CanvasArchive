// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CanvasArchive",
    platforms: [
        // macOS 15 / iOS 18 required by the SwiftData `#Index` and `#Unique`
        // schema macros used in Models/Models.swift (WWDC24). Primary target is
        // an Apple-silicon MacBook Pro; iOS is the reduced-capability companion.
        .macOS(.v15),
        .iOS(.v18)
    ],
    products: [
        .library(name: "CanvasArchiveCore", targets: ["CanvasArchiveCore"]),
        // Executable so `swift run CanvasArchiveApp` opens the SwiftUI app for
        // click-testing on macOS without an Xcode project. Ship builds still go
        // through the Xcode app target (see README §6).
        .executable(name: "CanvasArchiveApp", targets: ["CanvasArchiveApp"]),
        // Headless sync / diagnostics: `swift run canvasarchive-cli sync …`.
        .executable(name: "canvasarchive-cli", targets: ["CanvasArchiveCLI"])
    ],
    targets: [
        .target(
            name: "CanvasArchiveCore",
            resources: [
                // Bundle KaTeX / MathJax + viewer chrome so localized HTML renders
                // math with zero network access. Populate this folder from the
                // pinned versions listed in Resources/vendor/VENDOR.md
                // (run Resources/vendor/fetch-vendor.sh once at dev time).
                // Access at runtime via Bundle.module.url(forResource: "vendor", withExtension: nil).
                .copy("Resources/vendor")
            ],
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency"),
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "CanvasArchiveApp",
            dependencies: ["CanvasArchiveCore"],
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency"),
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "CanvasArchiveCLI",
            dependencies: ["CanvasArchiveCore"],
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency"),
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "CanvasArchiveCoreTests",
            dependencies: ["CanvasArchiveCore"]
        ),
        .testTarget(
            name: "CanvasArchiveAppTests",
            dependencies: ["CanvasArchiveApp"]
        )
    ]
)
