// swift-tools-version: 6.0
import PackageDescription

// CaptureKit: the platform-neutral core of Capture (models, persistence, delivery queue,
// formatting). It builds for iOS 18 and macOS 15 so the reliability-critical logic can be
// unit- and integration-tested headlessly with `swift test`.
let package = Package(
    name: "CaptureKit",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "CaptureKit", targets: ["CaptureKit"])],
    targets: [
        .target(name: "CaptureKit", swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "CaptureKitTests", dependencies: ["CaptureKit"],
                    swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
