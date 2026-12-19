// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AirRelay",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "air-relay", targets: ["AirRelay"])],
    dependencies: [.package(path: "../ios/AirAgentsCore")],
    targets: [.executableTarget(name: "AirRelay", dependencies: [
        .product(name: "RelayCore", package: "AirAgentsCore")
    ]), .testTarget(name: "AirRelayTests", dependencies: ["AirRelay"])]
)
