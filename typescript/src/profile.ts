
import Fs from 'node:fs'
import Os from 'node:os'
import Path from 'node:path'

import { resolveoptions } from '@voxgig/plugin'
import { validname } from '@voxgig/sekreto'

import { secretnameDefault, writtenSecret } from './descriptor'
import { StationError } from './error'
import { BLOCK_DEFAULTS, checkkeys } from './shape'
import { StationConfig, SdkBlock } from './types'

export function selectProfile(optProfile?: string): string {
  if (null != optProfile && '' !== optProfile) { return optProfile }
  const env = process.env.VOXGIG_STATION_PROFILE
  if (null != env && '' !== env) { return env }
  return 'default'
}

export function refapi(ref: string): string {
  const at = String(ref).indexOf('$')
  return -1 === at ? String(ref) : String(ref).slice(0, at)
}

export type ResolvedProfile = {
  name: string
  providers: any[]
  api: Record<string, SdkBlock>
  // Instances, keyed by ref. An `api` block declares no instance of its
  // own (§3.1), so it never creates an entry here.
  sdk: Record<string, SdkBlock>
}

// §3.3: a block merges shallow, one key at a time, and plugin merges
// maps deeply unless the shape says otherwise. So every map-valued block
// key replaces, and test/shape.test.ts holds this list to the grammar.
export const BLOCK_SHAPE = {
  options: { $MERGE: 'replace' },
  policy: { $MERGE: 'replace' },
  agent: { $MERGE: 'replace' },
  feature: { $MERGE: 'replace' },
}

const ismap = (v: any): boolean =>
  null != v && 'object' === typeof v && !Array.isArray(v)

function blocks(map: any): any {
  if (!ismap(map)) { return undefined }
  const out: any = {}
  for (const k of Object.keys(map)) {
    if (ismap(map[k])) { out[k] = { options: map[k] } }
  }
  return out
}

export function resolveProfile(
  config: StationConfig | null, profileName: string
): ResolvedProfile {
  const profiles = config?.profiles || {}
  const base: any = profiles['default'] || {}
  const overlay: any = 'default' === profileName
    ? {} : (profiles[profileName] || {})

  const providers = overlay.secrets?.providers ?? base.secrets?.providers ??
    [{ kind: 'env' }]

  // Plugin raises its own error on a key outside the ref grammar, and a
  // profile resolved without validation must still refuse it as station.
  const faults = checkkeys(config)
  if (0 < faults.length) {
    throw new StationError('station_instance_api', faults.join('; '))
  }

  const pname = 'default' === profileName ? '' : profileName
  const ladder = (ref: string, instances: boolean): SdkBlock => resolveoptions({
    ref,
    shape: BLOCK_SHAPE,
    profile: pname,
    doc: {
      default: blocks(base.api),
      instance: instances ? blocks(base.sdk) : undefined,
      profile: {
        [pname]: {
          default: blocks(overlay.api),
          instance: instances ? blocks(overlay.sdk) : undefined,
        },
      },
    },
  })

  const api: Record<string, SdkBlock> = {}
  for (const slug of sortedkeys(base.api, overlay.api)) {
    api[slug] = ladder(slug, false)
  }

  // An api block declares no instance, so the ref set comes from the
  // two `sdk` maps alone.
  const sdk: Record<string, SdkBlock> = {}
  for (const ref of sortedkeys(base.sdk, overlay.sdk)) {
    const merged: any = ladder(ref, true)
    for (const k of Object.keys(BLOCK_DEFAULTS)) {
      if (undefined === merged[k]) { merged[k] = BLOCK_DEFAULTS[k]() }
    }
    sdk[ref] = merged
  }

  checksecrets(sdk, profileName)

  return { name: profileName, providers, api, sdk }
}

/** The block that governs an instance: its own, else its api's. */
export function blockOf(
  profile: ResolvedProfile, ref: string
): SdkBlock | undefined {
  return profile.sdk[ref] ?? profile.api[refapi(ref)]
}

/** §3.5 for a named instance: the block's `options`, then its `base`
 * (steps 3–6), under the caller's options (step 9), per top-level key. */
export function instanceOptions(block: SdkBlock | undefined, opts?: any): any {
  return {
    ...(block?.options || {}),
    ...(null == block?.base ? {} : { base: block.base }),
    ...(opts || {}),
  }
}

const ORDINAL = ['first', 'second']

function checksecrets(
  sdk: Record<string, SdkBlock>, profileName: string
): void {
  const refs = Object.keys(sdk).sort()
  const where = (ref: string) => 'profile "' + profileName + '" sdk "' + ref + '": '

  for (const ref of refs) {
    const secret: unknown = sdk[ref].secret
    if (null == secret) { continue }
    if (!Array.isArray(secret)) {
      if (!validname(secret as string)) {
        throw new StationError('station_secret_name',
          where(ref) + 'secret name rejected by sekreto: ' + JSON.stringify(secret))
      }
      continue
    }
    if (ORDINAL.length < secret.length) {
      throw new StationError('station_config_invalid',
        where(ref) + 'secret lists ' + secret.length + ' secret names, but an ' +
        'instance has at most two credentials (§5.1)')
    }
    secret.forEach((name: unknown, i: number) => {
      if (!validname(name as string)) {
        throw new StationError('station_secret_name',
          where(ref) + ORDINAL[i] + ' secret name rejected by sekreto: ' +
          JSON.stringify(name))
      }
    })
  }

  // Every first name before any second, so a collision of first names
  // reads the same whatever the second names hold.
  const seen = new Map<string, { ref: string, index: number, derived: boolean }>()
  for (let index = 0; index < ORDINAL.length; index++) {
    for (const ref of refs) {
      const written = writtenSecret(sdk[ref].secret, index)
      const derived = undefined === written
      const name = written ?? secretnameDefault(ref, index)

      const prior = seen.get(name)
      if (undefined !== prior && (derived || prior.derived)) {
        throw new StationError('station_secret_collision', prior.ref === ref
          ? 'profile "' + profileName + '": instance "' + ref + '" resolves ' +
            'both its credentials to secret name "' + name + '", so they ' +
            'would be one value; name the second explicitly too, as a list (§5.1)'
          : 'profile "' + profileName + '": instances ' + credentialOf(prior) +
            ' and ' + credentialOf({ ref, index }) + ' both resolve to secret name "' +
            name + '", so they would share one credential; name it explicitly on ' +
            'each, or at the api level to share it deliberately (§5.1)')
      }
      if (undefined === prior) { seen.set(name, { ref, index, derived }) }
    }
  }
}

function credentialOf(at: { ref: string, index: number }): string {
  return '"' + at.ref + '"' + (0 === at.index ? '' : ' (second credential)')
}

function sortedkeys(...maps: any[]): string[] {
  const keys = new Set<string>()
  for (const m of maps) {
    if (null == m || 'object' !== typeof m || Array.isArray(m)) { continue }
    for (const k of Object.keys(m)) { keys.add(k) }
  }
  return Array.from(keys).sort()
}

export function findConfigFile(from?: string): string | null {
  let dir = Path.resolve(from || process.cwd())
  for (; ;) {
    const candidate = Path.join(dir, 'station.json')
    if (Fs.existsSync(candidate)) { return candidate }
    const atRepoRoot = Fs.existsSync(Path.join(dir, '.git'))
    const parent = Path.dirname(dir)
    if (atRepoRoot || parent === dir) { break }
    dir = parent
  }
  const home = Path.join(Os.homedir(), '.voxgig', 'station.json')
  return Fs.existsSync(home) ? home : null
}

export function loadConfig(from?: string): StationConfig | null {
  const file = findConfigFile(from)
  if (null == file) { return null }
  return parseConfig(utf8text(Fs.readFileSync(file), file), file)
}

// RFC 8259 §8.1: the text is UTF-8. A byte order mark stays in the text,
// where the JSON parse refuses it.
function utf8text(bytes: Buffer, file: string): string {
  try {
    return new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(bytes)
  }
  catch (_err: any) {
    throw new StationError('station_config_invalid',
      'station.json at ' + file + ' is not UTF-8')
  }
}

// A file that is not JSON is a config error, not a raw SyntaxError
// escaping open(). Decoders disagree about an unpaired surrogate escape,
// which I-JSON forbids, so the text is scanned before it is decoded.
export function parseConfig(text: string, file?: string): StationConfig {
  const where = 'station.json' + (null == file ? '' : ' at ' + file)
  const literal = unpairedSurrogate(text)
  if (null != literal) {
    throw new StationError('station_config_invalid',
      where + ' has an unpaired surrogate escape in ' + literal)
  }
  try {
    return JSON.parse(text)
  }
  catch (err: any) {
    throw new StationError('station_config_invalid',
      where + ' is not valid JSON: ' + err.message)
  }
}

// The first closed string literal, quotes included, holding a \u escape
// for a surrogate that is not half of an escaped pair.
function unpairedSurrogate(text: string): string | null {
  let start = -1
  let unpaired = false
  for (let i = 0; i < text.length; i++) {
    const c = text[i]
    if (-1 === start) {
      if ('"' === c) { start = i; unpaired = false }
    }
    else if ('"' === c) {
      if (unpaired) { return text.slice(start, i + 1) }
      start = -1
    }
    else if ('\\' === c) {
      const unit = escapedUnit(text, i)
      if (isHighSurrogate(unit) && isLowSurrogate(escapedUnit(text, i + 6))) {
        i += 11
      }
      else if (isHighSurrogate(unit) || isLowSurrogate(unit)) {
        unpaired = true
        i += 5
      }
      else { i++ }
    }
  }
  return null
}

function escapedUnit(text: string, i: number): number {
  if ('\\' !== text[i] || 'u' !== text[i + 1]) { return -1 }
  const hex = text.slice(i + 2, i + 6)
  return /^[0-9A-Fa-f]{4}$/.test(hex) ? parseInt(hex, 16) : -1
}

function isHighSurrogate(unit: number): boolean {
  return 0xD800 <= unit && unit <= 0xDBFF
}

function isLowSurrogate(unit: number): boolean {
  return 0xDC00 <= unit && unit <= 0xDFFF
}

export function configScope(from?: string): 'repo' | 'user' | 'none' {
  const file = findConfigFile(from)
  if (null == file) { return 'none' }
  const home = Path.join(Os.homedir(), '.voxgig', 'station.json')
  return file === home ? 'user' : 'repo'
}
