// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SiloSyncCrypto",
    products: [.library(name: "SiloSyncCrypto", targets: ["CSiloSyncCrypto"])],
    targets: [
        .target(
            name: "CSiloSyncCrypto",
            path: "Sources",
            // Each upstream library is included by one translation unit.
            exclude: ["Vendor"],
            cSettings: [
                .headerSearchPath("Vendor/mldsa"),
                .headerSearchPath("Vendor/mlkem"),
            ]
        ),
    ]
)
