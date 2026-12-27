// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
  name: "flutter_background_location_tracker",
  platforms: [
    .iOS("13.0")
  ],
  products: [
    .library(
      name: "flutter-background-location-tracker",
      targets: ["flutter_background_location_tracker"]
    )
  ],
  dependencies: [
    .package(name: "FlutterFramework", path: "../FlutterFramework")
  ],
  targets: [
    // Objective-C, because only that can run code when the app launches. A
    // target cannot mix languages. CocoaPods builds both into one module.
    .target(
      name: "flutter_background_location_tracker_launch",
      linkerSettings: [
        .linkedFramework("UIKit")
      ]
    ),
    .target(
      name: "flutter_background_location_tracker",
      dependencies: [
        "flutter_background_location_tracker_launch",
        .product(name: "FlutterFramework", package: "FlutterFramework"),
      ],
      resources: [
        .process("PrivacyInfo.xcprivacy")
      ],
      linkerSettings: [
        .linkedLibrary("sqlite3")
      ]
    ),
    .testTarget(
      name: "flutter_background_location_trackerTests",
      dependencies: ["flutter_background_location_tracker"]
    )
  ]
)
