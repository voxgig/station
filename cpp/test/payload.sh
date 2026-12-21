#!/bin/sh
# RUN: make payload-check
#
# The sdkgen-station payload laid out and built as a generated SDK lays
# it out and builds it: env-only unless the SDK's `secrets` build
# compiles sekreto beside it, and through that copy where it does; and
# on one copy of voxgig/plugin, the SDK's where it compiles one, else
# the payload's own.

set -e

USAGE="usage: payload.sh BUILD PAYLOAD STRUCT SEKRETO PLUGIN"
BUILD=${1:?$USAGE}
PAYLOAD=${2:?$USAGE}
STRUCT=${3:?$USAGE}
SEKRETO=${4:?$USAGE}
PLUGIN=${5:?$USAGE}
CXX=${CXX:-g++}
MAKE=${MAKE:-make}

fail() {
  echo "station: $1" >&2
  exit 1
}

SDK="$BUILD/payload"
rm -rf "$SDK"
mkdir -p "$SDK/feature" "$SDK/utility/voxgigstruct"
cp -R "$PAYLOAD" "$SDK/feature/station"
cp "$STRUCT"/cpp/src/*.hpp "$SDK/utility/voxgigstruct/"

# The generated Makefile's own rules for a gated feature's payload, and
# its flags. A generated SDK passes no include path: every include in it
# is relative.
cat > "$SDK/Makefile" <<'MK'
CXXFLAGS := -std=c++17 -O0 -g -Wall -Wextra -Wno-unused-parameter -pthread
FEATURE_SRCS :=
FEATURE_LIBS :=
-include $(wildcard feature/*/kinds.mk)
FEATURE_OBJS := $(FEATURE_SRCS:.cpp=.o)
FEATURE_ARCHIVE := $(if $(strip $(FEATURE_SRCS)),libsdkfeature.a,)
srcs:
	@echo $(FEATURE_SRCS)
%.o: %.cpp
	$(CXX) $(CXXFLAGS) -c $< -o $@
libsdkfeature.a: $(FEATURE_OBJS)
	@rm -f $@
	ar rcs $@ $(FEATURE_OBJS)
probe.out: probe.cpp $(FEATURE_ARCHIVE)
	$(CXX) $(CXXFLAGS) $< -o $@ $(FEATURE_ARCHIVE) $(FEATURE_LIBS)
MK

# The broker, and the three calls station makes into plugin.
cat > "$SDK/probe.cpp" <<'EOF'
#include "feature/station/voxgig_station.hpp"

std::string probe() {
  vstation::SecretBroker broker(vstation::parse_json("[{\"kind\":\"env\"}]"));
  return broker.value("probe", "probe.key");
}

int main() {
  if (!vstation::check_instance_name("a") || vstation::check_instance_name("1a")) {
    return 1;
  }
  auto ordered = vstation::resolve_order(
      vstation::parse_json("{\"b\":{\"order\":{\"after\":\"a\"}},\"a\":{}}"));
  if (2 != ordered.size() || "a" != ordered[0].name) {
    return 2;
  }
  auto profile = vstation::resolve_profile(
      vstation::parse_json("{\"station\":1,\"profiles\":{\"default\":{"
                           "\"api\":{\"a\":{\"base\":\"x\"}},\"sdk\":{\"a$t\":{}}}}}"),
      "default");
  if ("x" != profile.sdk.get("a$t").get("base").str_or("")) {
    return 3;
  }
  return 0;
}
EOF

# A make of its own, not a sub-make: one prints the directories it enters.
ask() {
  (cd "$SDK" && MAKEFLAGS='' MAKELEVEL='' $MAKE -s CXX="$CXX" "$@")
}

# The plugin header the probe's one translation unit reads.
header() {
  (cd "$SDK" && $CXX -std=c++17 -M probe.cpp) | tr ' \\' '\n\n' |
    grep '/plugin/order\.hpp$' | sed 's|feature/station/\.\./|feature/|' | sort -u | tr '\n' ' '
}

# The probe compiled and linked as the SDK builds a test, and run.
links() {
  rm -f "$SDK/probe.out" "$SDK/libsdkfeature.a"
  ask -j4 probe.out || fail "$1: the probe does not build"
  (cd "$SDK" && ./probe.out) || fail "$1: a call into plugin failed ($?)"
}

# $2: whether the broker goes through the SDK's sekreto. $3: the copy of
# plugin the header reads and the build compiles.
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

  [ "$(header)" = "feature/$3/plugin/order.hpp " ] || fail "$1: station reads $(header)"
  srcs=$(ask srcs | tr ' ' '\n')
  own=$(printf '%s\n' "$srcs" | grep '^feature/station/plugin/' | sort | tr '\n' ' ')
  if [ station = "$3" ]; then
    want=""
    for name in config order ref types value; do want="${want}feature/station/plugin/$name.cpp "; done
    [ "$own" = "$want" ] || fail "$1: kinds.mk compiles '$own' of plugin, not '$want'"
  else
    [ -z "$own" ] || fail "$1: kinds.mk compiles a second plugin: $own"
    printf '%s\n' "$srcs" | grep -qx 'feature/secrets/plugin/ref.cpp' ||
      fail "$1: the SDK's plugin is not in its build - the read has no teeth"
  fi
  [ "$(printf '%s\n' "$srcs" | grep -c '/plugin/ref\.cpp$')" = 1 ] || fail "$1: not one plugin in the build"
  links "$1"
}

expect "an SDK without secrets" no station

# sdkgen vendors sekreto naming plugin's headers by a sibling path.
mkdir -p "$SDK/sekreto" "$SDK/plugin"
cp "$SEKRETO"/cpp/src/*.hpp "$SEKRETO"/cpp/src/*.cpp "$SDK/sekreto/"
cp "$PLUGIN"/cpp/src/*.hpp "$PLUGIN"/cpp/src/*.cpp "$SDK/plugin/"
for header in "$PLUGIN"/cpp/src/*.hpp; do
  name=$(basename "$header")
  sed -i.orig "s|#include \"$name\"|#include \"../plugin/$name\"|" "$SDK"/sekreto/*.hpp "$SDK"/sekreto/*.cpp
done
rm -f "$SDK"/sekreto/*.orig

mkdir -p "$SDK/feature/secrets"
cp -R "$SDK/sekreto" "$SDK/plugin" "$SDK/feature/secrets/"
expect "an SDK carrying sekreto's source with no secrets build" no station

# The fragment sdkgen generates for the feature, without its wiring unit,
# which needs the SDK's own core.
rm -rf "$SDK/feature/secrets"
mkdir -p "$SDK/feature/secrets"
cat > "$SDK/feature/secrets/kinds.mk" <<'MK'
FEATURE_SRCS += $(wildcard feature/secrets/sekreto/*.cpp feature/secrets/plugin/*.cpp)
MK
expect "an SDK whose secrets build carries no sekreto" no station

cp -R "$SDK/sekreto" "$SDK/plugin" "$SDK/feature/secrets/"
expect "an SDK with secrets" yes secrets

echo "payload: env-only without the SDK's sekreto, and through it with; one plugin, the SDK's where it compiles one"
