// swift-tools-version: 5.9
import PackageDescription

// The part of Shhhcribble that the Mac app and the iPhone app share: the
// library (SQLite store, models, migrations), the text pipeline, and the pure
// rules around them. No AppKit, no UIKit, no audio, no third-party code.
let package = Package(
    name: "ShhhcribbleCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "ShhhcribbleCore", targets: ["ShhhcribbleCore"]),
    ],
    targets: [
        .target(name: "ShhhcribbleCore"),
        .testTarget(name: "ShhhcribbleCoreTests", dependencies: ["ShhhcribbleCore"]),
    ]
)
