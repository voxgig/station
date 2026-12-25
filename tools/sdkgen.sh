# The steps tools/fixtures.sh and tools/traffic.sh share, sourced by both.
# The caller sets ROOT (this checkout), OUT (where the SDKs go) and
# CREATE_SDKGEN, and VALIDPACK_HOME before it generates with `validpack`.
# SDKGEN names an sdkgen release to generate with in place of the one the
# scaffold takes, and SDKGEN_HOME an sdkgen checkout's package root to
# link in its place, for a release not yet published.

step() {
  local log=$1; shift
  if ! "$@" >>"$log" 2>&1; then
    echo "fixtures: failed: $* (log: $log)" >&2
    tail -20 "$log" >&2
    exit 1
  fi
}

# <features> names sdkgen features to add. Two name a package instead:
# `station` is this checkout's sdkgen-station, and `validpack` the checkout
# of voxgig/sdkgen-validpack at VALIDPACK_HOME, with its ts-seed and ts-mock.
generate() {
  local name=$1 dir=$2 def=$3 features=$4; shift 4
  local log="$OUT/$dir.log"
  echo "fixtures: $dir: generating ($*, with $features)"
  rm -rf "${OUT:?}/$dir" "$log"
  (cd "$OUT" && step "$log" npm create "@voxgig/sdkgen@$CREATE_SDKGEN" -- "$name" -o "$dir" -d "$def")
  (
    cd "$OUT/$dir/.sdk"
    local from
    # An older scaffold caps no aontu, and its models call functions that
    # later releases of aontu lack.
    if grep -q '"aontu": ">=0.76.3"' package.json; then
      step "$log" npm install --no-audit --no-fund 'aontu@~0.76.3'
    fi
    if [ -n "${SDKGEN_HOME:-}" ]; then
      step "$log" link_sdkgen "$SDKGEN_HOME"
      from=" from $SDKGEN_HOME at $(git -C "$SDKGEN_HOME" rev-parse --short HEAD 2>/dev/null || echo 'no commit')"
    elif [ -n "${SDKGEN:-}" ]; then
      step "$log" npm install --no-audit --no-fund "@voxgig/sdkgen@$SDKGEN"
    fi
    echo "fixtures: $dir: sdkgen $(npx --no-install voxgig-sdkgen --version)${from:-}"
    for target in "$@"; do
      step "$log" npx --no-install voxgig-sdkgen target add "$target"
    done
    for feature in $features; do
      if [ station = "$feature" ]; then
        mkdir -p node_modules/@voxgig
        ln -sfn "$ROOT/sdkgen-station" node_modules/@voxgig/sdkgen-station
        step "$log" npx --no-install voxgig-sdkgen package add @voxgig/sdkgen-station
      elif [ validpack = "$feature" ]; then
        mkdir -p node_modules/@voxgig
        ln -sfn "${VALIDPACK_HOME:?}" node_modules/@voxgig/sdkgen-validpack
        step "$log" npx --no-install voxgig-sdkgen package add @voxgig/sdkgen-validpack
      else
        step "$log" npx --no-install voxgig-sdkgen feature add "$feature"
      fi
    done
    step "$log" npm run generate
  )
}

# The checkout is linked into the project's node_modules, and so are the
# checkout's own copies of its peers, in place of the project's, which
# are moved aside: TypeScript cannot name a type from a second copy, and
# the checkout is left as it is.
link_sdkgen() {
  node - "$1" <<'EOF'
const Fs = require('node:fs')
const Path = require('node:path')
const home = Fs.realpathSync(process.argv[2])
const peers = Object.keys(require(Path.join(home, 'package.json')).peerDependencies || {})
for (const name of ['@voxgig/sdkgen', ...peers]) {
  const from = '@voxgig/sdkgen' === name ? home : Path.join(home, 'node_modules', name)
  if (!Fs.existsSync(from)) { continue }
  const at = Path.join('node_modules', name)
  const aside = Path.join('node_modules', '.sdkgen-aside', name)
  if (null != Fs.lstatSync(at, { throwIfNoEntry: false })) {
    Fs.mkdirSync(Path.dirname(aside), { recursive: true })
    Fs.renameSync(at, aside)
  }
  Fs.mkdirSync(Path.dirname(at), { recursive: true })
  Fs.symlinkSync(from, at)
  console.log('linked ' + at + ' -> ' + from)
}
EOF
}

# npm installs a peer dependency it can resolve, which would give the SDK the
# published station; --legacy-peer-deps stops that, and the link puts the port
# under test where the SDK looks for it.
install() {
  local sdk=$1 package=$2 port=$3
  local log="$OUT/$sdk.log"
  (
    cd "$OUT/$sdk"
    step "$log" npm install --no-audit --no-fund --legacy-peer-deps
    mkdir -p node_modules/@voxgig
    rm -rf "node_modules/$package"
    ln -s "$ROOT/$port" "node_modules/$package"
    if node -e 'process.exit(require("./package.json").scripts.build ? 0 : 1)'; then
      step "$log" npm run build
    fi
  )
  echo "fixtures: $sdk: installed, with $package from $port"
}

# A generated package that takes no station: validpack's seed library and mock.
build() {
  local dir=$1
  local log="$OUT/$dir.log"
  (
    cd "$OUT/$dir"
    step "$log" npm install --no-audit --no-fund
    step "$log" npm run build
  )
  echo "fixtures: $dir: built"
}
