// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "callstatus",
    platforms: [
        .macOS(.v14)
    ],
    dependencies: [
        .package(url: "https://github.com/swift-server-community/mqtt-nio.git", from: "2.11.0"),
    ],
    targets: [
        .executableTarget(
            name: "callstatus",
            dependencies: [
                .product(name: "MQTTNIO", package: "mqtt-nio"),
            ],
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreMediaIO"),
            ]
        )
    ]
)
