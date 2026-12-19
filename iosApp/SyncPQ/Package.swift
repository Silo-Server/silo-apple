// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "SyncPQ",
    platforms: [.iOS(.v18), .macOS(.v26), .tvOS(.v26)],
    products: [.library(name: "CSyncPQ", targets: ["CSyncPQ"])],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", revision: "df01f95c89b1e93435419ed15ffd51c9d98293db")
    ],
    targets: [
        .target(name: "CSyncPQ", dependencies: [.product(name: "CryptoExtras", package: "swift-crypto")])
    ]
)
