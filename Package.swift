// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "swift-open-dmx-usb",
    platforms: [.macOS(.v13)],
    products: [.library(name: "OpenDMXUSB", targets: ["OpenDMXUSB"])],
    targets: [
        .target(name: "COpenDMX"),
        .target(name: "OpenDMXUSB", dependencies: ["COpenDMX"]),
        .testTarget(name: "OpenDMXUSBTests", dependencies: ["OpenDMXUSB"])
    ]
)
