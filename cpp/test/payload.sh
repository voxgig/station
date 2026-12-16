#!/bin/sh
# RUN: make payload-check
#
# The sdkgen-station payload laid out as a generated SDK lays it out:
# env-only unless the SDK's `secrets` build compiles sekreto beside it,
# and through that copy where it does.

set -e

USAGE="usage: payload.sh BUILD PAYLOAD STRUCT SEKRETO PLUGIN"
BUILD=${1:?$USAGE}
PAYLOAD=${2:?$USAGE}
STRUCT=${3:?$USAGE}
SEKRETO=${4:?$USAGE}
PLUGIN=${5:?$USAGE}
CXX=${CXX:-g++}

fail() {
  echo "station: $1" >&2
  exit 1
}

SDK="$BUILD/payload"
rm -rf "$SDK"
mkdir -p "$SDK/feature/station" "$SDK/utility/voxgigstruct"
cp "$PAYLOAD"/*.hpp "$SDK/feature/station/"
cp "$STRUCT"/cpp/src/*.hpp "$SDK/utility/voxgigstruct/"

cat > "$SDK/probe.cpp" <<'EOF'
#include "feature/station/voxgig_station.hpp"

std::string probe() {
  vstation::SecretBroker broker(vstation::parse_json("[{\"kind\":\"env\"}]"));
  return broker.value("probe", "probe.key");
}
EOF

# A generated SDK passes no include path: everything is relative.
expect() {
  rm -f "$SDK/probe.o"
  (cd "$SDK" && $CXX -std=c++17 -O0 -c probe.cpp -o probe.o) || fail "$1: the probe does not compile"
  switched=no
  if (cd "$SDK" && $CXX -std=c++17 -dM -E probe.cpp) | grep -q '^#define VXSTN_SEKRETO '; then
    switched=yes
  fi
  calls=no
  if nm -C -u "$SDK/probe.o" | grep -q 'sekreto::Sekreto::tryget'; then
    calls=yes
  fi
  [ "$switched" = "$2" ] || fail "$1: VXSTN_SEKRETO defined: $switched, wanted $2"
  [ "$calls" = "$2" ] || fail "$1: the broker calls sekreto: $calls, wanted $2"
}

expect "an SDK without secrets" no

# sdkgen vendors sekreto's headers naming plugin's by a sibling path.
mkdir -p "$SDK/sekreto" "$SDK/plugin"
cp "$SEKRETO"/cpp/src/*.hpp "$SDK/sekreto/"
cp "$PLUGIN"/cpp/src/*.hpp "$SDK/plugin/"
for header in "$PLUGIN"/cpp/src/*.hpp; do
  name=$(basename "$header")
  sed -i.orig "s|#include \"$name\"|#include \"../plugin/$name\"|" "$SDK"/sekreto/*.hpp
done
rm -f "$SDK"/sekreto/*.orig

mkdir -p "$SDK/feature/secrets"
cp -R "$SDK/sekreto" "$SDK/plugin" "$SDK/feature/secrets/"
expect "an SDK carrying sekreto's source with no secrets build" no

rm -rf "$SDK/feature/secrets"
mkdir -p "$SDK/feature/secrets"
echo 'FEATURE_SRCS += feature/secrets/kinds.cpp' > "$SDK/feature/secrets/kinds.mk"
expect "an SDK whose secrets build carries no sekreto" no

cp -R "$SDK/sekreto" "$SDK/plugin" "$SDK/feature/secrets/"
expect "an SDK with secrets" yes

echo "payload: env-only without the SDK's sekreto, and through it with"
