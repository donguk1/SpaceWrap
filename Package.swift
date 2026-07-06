// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "SpaceWrap",
    platforms: [
        // Requires macOS 13+: uses SMAppService (Launch at Login) and modern
        // NSStatusItem / SF Symbols APIs. The SkyLight private APIs used for
        // space switching are available on macOS 13–26 at time of writing.
        .macOS(.v13)
    ],
    targets: [
        .executableTarget(
            name: "SpaceWrap",
            path: "Sources/SpaceWrap",
            linkerSettings: [
                // Link the frameworks whose *public* symbols we use directly.
                // All private CGS/SkyLight symbols are resolved at runtime via
                // dlopen/dlsym (see PrivateAPIs.swift), so we do NOT link
                // SkyLight here — that keeps the build honest and lets us fail
                // gracefully if a symbol is missing on a future OS.
                .linkedFramework("Cocoa"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ServiceManagement"),
            ]
        )
    ]
)
