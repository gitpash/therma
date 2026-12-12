// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "therma",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "ThermaCore", targets: ["ThermaCore"]),
        .executable(name: "therma-probe", targets: ["therma-probe"]),
        .executable(name: "ThermaApp", targets: ["ThermaApp"]),
        .executable(name: "thermad", targets: ["thermad"]),
    ],
    targets: [
        .target(
            name: "CThermaIO",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
        .target(
            name: "ThermaCore",
            dependencies: ["CThermaIO"],
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
        .executableTarget(
            name: "therma-probe",
            dependencies: ["ThermaCore"]
        ),
        .executableTarget(
            name: "ThermaApp",
            dependencies: ["ThermaCore"]
        ),
        .executableTarget(
            name: "thermad",
            dependencies: ["ThermaCore"]
        ),
        .testTarget(
            name: "ThermaCoreTests",
            dependencies: ["ThermaCore"]
        ),
    ]
)
