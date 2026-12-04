import { afterEach, beforeEach, describe, test } from 'node:test'
import { equal, ok, throws } from 'node:assert'
import { mkdirSync, mkdtempSync, realpathSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'

import { Station } from '../src/Station'
import { resetFactories } from '../src/factory'

// An application folder outside station's own install: a package that
// resolves here resolves from the application root and nowhere else.
function app(): string {
  return realpathSync(mkdtempSync(join(tmpdir(), 'station-root-')))
}

function writePackage(root: string, name: string, manifest: any, files: Record<string, string>): string {
  const dir = join(root, 'node_modules', ...name.split('/'))
  mkdirSync(dir, { recursive: true })
  writeFileSync(join(dir, 'package.json'), JSON.stringify({ name, ...manifest }))
  for (const [file, text] of Object.entries(files)) {
    writeFileSync(join(dir, file), text)
  }
  return dir
}

const CONFIG = (slug: string) =>
  '{ main: { slug: "' + slug + '", name: "' + slug + '", version: "1.0.0" }, ' +
  'options: { auth: { prefix: "Bearer " }, server: {} }, entity: {} }'

const cjs = (slug: string) =>
  'const config = ' + CONFIG(slug) + '\n' +
  'class SDK { constructor(options) { this.options = options; this.from = __filename } }\n' +
  'module.exports = { SDK, config }\n'

const esm = (slug: string) =>
  'export const config = ' + CONFIG(slug) + '\n' +
  'export class SDK { constructor(options) { this.options = options; this.from = import.meta.url } }\n'

function station(slug: string, pkg: string, folder?: string): Station {
  return new Station({
    config: { station: 1, profiles: { default: { sdk: { [slug]: { package: pkg } } } } },
    proxy: 'off',
    ...(undefined === folder ? {} : { folder }),
  })
}

describe('loader-root', () => {
  beforeEach(() => resetFactories())
  afterEach(() => resetFactories())

  test('a package resolves from the application root, not from station', () => {
    const root = app()
    const dir = writePackage(root, '@acme/loaded-sdk', { main: 'index.js' }, { 'index.js': cjs('loaded') })

    const st = station('loaded', '@acme/loaded-sdk', root)
    equal(join(dir, 'index.js'), st.sdk('loaded').from)
    st.close()
  })

  test('the root is the working directory when no folder is given', () => {
    const root = app()
    const dir = writePackage(root, '@acme/cwd-sdk', { main: 'index.js' }, { 'index.js': cjs('cwd') })

    const was = process.cwd()
    process.chdir(root)
    let st: Station | undefined
    try { st = station('cwd', '@acme/cwd-sdk') }
    finally { process.chdir(was) }

    equal(join(dir, 'index.js'), st.sdk('cwd').from)
    st.close()
  })

  test('a missing package names the root it was looked for from', () => {
    const root = app()
    const st = station('absent', '@acme/absent-sdk', root)
    throws(() => st.sdk('absent'), (e: any) =>
      'station_sdk_load' === e.code && -1 !== String(e.message).indexOf(root))
    st.close()
  })

  test('an async ESM package names the preload, which loads it from the root', async () => {
    const root = app()
    const dir = writePackage(root, '@acme/tla-sdk', { type: 'module', exports: './index.js' },
      { 'index.js': 'await Promise.resolve()\n' + esm('tla') })

    const st = station('tla', '@acme/tla-sdk', root)
    throws(() => st.sdk('tla'), (e: any) =>
      'station_sdk_load' === e.code && /station\.load\(\)/.test(String(e.message)))

    await st.load()
    const sdk = st.sdk('tla')
    ok(sdk instanceof Object)
    equal(join(dir, 'index.js'), fileURLToPath(sdk.from))
    st.close()
  })

  test('the preload takes a package\'s import entry, and sdk() its require entry', async () => {
    const root = app()
    const dir = writePackage(root, '@acme/dual-sdk',
      { exports: { import: './esm.mjs', require: './cjs.cjs' } },
      { 'esm.mjs': esm('dual'), 'cjs.cjs': 'throw new Error("the require entry loaded")\n' })

    const st = station('dual', '@acme/dual-sdk', root)
    throws(() => st.sdk('dual'), (e: any) =>
      'station_sdk_load' === e.code && /the require entry loaded/.test(String(e.message)))

    await st.load()
    equal(join(dir, 'esm.mjs'), fileURLToPath(st.sdk('dual').from))
    st.close()
  })

  test('the preload loads a target the manifest writes URL-escaped', async () => {
    const root = app()
    const dir = writePackage(root, '@acme/escaped-sdk',
      { exports: { import: './entry%20point.mjs' } }, { 'entry point.mjs': esm('esc') })

    const st = station('esc', '@acme/escaped-sdk', root)
    await st.load()
    equal(join(dir, 'entry point.mjs'), fileURLToPath(st.sdk('esc').from))
    st.close()
  })

  test('the preload finds an import-only package from the root', async () => {
    const root = app()
    const dir = writePackage(root, '@acme/import-sdk',
      { exports: { import: './esm.mjs' } }, { 'esm.mjs': esm('imp') })

    const st = station('imp', '@acme/import-sdk', root)
    await st.load()
    equal(join(dir, 'esm.mjs'), fileURLToPath(st.sdk('imp').from))
    st.close()
  })
})
