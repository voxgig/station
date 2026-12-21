#!/bin/sh
# RUN: make beside-sdk
#
# A generated SDK with the `secrets` feature builds the voxgig/plugin it
# vendors as a target named `VoxgigPlugin`, and names station's package
# as a dependency. SwiftPM takes one target of a name in a build, so
# station's copy of plugin goes under a name of its own. This lays such
# an SDK out, builds it beside the port, and runs both copies.

set -e

USAGE="usage: beside-sdk.sh BUILD STATION PLUGIN"
BUILD=${1:?$USAGE}
STATION=${2:?$USAGE}
PLUGIN=${3:?$USAGE}

fail() {
  echo "station: $1" >&2
  exit 1
}

SDK="$BUILD/beside-sdk"
rm -rf "$SDK"
mkdir -p "$SDK/Sources/StandInSdk"
ln -s "$PLUGIN/swift/src" "$SDK/Sources/plugin"

cat > "$SDK/Package.swift" <<EOF
// swift-tools-version:5.9
import PackageDescription

let package = Package(
  name: "StandInSdk",
  dependencies: [.package(name: "VoxgigStation", path: "$STATION")],
  targets: [
    .target(name: "VoxgigPlugin", path: "Sources/plugin"),
    .executableTarget(
      name: "StandInSdk",
      dependencies: [
        .product(name: "VoxgigStation", package: "VoxgigStation"),
        "VoxgigPlugin",
      ],
      path: "Sources/StandInSdk"),
  ]
)
EOF

# The SDK's plugin, then the three calls station makes into its own.
cat > "$SDK/Sources/StandInSdk/main.swift" <<'EOF'
import VoxgigPlugin
import VoxgigStation

typealias SJson = VoxgigStation.Json

if !VoxgigPlugin.Refs.checkName(.str("pad")) {
  fatalError("the SDK's plugin refuses a name")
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

(cd "$SDK" && swift build) || fail "an SDK with a VoxgigPlugin target of its own does not build beside the port"
OUT=$(cd "$SDK" && swift run --skip-build StandInSdk) || fail "the stand-in SDK does not run"
[ "beside-sdk: ok" = "$OUT" ] || fail "the stand-in SDK answered: $OUT"
echo "station: an SDK with its own VoxgigPlugin target builds and runs beside the port"
