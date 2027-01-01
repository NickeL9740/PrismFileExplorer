// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Prism",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "PrismCore", targets: ["PrismCore"]),
        .library(name: "PrismPDFStudio", targets: ["PrismPDFStudio"]),
        .executable(name: "Prism", targets: ["PrismApp"]),
        .executable(name: "PrismTestRunner", targets: ["PrismTestRunner"])
    ],
    targets: [
        .target(
            name: "PrismFastScan",
            path: "Sources/PrismFastScan",
            publicHeadersPath: "include"
        ),
        .target(
            name: "PrismCore",
            dependencies: ["PrismFastScan"],
            path: "Sources/PrismCore",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AppKit"),
                .linkedFramework("QuickLookThumbnailing"),
                .linkedFramework("Vision"),
                .linkedFramework("CoreServices"),
                .linkedFramework("Metal"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("Accelerate"),
                .linkedFramework("ImageCaptureCore"),
                .linkedFramework("NetFS"),
                .linkedFramework("Security")
            ]
        ),
        .target(
            name: "PrismPDFStudio",
            dependencies: ["PrismCore"],
            path: "Sources/PrismPDFStudio",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("PDFKit"),
                .linkedFramework("Vision"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "PrismApp",
            dependencies: ["PrismCore", "PrismPDFStudio"],
            path: "Sources/PrismApp",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Quartz"),
                .linkedFramework("QuickLookThumbnailing"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AVKit"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "PrismTestRunner",
            dependencies: ["PrismCore", "PrismPDFStudio"],
            path: "Sources/PrismTestRunner",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
