// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Tweak",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Tweak",
            path: "Sources/Tweak",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("ServiceManagement"),
            ]
        )
    ]
)
