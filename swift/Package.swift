// swift-tools-version:5.9

// voxgig/station (Swift). The library takes voxgig/struct and
// voxgig/plugin, and loads no sekreto. The tests add voxgig/omni. `make
// vendor` links the three checkouts under vendor/, so this manifest names
// fixed paths.
import Foundation
import PackageDescription

let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

// A path dependency's identity is its last path component, and struct's
// `struct/swift` would share this package's `swift`: hence the link.
let structLink = here.appendingPathComponent("vendor/struct").path

// omni is declared only when its link exists, so the library builds with
// no omni checkout (omni register 4.13), as `make build-clean` proves.
// `name:` pins the identity that `.product(package:)` names.
let omniLink = here.appendingPathComponent("vendor/omni").path

let omniPath: String? =
  FileManager.default.fileExists(atPath: omniLink + "/Package.swift") ? omniLink : nil

let package = Package(
  name: "VoxgigStation",
  products: [
    .library(name: "VoxgigStation", targets: ["VoxgigStation"])
  ],
  dependencies: [
    .package(name: "VoxgigStruct", path: structLink)
  ] + (nil == omniPath
    ? []
    : [.package(name: "VoxgigOmni", path: omniPath!)]),
  targets: [
    // plugin's Swift port is sources with no manifest. A generated SDK
    // with `secrets` declares a `VoxgigPlugin` target of its own, and
    // SwiftPM takes one target of a name in a build, so this copy is
    // built under station's.
    .target(name: "VoxgigStationPlugin", path: "vendor/plugin/src"),
    .target(
      name: "VoxgigStation",
      dependencies: [
        .product(name: "VoxgigStruct", package: "VoxgigStruct"),
        "VoxgigStationPlugin",
      ],
      path: "Sources/VoxgigStation"),
    .testTarget(
      name: "VoxgigStationTests",
      dependencies: nil == omniPath
        ? ["VoxgigStation"]
        : ["VoxgigStation", .product(name: "Omni", package: "VoxgigOmni")],
      path: "Tests/VoxgigStationTests"),
  ]
)
