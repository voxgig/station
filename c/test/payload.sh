#!/bin/sh
# RUN: make payload-check
#
# The sdkgen-station payload laid out and read as a generated SDK's
# Makefile lays out and reads it: env-only without the SDK's sekreto, and
# through it where the SDK compiles one; and on one copy of voxgig/plugin,
# the SDK's where it has one, else the payload's own.

set -e

BUILD=${1:-build}
PAYLOAD=${2:-../sdkgen-station/.sdk/tm/c/feature/station}
SEKRETO=${3:-vendor/sekreto}
PLUGIN=${4:?usage: payload.sh BUILD PAYLOAD SEKRETO PLUGIN STRUCT}
STRUCT=${5:?usage: payload.sh BUILD PAYLOAD SEKRETO PLUGIN STRUCT}
CC=${CC:-cc}
MAKE=${MAKE:-make}
# A generated SDK's own flags, which is how it compiles a payload.
SDKFLAGS="-std=c11 -Wall -Wextra -Wno-unused-parameter -D_GNU_SOURCE -O0 -g"

fail() {
  echo "station: $1" >&2
  exit 1
}

test -f "$BUILD/libvoxgigstruct.a" || fail "payload-check links $BUILD/libvoxgigstruct.a, which is not built"
STRUCTLIB=$(cd "$BUILD" && pwd)/libvoxgigstruct.a

SDK="$BUILD/payload"
rm -rf "$SDK"
mkdir -p "$SDK/feature" "$SDK/utility"
cp -R "$PAYLOAD" "$SDK/feature/station"
ln -s "$(cd "$STRUCT/c/src" && pwd)" "$SDK/utility/struct"

# The SDK Makefile's include path, with struct's value.h on it, and its
# read of every feature's kinds.mk.
cat > "$SDK/Makefile" <<'MK'
INC := -I utility/struct -I feature $(addprefix -iquote ,$(sort $(dir $(wildcard feature/*/*/*.h))))
FEATURE_SRCS :=
-include $(wildcard feature/*/kinds.mk)
inc:
	@echo $(INC)
srcs:
	@echo $(FEATURE_SRCS)
MK

# A program on the three calls station makes into plugin.
cat > "$SDK/calls.c" <<'C'
#include <string.h>
#include "station/voxgig_station.h"

int main(void) {
  vxstn_val* merged = vxstn_parse_json("{\"b\":{\"order\":{\"after\":\"a\"}},\"a\":{}}", NULL);
  vxstn_val* ordered = vxstn_resolve_order(merged, NULL);
  vxstn_val* config = vxstn_parse_json(
      "{\"station\":1,\"profiles\":{\"default\":{\"api\":{\"a\":{\"base\":\"x\"}},"
      "\"sdk\":{\"a$t\":{}}}}}",
      NULL);
  vxstn_val* profile = vxstn_resolve_profile(config, "default", NULL);
  const vxstn_val* block = vxstn_map_get(vxstn_map_get(profile, "sdk"), "a$t");
  const char* base = vxstn_strval(vxstn_map_get(block, "base"));
  const char* first = vxstn_strval(vxstn_map_get(vxstn_list_get(ordered, 0), "name"));

  if (!vxstn_check_instance_name("a") || vxstn_check_instance_name("1a")) return 1;
  if (NULL == first || 0 != strcmp("a", first)) return 2;
  if (NULL == base || 0 != strcmp("x", base)) return 3;
  return 0;
}
C

# A make of its own, not a sub-make: one prints the directories it enters.
ask() {
  (cd "$SDK" && MAKEFLAGS='' MAKELEVEL='' $MAKE -s "$1")
}

inc() {
  ask inc
}

# What the payload's store calls, compiled as the SDK compiles it.
calls() {
  flags=$(inc)
  # shellcheck disable=SC2086
  (cd "$SDK" && $CC -c feature/station/voxgig_station_secrets.c $CFLAGS $flags -o store.o)
  nm -u "$SDK/store.o" | sed -n 's/^ *U //p' | sed 's/@.*//' | sort -u
}

has() {
  printf '%s\n' "$2" | grep -qx "$1"
}

envonly() {
  case " $(inc) " in *" -DVXSTN_SDK_SEKRETO "*) fail "$1: kinds.mk switched sekreto on" ;; esac
  got=$(calls)
  has getenv "$got" || fail "$1: the store does not read the environment"
  if has sek_new "$got"; then fail "$1: the store calls sekreto"; fi
}

# The five plugin files kinds.mk has the SDK compile, out of directory $2.
compiles() {
  want=""
  for name in value types ref order config; do want="$want $2/$name.c"; done
  got=$(ask srcs | tr ' ' '\n' | grep '/plugin/' | sort | tr '\n' ' ')
  want=$(printf '%s\n' $want | sort | tr '\n' ' ')
  test "$got" = "$want" || fail "$1: kinds.mk compiles '$got' of plugin, not '$want'"
}

# The plugin header station's sources are compiled against.
header() {
  flags=$(inc)
  # shellcheck disable=SC2086
  (cd "$SDK" && $CC -M feature/station/voxgig_station_feature.c $SDKFLAGS $flags) |
    tr ' \\' '\n\n' | grep '/plugin/order\.h$' | sort -u | tr '\n' ' '
}

# The whole payload and what kinds.mk adds, compiled and linked as the SDK
# does, with station's three calls into plugin run.
links() {
  flags=$(inc)
  objs=""
  n=0
  for src in "$SDK"/feature/station/*.c $(ask srcs); do
    src=${src#"$SDK"/}
    n=$((n + 1))
    # shellcheck disable=SC2086
    (cd "$SDK" && $CC -c "$src" $SDKFLAGS $flags -o "link$n.o") || fail "$1: $src does not compile"
    objs="$objs link$n.o"
  done
  # shellcheck disable=SC2086
  (cd "$SDK" && $CC $SDKFLAGS $flags -o calls calls.c $objs "$STRUCTLIB" -lm) ||
    fail "$1: the payload does not link"
  (cd "$SDK" && ./calls) || fail "$1: a call into plugin failed ($?)"
  rm -f "$SDK"/link*.o "$SDK/calls"
}

case="an SDK without secrets"
envonly "$case"
compiles "$case" feature/station/plugin
test "$(header)" = "feature/station/plugin/order.h " || fail "$case: station reads $(header)"
links "$case"

mkdir -p "$SDK/feature/secrets"
cat > "$SDK/feature/secrets/kinds.mk" <<'MK'
FEATURE_SRCS += $(wildcard feature/secrets/sekreto/*.c feature/secrets/plugin/*.c)
MK
case="an SDK whose secrets build carries no sekreto"
envonly "$case"
compiles "$case" feature/station/plugin
links "$case"

mkdir -p "$SDK/feature/secrets/sekreto" "$SDK/feature/secrets/plugin"
cp "$SEKRETO"/src/*.h "$SDK/feature/secrets/sekreto/"
cp "$PLUGIN"/c/src/*.h "$PLUGIN"/c/src/*.c "$SDK/feature/secrets/plugin/"
case="an SDK with secrets"
case " $(inc) " in *" -DVXSTN_SDK_SEKRETO "*) ;; *) fail "$case: kinds.mk left sekreto off" ;; esac
got=$(calls)
if ! { has sek_new "$got" && has sek_try "$got"; }; then
  fail "$case: the store does not call sekreto"
fi
if has getenv "$got"; then fail "$case: the store reads the environment"; fi
srcs=$(ask srcs | tr ' ' '\n')
has feature/secrets/plugin/ref.c "$srcs" || fail "$case: the SDK's plugin is not in its build - the read has no teeth"
if printf '%s\n' "$srcs" | grep -q '^feature/station/plugin/'; then
  fail "$case: kinds.mk compiles a second plugin"
fi
test 15 -eq "$(printf '%s\n' "$srcs" | grep -c '/plugin/')" || fail "$case: a plugin file is compiled twice"
test "$(header)" = "feature/secrets/plugin/order.h " || fail "$case: station reads $(header)"

# The secrets payload still in the tree, and its feature off: nothing else
# compiles the copy whose headers station reads.
rm "$SDK/feature/secrets/kinds.mk"
case="an SDK that carries secrets switched off"
envonly "$case"
compiles "$case" feature/secrets/plugin
test "$(header)" = "feature/secrets/plugin/order.h " || fail "$case: station reads $(header)"
links "$case"

echo "payload: env-only without the SDK's sekreto, and through it with; one plugin, the SDK's where it has one"
