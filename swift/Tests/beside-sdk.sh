#!/bin/sh
# RUN: make beside-sdk
#
# A generated SDK with the `secrets` feature builds the voxgig/plugin and
# voxgig/sekreto it vendors as targets named `VoxgigPlugin`, `Sekreto` and
# `SekretoPlugins`, and names station's package as a dependency. SwiftPM
# takes one target of a name in a build, so station's copies go under
# names of their own. This lays such an SDK out, builds it beside the
# port, and runs both sets.

set -e

USAGE="usage: beside-sdk.sh BUILD STATION PLUGIN SEKRETO"
BUILD=${1:?$USAGE}
STATION=${2:?$USAGE}
PLUGIN=${3:?$USAGE}
SEKRETO=${4:?$USAGE}

fail() {
  echo "station: $1" >&2
  exit 1
}

SDK="$BUILD/beside-sdk"
rm -rf "$SDK"
mkdir -p "$SDK/Sources/StandInSdk"
ln -s "$PLUGIN/swift/src" "$SDK/Sources/plugin"
ln -s "$SEKRETO/swift/src" "$SDK/Sources/sekreto"
ln -s "$SEKRETO/swift/plugins" "$SDK/Sources/plugins"

cat > "$SDK/Package.swift" <<EOF
// swift-tools-version:5.9
import PackageDescription

let package = Package(
  name: "StandInSdk",
  dependencies: [.package(name: "VoxgigStation", path: "$STATION")],
  targets: [
    .target(name: "VoxgigPlugin", path: "Sources/plugin"),
    .target(name: "Sekreto", dependencies: ["VoxgigPlugin"], path: "Sources/sekreto"),
    .target(
      name: "SekretoPlugins",
      dependencies: ["Sekreto", "VoxgigPlugin"],
      path: "Sources/plugins"),
    .executableTarget(
      name: "StandInSdk",
      dependencies: [
        .product(name: "VoxgigStation", package: "VoxgigStation"),
        "VoxgigPlugin", "Sekreto", "SekretoPlugins",
      ],
      path: "Sources/StandInSdk"),
  ]
)
EOF

# The SDK's plugin and sekreto, then the calls station makes into its own.
cat > "$SDK/Sources/StandInSdk/main.swift" <<'EOF'
import Sekreto
import SekretoPlugins
import VoxgigPlugin
import VoxgigStation

typealias SJson = VoxgigStation.Json

if !VoxgigPlugin.Refs.checkName(.str("pad")) {
  fatalError("the SDK's plugin refuses a name")
}
let own = try Sekreto(
  specs: [
    ProviderSpec(kind: "memory", values: Ordered([("PAD_APIKEY", "sdk-key")])),
    ProviderSpec(kind: "hashicorp", addr: "https://vault.example", token: "t"),
  ], plugins: SekretoPlugins.allplugins)
if "sdk-key" != (try own.tryget("pad.apikey")) {
  fatalError("the SDK's sekreto")
}
let broker = try SecretBroker(
  try SJson.parse(
    #"""
    [ { "kind": "memory", "values": { "PAD_APIKEY": "station-key" } },
      { "kind": "hashicorp", "addr": "https://vault.example", "token": "t" } ]
    """#))
if "station-key" != (try broker.value("pad", "pad.apikey")) {
  fatalError("station's sekreto")
}
if !Station.checkInstanceName("pad") || Station.checkInstanceName("1pad") {
  fatalError("station's grammar")
}
let order = try Feature.resolveOrder(
  try SJson.parse(#"{ "b": { "order": { "after": "a" } }, "a": {} }"#), ["b", "a"])
if ["a", "b"] != order.map({ $0.name }) {
  fatalError("station's order")
}
let profile = try Profile.resolveProfile(
  try SJson.parse(
    #"""
    { "station": 1, "profiles": { "default": {
      "api": { "pad": { "base": "http://pad" } }, "sdk": { "pad$eu": {} } } } }
    """#), "default")
if "http://pad" != profile.get("sdk").get("pad$eu").get("base").asStr {
  fatalError("station's ladder")
}
print("beside-sdk: ok")
EOF

(cd "$SDK" && swift build) || fail "an SDK with its own plugin and sekreto targets does not build beside the port"
OUT=$(cd "$SDK" && swift run --skip-build StandInSdk) || fail "the stand-in SDK does not run"
[ "beside-sdk: ok" = "$OUT" ] || fail "the stand-in SDK answered: $OUT"
echo "station: an SDK with its own plugin and sekreto targets builds and runs beside the port"
