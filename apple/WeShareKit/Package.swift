// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "WeShareKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "WeShareKit", targets: ["WeShareKit"]),
    ],
    targets: [
        .target(name: "WeShareKit"),
        .testTarget(name: "WeShareKitTests", dependencies: ["WeShareKit"]),
    ]
)
