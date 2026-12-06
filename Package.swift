// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LitePDF",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "ReaderCore", targets: ["ReaderCore"]),
        .library(name: "PDFKitEngine", targets: ["PDFKitEngine"]),
        .library(name: "DocumentStore", targets: ["DocumentStore"]),
        .library(name: "ThumbnailPipeline", targets: ["ThumbnailPipeline"]),
        .library(name: "Conversion", targets: ["Conversion"]),
        .executable(name: "LitePDF", targets: ["LitePDF"])
    ],
    targets: [
        .target(name: "ReaderCore"),
        .target(name: "PDFKitEngine", dependencies: ["ReaderCore"]),
        .target(name: "DocumentStore", dependencies: ["ReaderCore", "PDFKitEngine"]),
        .target(name: "ThumbnailPipeline", dependencies: ["ReaderCore", "PDFKitEngine"]),
        .target(name: "Conversion", dependencies: ["ReaderCore", "PDFKitEngine"]),
        .executableTarget(
            name: "LitePDF",
            dependencies: ["ReaderCore", "PDFKitEngine", "DocumentStore", "ThumbnailPipeline", "Conversion"]
        ),
        .testTarget(name: "ReaderCoreTests", dependencies: ["ReaderCore"]),
        .testTarget(name: "PDFKitEngineTests", dependencies: ["PDFKitEngine", "ReaderCore"]),
        .testTarget(name: "DocumentStoreTests", dependencies: ["DocumentStore", "PDFKitEngine", "ReaderCore"]),
        .testTarget(name: "ThumbnailPipelineTests", dependencies: ["ThumbnailPipeline", "PDFKitEngine", "ReaderCore"]),
        .testTarget(name: "ConversionTests", dependencies: ["Conversion", "ReaderCore"],
                    resources: [.copy("Fixtures/yellow.heic")]),
        .testTarget(name: "LitePDFTests", dependencies: ["LitePDF", "ReaderCore", "PDFKitEngine", "DocumentStore", "Conversion"])
    ]
)
