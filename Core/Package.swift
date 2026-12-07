// swift-tools-version: 5.9
import PackageDescription

// The part of Shhhcribble that the Mac app and the iPhone app share. No AppKit,
// no UIKit, no audio, no third-party code.
//
// Two products:
// - ShhhcribbleLibrary: the library (SQLite store, models, migrations, sync,
//   the look). Light enough for a widget or a keyboard extension.
// - ShhhcribbleCore: the text pipeline (cleanup, styles, summaries, the guards)
//   on top of it, re-exporting the library, so `import ShhhcribbleCore` still
//   brings in everything.
let package = Package(
    name: "ShhhcribbleCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "ShhhcribbleLibrary", targets: ["ShhhcribbleLibrary"]),
        .library(name: "ShhhcribbleCore", targets: ["ShhhcribbleCore"]),
    ],
    targets: [
        .target(name: "ShhhcribbleLibrary"),
        .target(name: "ShhhcribbleCore", dependencies: ["ShhhcribbleLibrary"]),
        .testTarget(name: "ShhhcribbleCoreTests", dependencies: ["ShhhcribbleCore"]),
    ]
)
