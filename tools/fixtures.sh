#!/usr/bin/env bash
# Generates the SDKs the integration suites run against, from the OpenAPI
# definitions in test/api/, with this checkout's sdkgen-station feature,
# and links each one's station dependency to the port under test.
#
#   tools/fixtures.sh <dir>     then STATION_TEST_SDKS=<dir> for the suites
#
# Needs node and npm with access to the registry, and the typescript and
# javascript ports installed and built, since the generated SDKs are built
# against them. Needs composer too, which installs the php SDK into an
# application the way a user would, and the sekreto, plugin and struct
# checkouts station's php port requires (SEKRETO_HOME, PLUGIN_HOME and
# STRUCT_HOME, or siblings).
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=${1:?usage: tools/fixtures.sh <dir>}
CREATE_SDKGEN=${CREATE_SDKGEN:-0.35.0}

mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)

for f in typescript/dist/src/index.js typescript/node_modules javascript/node_modules; do
  if [ ! -e "$ROOT/$f" ]; then
    echo "fixtures: $f is missing: install and build the typescript and javascript ports first" >&2
    exit 1
  fi
done

if ! command -v composer >/dev/null; then
  echo "fixtures: composer is missing: the php SDK is installed with it" >&2
  exit 1
fi

checkout() {
  local var=$1 name=$2 marker=$3
  local dir=${!var:-$ROOT/../$name}
  if [ ! -e "$dir/$marker" ]; then
    echo "fixtures: voxgig/$name is missing: set $var" >&2
    return 1
  fi
  (cd "$dir" && pwd)
}

SEKRETO=$(checkout SEKRETO_HOME sekreto php/src/Sekreto.php)
PLUGIN=$(checkout PLUGIN_HOME plugin php/src/plugin.php)
STRUCT=$(checkout STRUCT_HOME struct php/src/Struct.php)

. "$ROOT/tools/sdkgen.sh"

# An application that requires the php SDK, installed from path repositories
# with packagist.org off, so this checkout's php port is the station it gets.
# What station requires ships no composer.json Composer can read, so the
# application declares each one as a package, from its checkout, as
# php/README.md's does.
composer_app() {
  local dir=$1 sdk=$2
  local log="$OUT/$dir.log"
  rm -rf "${OUT:?}/$dir" "$log"
  mkdir -p "$OUT/$dir"
  node - "$OUT/$dir/composer.json" "$OUT/$sdk" "$ROOT/php" "$SEKRETO" "$PLUGIN" "$STRUCT" <<'EOF'
const Fs = require('node:fs')
const [file, sdk, station, sekreto, plugin, struct] = process.argv.slice(2)
const pkg = (dir, version) => ({
  name: JSON.parse(Fs.readFileSync(dir + '/composer.json', 'utf8')).name,
  version: Fs.readFileSync(version, 'utf8').trim(),
  url: dir,
})
const deps = [pkg(sdk, sdk + '/VERSION'), pkg(station, station + '/../VERSION')]
const checkout = (name, url, require = {}) => ({
  type: 'package',
  package: { name, version: '0.0.0', require, dist: { type: 'path', url } },
})
Fs.writeFileSync(file, JSON.stringify({
  require: Object.fromEntries(deps.map((d) => [d.name, d.version])),
  repositories: deps.map((d) => ({
    type: 'path', url: d.url, options: { symlink: true, versions: { [d.name]: d.version } },
  })).concat([
    checkout('voxgig/sekreto', sekreto, { 'voxgig/plugin': '*' }),
    checkout('voxgig/plugin', plugin),
    checkout('voxgig/struct', struct),
    { 'packagist.org': false },
  ]),
}, null, 2) + '\n')
EOF
  (cd "$OUT/$dir" && step "$log" composer install --no-interaction --no-progress)
  echo "fixtures: $dir: installed, with voxgig/station from php"
}

TASKPAD="$ROOT/test/api/taskpad/taskpad-1.0.0-openapi-3.0.0.yaml"

generate taskpad taskpad-sdk "$TASKPAD" station ts rb php perl py go
generate gnarly-pets gnarly-pets-sdk "$ROOT/test/api/gnarly-pets/gnarly-pets-1.0.0-openapi-3.0.0.yaml" station ts js
generate solardemo voxgig-solardemo-sdk "$ROOT/test/api/solardemo/solardemo-1.0.0-openapi-3.0.0.yaml" station ts
# Without the station feature: what connect() and adopt() retrofit.
generate taskpad taskpad-plain-sdk "$TASKPAD" retry ts js rb php perl py

install taskpad-sdk/ts @voxgig/station typescript
install gnarly-pets-sdk/ts @voxgig/station typescript
install voxgig-solardemo-sdk/ts @voxgig/station typescript
install gnarly-pets-sdk/js @voxgig/station-js javascript
install taskpad-plain-sdk/ts @voxgig/station typescript
install taskpad-plain-sdk/js @voxgig/station-js javascript
composer_app taskpad-php-app taskpad-sdk/php
composer_app taskpad-plain-php-app taskpad-plain-sdk/php

echo "fixtures: done; run the suites with STATION_TEST_SDKS=$OUT"
