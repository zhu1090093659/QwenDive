// swift-tools-version: 6.0
import PackageDescription

let commonSwiftSettings: [SwiftSetting] = [
  .unsafeFlags(["-swift-version", "5"])
]

let package = Package(
  name: "QwenDiveMac",
  platforms: [.macOS(.v14)],
  products: [
    .library(name: "QwenDiveCore", targets: ["QwenDiveCore"]),
    .executable(name: "QwenDiveApp", targets: ["QwenDiveApp"]),
  ],
  dependencies: [
    .package(url: "https://github.com/k2-fsa/sherpa-onnx", revision: "4d40f91e0ddedf4bc7937aee5a2ca5862785a745"),
  ],
  targets: [
    .target(
      name: "QwenDiveCore",
      path: "Sources/QwenDiveCore",
      swiftSettings: commonSwiftSettings,
      linkerSettings: [.linkedLibrary("sqlite3")]
    ),
    .target(
      name: "QwenDiveNet",
      dependencies: ["QwenDiveCore"],
      path: "Sources/QwenDiveNet",
      swiftSettings: commonSwiftSettings
    ),
    .target(
      name: "QwenDivePlatform",
      dependencies: [
        "QwenDiveCore",
        .product(name: "sherpa-onnx", package: "sherpa-onnx"),
      ],
      path: "Sources/QwenDivePlatform",
      swiftSettings: commonSwiftSettings,
      linkerSettings: [
        .linkedLibrary("c++"),
        .linkedFramework("Accelerate"),
        .linkedFramework("AVFoundation"),
        .linkedFramework("ScreenCaptureKit"),
        .linkedFramework("CoreGraphics"),
        .linkedFramework("ApplicationServices"),
      ]
    ),
    .executableTarget(
      name: "QwenDiveApp",
      dependencies: ["QwenDiveCore", "QwenDiveNet", "QwenDivePlatform"],
      path: "Sources/QwenDiveApp",
      swiftSettings: commonSwiftSettings
    ),
    .testTarget(
      name: "QwenDiveCoreTests",
      dependencies: ["QwenDiveCore"],
      path: "Tests/QwenDiveCoreTests",
      swiftSettings: commonSwiftSettings
    ),
    .testTarget(
      name: "QwenDiveNetTests",
      dependencies: ["QwenDiveNet"],
      path: "Tests/QwenDiveNetTests",
      swiftSettings: commonSwiftSettings
    ),
    .testTarget(
      name: "QwenDivePlatformTests",
      dependencies: ["QwenDivePlatform", "QwenDiveCore"],
      path: "Tests/QwenDivePlatformTests",
      swiftSettings: commonSwiftSettings
    ),
  ]
)