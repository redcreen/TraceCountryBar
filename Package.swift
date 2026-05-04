// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TraceCountryBar",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .executable(name: "TraceCountryBar", targets: ["TraceCountryBar"]),
    ],
    targets: [
        .executableTarget(
            name: "TraceCountryBar",
            path: "Sources"
        ),
    ]
)
