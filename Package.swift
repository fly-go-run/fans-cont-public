// swift-tools-version: 6.0

import PackageDescription

let package = Package(
  name: "FansCont",
  platforms: [
    .macOS(.v13)
  ],
  products: [
    .library(name: "FanCore", targets: ["FanCore"]),
    .executable(name: "fan", targets: ["fan"]),
    .executable(name: "fanhelperd", targets: ["fanhelperd"]),
    .executable(name: "fanagent", targets: ["fanagent"]),
    .executable(name: "FansCont", targets: ["FansCont"]),
  ],
  targets: [
    .target(
      name: "CSMC",
      linkerSettings: [
        .linkedFramework("IOKit")
      ]
    ),
    .target(
      name: "FanCore",
      dependencies: ["CSMC"]
    ),
    // Command-line client. Read-only commands work unsigned; writes go through the helper.
    .executableTarget(
      name: "fan",
      dependencies: ["FanCore"]
    ),
    // Root LaunchDaemon. The only process that writes to the SMC.
    .executableTarget(
      name: "fanhelperd",
      dependencies: ["FanCore"]
    ),
    // Per-user LaunchAgent running the automatic control loop.
    .executableTarget(
      name: "fanagent",
      dependencies: ["FanCore"]
    ),
    // App bundle main executable: the menu bar app, plus `register | unregister | status | render` for the command line.
    .executableTarget(
      name: "FansCont",
      dependencies: ["FanCore"],
      linkerSettings: [
        .linkedFramework("ServiceManagement")
      ]
    ),
    .testTarget(
      name: "FanCoreTests",
      dependencies: ["FanCore"]
    ),
  ]
)
