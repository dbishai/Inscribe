// swift-tools-version: 6.2
import PackageDescription

/// Lints formatting on every build; see Plugins/SwiftFormatLint.
let swiftFormat: [Target.PluginUsage] = [.plugin(name: "SwiftFormatLint")]

// The app itself is the macOS app target in Inscribe.xcodeproj, which uses these libraries.
// Everything else (the code, the views and the tests) lives in this package, so it can be
// built and tested with `swift build` and `swift test`.
let package = Package(
    name: "Inscribe",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "InscribeCore", targets: ["InscribeCore"]),
        // A library of its own, so Xcode has an "InscribeUI" scheme for the SwiftUI previews.
        .library(name: "InscribeUI", targets: ["InscribeUI"]),
        // What a write's Live Activity shows, shared with the Live Activity extension.
        .library(name: "InscribeActivity", targets: ["InscribeActivity"]),
    ],
    targets: [
        // Tiny C shim: Swift cannot use the CMSG_* macros needed for SCM_RIGHTS.
        .target(name: "CFDPass"),
        .target(name: "InscribeActivity", plugins: swiftFormat),
        .target(
            name: "InscribeCore",
            dependencies: ["CFDPass", "InscribeActivity"],
            linkerSettings: [
                .linkedFramework("DiskArbitration"),
                .linkedFramework("IOKit"),
                .linkedFramework("Security"),
            ],
            plugins: swiftFormat
        ),
        // The window's views.
        .target(name: "InscribeUI", dependencies: ["InscribeCore"], plugins: swiftFormat),
        .testTarget(
            name: "InscribeCoreTests",
            dependencies: ["InscribeCore", "InscribeActivity", "CFDPass"],
            plugins: swiftFormat
        ),
        .plugin(name: "SwiftFormatLint", capability: .buildTool()),
    ]
)
