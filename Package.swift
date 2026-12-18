// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "MemoPier", platforms: [.macOS(.v14)],
  products: [
    .library(name: "MemoPierKit", targets: ["MemoPierKit"]),
    .library(name: "MemoPierWire", targets: ["MemoPierWire"]),
    .executable(name: "memopier", targets: ["MemoPierCLI"]),
    .executable(name: "memopier-hook", targets: ["MemoPierHook"]),
    .executable(name: "memopier-writer", targets: ["MemoPierWriter"]),
  ],
  targets: [
    .target(name: "MemoPierWire"),
    .target(
      name: "MemoPierKit", dependencies: ["MemoPierWire"], path: "Sources",
      exclude: [
        "MemoPierWire", "MemoPierCLI", "MemoPierHook", "MemoPierWriter", "MemoPierWriterKit",
        "HerdwayShared/provenance.json",
      ],
      sources: [
        "MemoPierKit", "HerdwayShared/Parsing/FrontMatter.swift", "HerdwayShared/Parsing/TOML.swift",
        "HerdwayShared/Writes/OrderedJSON.swift", "HerdwayShared/Writes/JSONSplice.swift",
        "HerdwayShared/Writes/LineDiff.swift",
      ],
      resources: [
        .copy("TokenizerResources"), .copy("RuleResources"), .copy("SelfTestResources"),
        .copy("ThirdPartyNotices"),
      ],
      linkerSettings: [.linkedLibrary("sqlite3")]),
    .executableTarget(name: "MemoPierCLI", dependencies: ["MemoPierKit", "MemoPierWire"]),
    .executableTarget(name: "MemoPierHook", dependencies: ["MemoPierWire"]),
    .target(name: "MemoPierWriterKit", dependencies: ["MemoPierKit", "MemoPierWire"]),
    .executableTarget(name: "MemoPierWriter", dependencies: ["MemoPierWriterKit"]),
    .testTarget(name: "MemoPierTests", dependencies: ["MemoPierKit", "MemoPierWire", "MemoPierWriterKit"]),
  ]
)
