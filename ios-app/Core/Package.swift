// swift-tools-version: 5.10
import PackageDescription

// LineDrawCore：協定、授權狀態、重試引擎、排程、log、清單解析。
// 不依賴 UIKit／SwiftUI／WebKit，可在 macOS 上 `swift test`（時鐘與網址皆可注入）。
let package = Package(
    name: "LineDrawCore",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [.library(name: "LineDrawCore", targets: ["LineDrawCore"])],
    dependencies: [.package(url: "https://github.com/scinfu/SwiftSoup.git", exact: "2.8.8")],
    targets: [
        .target(name: "LineDrawCore", dependencies: ["SwiftSoup"]),
        .testTarget(name: "LineDrawCoreTests", dependencies: ["LineDrawCore"]),
    ]
)
