// swift-tools-version: 5.9
// DPmuscle's native layer for the iPad, as a Swift package that Flutter adds to the app.

import PackageDescription

let package = Package(
    name: "dpmuscle_ios",
    platforms: [
        .iOS("15.0")
    ],
    products: [
        .library(name: "dpmuscle-ios", targets: ["dpmuscle_ios"])
    ],
    dependencies: [
        // Provided by Flutter next to this package when it builds the app.
        .package(name: "FlutterFramework", path: "../FlutterFramework"),
        // Google's hand tracker. The version is fixed on purpose: its Swift interface changed
        // between the 1.x releases, and the code here is written for this one.
        .package(url: "https://github.com/google-ai-edge/mediapipe", exact: "1.3.0"),
    ],
    targets: [
        .target(
            name: "dpmuscle_ios",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework"),
                .product(name: "MediaPipeTasksVision", package: "mediapipe"),
            ]
        )
    ]
)
