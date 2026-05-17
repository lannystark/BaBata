// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "BaBaTa",
    platforms: [.macOS(.v13)],
    products: [
        .executable(
            name: "BaBaTa",
            targets: ["BaBaTa"]
        )
    ],
    targets: [
        .executableTarget(
            name: "BaBaTa",
            path: "BaBaTa"
        )
    ]
)
