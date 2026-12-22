// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MessageGPT",
    platforms: [.macOS(.v26)],
    products: [.executable(name: "MessageGPT", targets: ["MessageGPT"])],
    targets: [
        .executableTarget(name: "MessageGPT", path: "Sources/MessageGPT")
    ]
)
