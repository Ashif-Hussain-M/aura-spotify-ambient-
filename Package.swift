// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Aura",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "Aura", targets: ["Aura"])
    ],
    targets: [
        .executableTarget(
            name: "Aura",
            path: "Sources/Aura",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("CoreImage"),
                .linkedFramework("IOKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("QuartzCore")
            ]
        )
    ]
)
