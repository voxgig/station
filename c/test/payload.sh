#!/bin/sh
# RUN: make payload-check
#
# The sdkgen-station payload laid out and read as a generated SDK's
# Makefile lays out and reads it: env-only without the SDK's sekreto, and
# through it where the SDK compiles one.

set -e

BUILD=${1:-build}
PAYLOAD=${2:-../sdkgen-station/.sdk/tm/c/feature/station}
SEKRETO=${3:-vendor/sekreto}
PLUGIN=${4:?usage: payload.sh BUILD PAYLOAD SEKRETO PLUGIN}
CC=${CC:-cc}
MAKE=${MAKE:-make}

fail() {
  echo "station: $1" >&2
  exit 1
}

SDK="$BUILD/payload"
rm -rf "$SDK"
mkdir -p "$SDK/feature/station"
cp "$PAYLOAD"/* "$SDK/feature/station/"

# The SDK Makefile's include path and its read of every feature's kinds.mk.
cat > "$SDK/Makefile" <<'EOF'
INC := -I feature $(addprefix -iquote ,$(sort $(dir $(wildcard feature/*/*/*.h))))
-include $(wildcard feature/*/kinds.mk)
inc:
	@echo $(INC)
EOF

# A make of its own, not a sub-make: one prints the directories it enters.
inc() {
  (cd "$SDK" && MAKEFLAGS='' MAKELEVEL='' $MAKE -s inc)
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

envonly "an SDK without secrets"

mkdir -p "$SDK/feature/secrets"
cat > "$SDK/feature/secrets/kinds.mk" <<'EOF'
FEATURE_SRCS += $(wildcard feature/secrets/sekreto/*.c feature/secrets/plugin/*.c)
EOF
envonly "an SDK whose secrets build carries no sekreto"

mkdir -p "$SDK/feature/secrets/sekreto" "$SDK/feature/secrets/plugin"
cp "$SEKRETO"/src/*.h "$SDK/feature/secrets/sekreto/"
cp "$PLUGIN"/c/src/*.h "$SDK/feature/secrets/plugin/"
case " $(inc) " in *" -DVXSTN_SDK_SEKRETO "*) ;; *) fail "an SDK with secrets: kinds.mk left sekreto off" ;; esac
got=$(calls)
if ! { has sek_new "$got" && has sek_try "$got"; }; then
  fail "an SDK with secrets: the store does not call sekreto"
fi
if has getenv "$got"; then fail "an SDK with secrets: the store reads the environment"; fi

echo "payload: env-only without the SDK's sekreto, and through it with"
