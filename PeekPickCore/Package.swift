// swift-tools-version: 6.0
import PackageDescription

// 平台无关的那层逻辑。这里永远不许出现 SwiftUI / UIKit / AppIntents ——
// 编译不过就是越界了，这是 KTD1 用编译器换来的约束。
let package = Package(
    name: "PeekPickCore",
    platforms: [.iOS("27.0"), .macOS("15.0")],
    products: [
        .library(name: "PeekPickCore", targets: ["PeekPickCore"])
    ],
    targets: [
        .target(name: "PeekPickCore"),
        .testTarget(name: "PeekPickCoreTests", dependencies: ["PeekPickCore"]),
    ]
)
