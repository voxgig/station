// A port of typescript/src/resolve.ts, which is canonical.

const Fs = require('node:fs')
const { createRequire } = require('node:module')
const Path = require('node:path')

function rootRequire(root) {
  return createRequire(root + Path.sep)
}

// The conditions `import()` reads a package's `exports` with: Node's own
// for ESM, and any the process was started with.
function importConditions(
  argv = process.execArgv,
  nodeOptions = process.env.NODE_OPTIONS ?? '',
  requireModule = true === process.features.require_module,
) {
  const flags = argv.concat(nodeOptions.split(/\s+/))
  const conds = new Set(['node', 'import', 'default'])
  if (!flags.includes('--no-addons')) { conds.add('node-addons') }
  if (requireModule) { conds.add('module-sync') }
  flags.forEach((flag, i) => {
    const named = flag.startsWith('--conditions=') ? flag.slice(13)
      : '--conditions' === flag || '-C' === flag ? flags[i + 1] : undefined
    if (null != named && '' !== named) { conds.add(named) }
  })
  return conds
}

// The file `import()` from `root` reaches for `pkg`. A package without
// `exports` resolves as `require` would.
function importPath(root, pkg, conds = importConditions()) {
  const found = exported(root, pkg)
  return null == found
    ? rootRequire(root).resolve(pkg)
    : exportsTarget(found.dir, found.subpath, found.exports, conds)
}

const PACKAGE_NAME = /^(@[^/]+\/[^/]+|[^@/][^/]*)(\/.*)?$/
const BAD_SEGMENT = /^(\.\.?|node_modules)$/i

function failure(code, message) {
  return Object.assign(new Error(message), { code })
}

function isMap(v) {
  return null != v && 'object' === typeof v && !Array.isArray(v)
}

function readManifest(dir) {
  try { return JSON.parse(Fs.readFileSync(Path.join(dir, 'package.json'), 'utf8')) }
  catch { return undefined }
}

function isDir(path) {
  try { return Fs.statSync(path).isDirectory() }
  catch { return false }
}

function packageScope(root) {
  for (let dir = root; 'node_modules' !== Path.basename(dir); dir = Path.dirname(dir)) {
    if (Fs.existsSync(Path.join(dir, 'package.json'))) { return dir }
    if (Path.dirname(dir) === dir) { return undefined }
  }
  return undefined
}

function exported(root, pkg) {
  const m = PACKAGE_NAME.exec(pkg)
  if (null == m) { return undefined }
  const subpath = '.' + (m[2] ?? '')

  const scope = packageScope(root)
  const own = null == scope ? undefined : readManifest(scope)
  if (null != scope && null != own?.exports && m[1] === own.name) {
    return { dir: scope, subpath, exports: own.exports }
  }

  for (const folder of rootRequire(root).resolve.paths(pkg) ?? []) {
    const dir = Path.join(folder, m[1])
    if (isDir(dir)) {
      const exports = readManifest(dir)?.exports
      return null == exports ? undefined : { dir, subpath, exports }
    }
  }
  return undefined
}

function exportsTarget(dir, subpath, exports, conds) {
  const manifest = Path.join(dir, 'package.json')
  const keys = isMap(exports) ? Object.keys(exports) : []
  const dotted = keys.filter((k) => k.startsWith('.')).length
  if (0 < dotted && dotted < keys.length) {
    throw failure('ERR_INVALID_PACKAGE_CONFIG', '"exports" in ' + manifest +
      ' mixes subpath keys with condition keys')
  }

  const main = 0 === dotted ? exports : exports['.']
  const found = '.' !== subpath
    ? (0 < dotted ? subpathTarget(dir, subpath, exports, conds) : undefined)
    : (undefined === main ? undefined : target(dir, main, undefined, conds))

  if (null == found) {
    throw failure('ERR_PACKAGE_PATH_NOT_EXPORTED', ('.' === subpath
      ? 'No "exports" main defined'
      : 'Package subpath \'' + subpath + '\' is not defined by "exports"') +
      ' in ' + manifest)
  }
  return found
}

function subpathTarget(dir, subpath, map, conds) {
  if (Object.hasOwn(map, subpath) && !subpath.includes('*') && !subpath.endsWith('/')) {
    return target(dir, map[subpath], undefined, conds)
  }

  // Most specific first: the longest prefix before `*`, then the longest key.
  const patterns = Object.keys(map).filter((k) => 2 === k.split('*').length)
    .sort((a, b) => (b.indexOf('*') - a.indexOf('*')) || (b.length - a.length))
  for (const key of patterns) {
    const [prefix, suffix] = key.split('*')
    if (subpath.startsWith(prefix) && subpath.endsWith(suffix) &&
      subpath.length >= key.length) {
      const match = subpath.slice(prefix.length, subpath.length - suffix.length)
      return target(dir, map[key], match, conds)
    }
  }
  return null
}

function target(dir, t, match, conds) {
  if ('string' === typeof t) { return targetFile(dir, t, match) }

  if (Array.isArray(t)) {
    if (0 === t.length) { return null }
    let last
    for (const item of t) {
      let found
      try { found = target(dir, item, match, conds) }
      catch (e) {
        last = e
        if ('ERR_INVALID_PACKAGE_TARGET' === e?.code) { continue }
        throw e
      }
      if (null != found) { return found }
      if (null === found) { last = null }
    }
    if (null == last) { return last }
    throw last
  }

  if (isMap(t)) {
    for (const key of Object.keys(t)) {
      if (conds.has(key)) {
        const found = target(dir, t[key], match, conds)
        if (undefined !== found) { return found }
      }
    }
    return undefined
  }

  if (null === t) { return null }
  throw failure('ERR_INVALID_PACKAGE_TARGET', 'Invalid "exports" target ' +
    JSON.stringify(t) + ' in ' + Path.join(dir, 'package.json'))
}

function targetFile(dir, t, match) {
  const segments = (s) => s.split(/[\\/]/)
  if (!t.startsWith('./') || segments(t.slice(2)).some((s) => BAD_SEGMENT.test(s))) {
    throw failure('ERR_INVALID_PACKAGE_TARGET', 'Invalid "exports" target ' +
      JSON.stringify(t) + ' in ' + Path.join(dir, 'package.json'))
  }
  if (null != match && segments(match).some((s) => BAD_SEGMENT.test(s))) {
    throw failure('ERR_INVALID_MODULE_SPECIFIER', 'Subpath match ' +
      JSON.stringify(match) + ' is not a valid module path in ' +
      Path.join(dir, 'package.json'))
  }
  return Path.join(dir, null == match ? t : t.split('*').join(match))
}

module.exports = {
  importConditions,
  importPath,
  rootRequire,
}
