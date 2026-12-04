import { describe, test } from 'node:test'
import { deepEqual, equal, ok, throws } from 'node:assert'
import { spawnSync } from 'node:child_process'
import { mkdirSync, mkdtempSync, realpathSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { pathToFileURL } from 'node:url'

import { nativeImport } from '../src/loader'
import { importConditions, importPath } from '../src/resolve'

// The application root, in a folder whose own node_modules it inherits.
function app(): string {
  return join(realpathSync(mkdtempSync(join(tmpdir(), 'station-resolve-'))), 'app')
}

function write(root: string, files: Record<string, string>): void {
  for (const [file, text] of Object.entries(files)) {
    mkdirSync(dirname(join(root, file)), { recursive: true })
    writeFileSync(join(root, file), text)
  }
}

function pkg(root: string, name: string, manifest: any, files: string[]): void {
  write(root, {
    [join('node_modules', name, 'package.json')]: JSON.stringify({ name, ...manifest }),
    ...Object.fromEntries(files.map((f) => [join('node_modules', name, f), '\n'])),
  })
}

// Node's own resolver, asked from a module in the application root.
async function nodeResolve(root: string): Promise<(spec: string) => string> {
  write(root, { 'probe.mjs': 'export default (s) => import.meta.resolve(s)\n' })
  return (await nativeImport(pathToFileURL(join(root, 'probe.mjs')).href)).default
}

const DUAL = { import: './esm.mjs', require: './cjs.cjs' }
const ENTRIES = ['esm.mjs', 'cjs.cjs']

function fill(root: string): void {
  pkg(root, 'dual', { exports: DUAL }, ENTRIES)
  pkg(root, '@acme/dual', { exports: DUAL }, ENTRIES)
  pkg(root, 'nested', { exports: { node: DUAL, default: './cjs.cjs' } }, ENTRIES)
  pkg(root, 'sugar', { exports: './esm.mjs' }, ['esm.mjs'])
  pkg(root, 'importonly', { exports: { import: './esm.mjs' } }, ['esm.mjs'])
  pkg(root, 'requireonly', { exports: { require: './cjs.cjs' } }, ['cjs.cjs'])
  pkg(root, 'sync', { exports: { 'module-sync': './sync.mjs', ...DUAL } },
    ['sync.mjs', ...ENTRIES])
  pkg(root, 'fallback', { exports: { '.': ['other.mjs', './esm.mjs'] } }, ['other.mjs', 'esm.mjs'])
  pkg(root, 'sub', {
    exports: { '.': './esm.mjs', './edge': { import: './edge.mjs', require: './edge.cjs' } },
  }, ['esm.mjs', 'edge.mjs', 'edge.cjs'])
  pkg(root, 'pat', {
    exports: {
      './*': './flat/*.mjs',
      './sdk/*': { import: './esm/*.mjs', require: './cjs/*.cjs' },
      './sdk/beta': './beta.mjs',
    },
  }, ['flat/other.mjs', 'esm/alpha.mjs', 'cjs/alpha.cjs', 'esm/beta.mjs', 'beta.mjs'])
  pkg(root, 'mixed', { exports: { '.': './esm.mjs', import: './esm.mjs' } }, ['esm.mjs'])
  pkg(root, 'nomain', { exports: { './x': './x.mjs' } }, ['x.mjs'])
  pkg(root, 'escape', { exports: { '.': './../outside.mjs' } }, [])
  pkg(root, 'legacy', { main: 'index.js' }, ['index.js'])
  pkg(root, 'shadow', { main: 'index.js' }, ['index.js'])
  pkg(dirname(root), 'shadow', { exports: DUAL }, ENTRIES)
  pkg(root, 'self-app', { exports: DUAL }, ENTRIES)
  write(root, {
    'package.json': JSON.stringify({ name: 'self-app', exports: DUAL }),
    'esm.mjs': '\n',
    'cjs.cjs': '\n',
  })
}

describe('resolve', () => {

  test('a package resolves as Node\'s own import resolves it', async () => {
    const root = app()
    fill(root)
    const node = await nodeResolve(root)

    for (const spec of [
      'dual', '@acme/dual', 'nested', 'sugar', 'importonly', 'sync', 'fallback',
      'sub', 'sub/edge', 'pat/sdk/alpha', 'pat/sdk/beta', 'pat/other', 'nomain/x',
      'legacy', 'shadow', 'self-app',
    ]) {
      equal(pathToFileURL(importPath(root, spec)).href, node(spec), spec)
    }
    equal(join(root, 'node_modules', 'dual', 'esm.mjs'), importPath(root, 'dual'))
  })

  test('a package Node\'s import refuses is refused for the same reason', async () => {
    const root = app()
    fill(root)
    const node = await nodeResolve(root)

    for (const spec of [
      'requireonly', 'sub/missing', 'escape', 'pat/node_modules/x', 'mixed', 'nomain',
    ]) {
      let want = ''
      try { node(spec) }
      catch (e: any) { want = String(e?.code) }
      ok('' !== want, spec)
      throws(() => importPath(root, spec), (e: any) => want === e.code, spec)
    }
  })

  test('import\'s conditions take the ones the process was started with', () => {
    deepEqual([...importConditions([], '', false)].sort(),
      ['default', 'import', 'node', 'node-addons'])
    deepEqual(
      [...importConditions(['--conditions=dev', '-C', 'edge'], ' --conditions stage --no-addons', true)].sort(),
      ['default', 'dev', 'edge', 'import', 'module-sync', 'node', 'stage'])
  })

  test('a condition given to node picks the entry Node\'s import picks', async () => {
    const root = app()
    pkg(root, 'flagged', { exports: { 'station-flag': './flag.mjs', ...DUAL } },
      ['flag.mjs', ...ENTRIES])
    pkg(root, 'opted', { exports: { 'station-env': './env.mjs', ...DUAL } },
      ['env.mjs', ...ENTRIES])
    write(root, { 'probe.mjs': 'export default (s) => import.meta.resolve(s)\n' })

    const script =
      'const { importPath } = require(' + JSON.stringify(require.resolve('../src/resolve')) + ')\n' +
      'const { pathToFileURL } = require("node:url")\n' +
      'import(' + JSON.stringify(pathToFileURL(join(root, 'probe.mjs')).href) + ').then((m) => {\n' +
      '  const root = ' + JSON.stringify(root) + '\n' +
      '  console.log(JSON.stringify(["flagged", "opted"].map((s) =>\n' +
      '    [pathToFileURL(importPath(root, s)).href, m.default(s)])))\n' +
      '})\n'
    const run = spawnSync(process.execPath, ['-C', 'station-flag', '-e', script], {
      encoding: 'utf8',
      env: { ...process.env, NODE_OPTIONS: '--conditions=station-env' },
    })
    equal('', run.stderr)

    const [[flagged, nodeFlagged], [opted, nodeOpted]] = JSON.parse(run.stdout)
    equal(nodeFlagged, flagged)
    equal(nodeOpted, opted)
    ok(flagged.endsWith('/flag.mjs'), flagged)
    ok(opted.endsWith('/env.mjs'), opted)
  })
})
