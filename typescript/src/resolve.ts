
import * as Fs from 'node:fs'
import { createRequire } from 'node:module'
import * as Path from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

export function rootRequire(root: string): NodeRequire {
  return createRequire(root + Path.sep)
}

/** The conditions `import()` reads a package's `exports` with: Node's
 * own for ESM, and any the process was started with. */
export function importConditions(
  argv: string[] = process.execArgv,
  nodeOptions: string = process.env.NODE_OPTIONS ?? '',
  requireModule: boolean = true === (process.features as any).require_module,
): Set<string> {
  // Node applies NODE_OPTIONS before argv, so the last addons flag wins.
  const flags = nodeOptionsArgs(nodeOptions).concat(argv)
  const conds = new Set(['node', 'import', 'default'])
  const addons = flags.filter((f) => '--addons' === f || '--no-addons' === f).pop()
  if ('--no-addons' !== addons) { conds.add('node-addons') }
  if (requireModule) { conds.add('module-sync') }
  flags.forEach((flag, i) => {
    const named = flag.startsWith('--conditions=') ? flag.slice(13)
      : '--conditions' === flag || '-C' === flag ? flags[i + 1] : undefined
    if (null != named && '' !== named) { conds.add(named) }
  })
  return conds
}

// Node's own split: a space separates only outside double quotes, the
// quotes are dropped, and inside them a backslash escapes.
function nodeOptionsArgs(text: string): string[] {
  const args: string[] = []
  let quoted = false
  let fresh = true
  for (let i = 0; i < text.length; i++) {
    let c = text[i]
    if ('\\' === c && quoted) { c = text[++i] ?? '' }
    else if (' ' === c && !quoted) { fresh = true; continue }
    else if ('"' === c) { quoted = !quoted; continue }
    if (fresh) { args.push(c) } else { args[args.length - 1] += c }
    fresh = false
  }
  return args
}

/** The file `import()` from `root` reaches for `pkg`. A package without
 * `exports` resolves as `require` would. */
export function importPath(
  root: string, pkg: string, conds: Set<string> = importConditions()
): string {
  const found = exported(root, pkg)
  return null == found
    ? rootRequire(root).resolve(pkg)
    : exportsTarget(found.dir, found.subpath, found.exports, conds)
}

interface Exported { dir: string, subpath: string, exports: any }

const PACKAGE_NAME = /^(@[^/]+\/[^/]+|[^@/][^/]*)(\/.*)?$/
// Spelled out, as Node's own check is, to catch the percent-encoded forms.
const BAD_SEGMENT = new RegExp('^((\\.|%2e)(\\.|%2e)?|(n|%6e|%4e)(o|%6f|%4f)(d|%64|%44)' +
  '(e|%65|%45)(_|%5f)(m|%6d|%4d)(o|%6f|%4f)(d|%64|%44)(u|%75|%55)(l|%6c|%4c)' +
  '(e|%65|%45)(s|%73|%53))$', 'i')

function failure(code: string, message: string): Error {
  return Object.assign(new Error(message), { code })
}

function isMap(v: any): boolean {
  return null != v && 'object' === typeof v && !Array.isArray(v)
}

function readManifest(dir: string): any {
  try {
    const text = Fs.readFileSync(Path.join(dir, 'package.json'), 'utf8')
    return JSON.parse(text.replace(/^\uFEFF/, ''))
  }
  catch { return undefined }
}

function isDir(path: string): boolean {
  try { return Fs.statSync(path).isDirectory() }
  catch { return false }
}

function packageScope(root: string): string | undefined {
  for (let dir = root; 'node_modules' !== Path.basename(dir); dir = Path.dirname(dir)) {
    if (Fs.existsSync(Path.join(dir, 'package.json'))) { return dir }
    if (Path.dirname(dir) === dir) { return undefined }
  }
  return undefined
}

function exported(root: string, pkg: string): Exported | undefined {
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

function exportsTarget(
  dir: string, subpath: string, exports: any, conds: Set<string>
): string {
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
  if (/%2f|%5c/i.test(found.pathname)) {
    throw failure('ERR_INVALID_MODULE_SPECIFIER', 'Resolved path ' +
      JSON.stringify(found.pathname) + ' must not include encoded "/" or "\\" characters')
  }
  return fileURLToPath(found)
}

function subpathTarget(
  dir: string, subpath: string, map: any, conds: Set<string>
): URL | null | undefined {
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

function target(
  dir: string, t: any, match: string | undefined, conds: Set<string>
): URL | null | undefined {
  if ('string' === typeof t) { return targetFile(dir, t, match) }

  if (Array.isArray(t)) {
    if (0 === t.length) { return null }
    let last: any
    for (const item of t) {
      let found
      try { found = target(dir, item, match, conds) }
      catch (e: any) {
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

function targetFile(dir: string, t: string, match: string | undefined): URL {
  const manifest = pathToFileURL(Path.join(dir, 'package.json'))
  const invalid = (s: string) => s.split(/[\\/]/).some((x) => BAD_SEGMENT.test(x))
  const resolved = t.startsWith('./') && !invalid(t.slice(2)) ? new URL(t, manifest) : undefined
  if (null == resolved || !resolved.pathname.startsWith(new URL('.', manifest).pathname)) {
    throw failure('ERR_INVALID_PACKAGE_TARGET', 'Invalid "exports" target ' +
      JSON.stringify(t) + ' in ' + Path.join(dir, 'package.json'))
  }
  if (null == match) { return resolved }
  if (invalid(match)) {
    throw failure('ERR_INVALID_MODULE_SPECIFIER', 'Subpath match ' +
      JSON.stringify(match) + ' is not a valid module path in ' +
      Path.join(dir, 'package.json'))
  }
  return new URL(resolved.href.split('*').join(match))
}
