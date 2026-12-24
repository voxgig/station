// Shared station types. Descriptor and StationEvent shapes are pinned by
// the conformance corpus (spec/station.json) - evolve them additively.

export type StationOptions = {
  profile?: string
  proxy?: 'auto' | 'off' | 'require' | string
  folder?: string
  config?: StationConfig | null
  load?: boolean
  repoScoped?: boolean
}

export type StationConfig = {
  station: number
  profiles?: Record<string, Profile>
}

export type Profile = {
  secrets?: { providers?: any[] }
  feature?: Record<string, any>
  api?: Record<string, SdkBlock>
  sdk?: Record<string, SdkBlock>
}

export type PolicyBlock = {
  hosts?: string[]
  allow?: { op?: string[], method?: string[] }
  budget?: { rps?: number, concurrency?: number }
  mode?: 'live' | 'record' | 'replay' | 'mock' | 'block'
}

export type SdkBlock = {
  package?: string
  export?: string
  base?: string
  secret?: string | string[]
  resolve?: 'library' | 'proxy'
  policy?: PolicyBlock
  capture?: 'meta' | 'headers' | 'full'
  agent?: { write: boolean }
  feature?: Record<string, any>
  options?: Record<string, any>
  // `active: false` means BARRED FROM RUNNING - a declaration that stays
  // in the file and in instances() while being refused a client. It is
  // not a runtime state; voxgig/plugin's lifecycle status is `live`
  // precisely so this key can keep the name it already has.
  active?: boolean
}

export type Descriptor = {
  station: 1
  name: string
  slug: string
  envtoken: string
  version: string
  target: string
  base: string
  server: { name: string, value: string }[]
  auth: DescriptorAuth
  entities: Record<string, DescriptorEntity>
  // §8.5's schema is `options` (keys with typed defaults), `optspec`
  // (keys with a type and no default) and `strict`; `transport` is the
  // role (§8.4). All additive, and absent when the SDK does not carry them.
  features: {
    name: string, active: boolean,
    options?: Record<string, any>, optspec?: Record<string, any>,
    strict?: boolean, transport?: string,
  }[]
}

// A Basic credential's second option is its password.
export type CredentialKind = 'apikey' | 'bearer' | 'basic' | 'hmac'

export type DescriptorAuth = {
  active: boolean
  prefix: string
  secretname: string
  name?: string
  in?: string
  kind?: CredentialKind
  credential: { option: string, secretname: string }[]
}

export type DescriptorEntity = {
  fields: Record<string, { kind: string, req?: true }>
  ops: Record<string, { points: DescriptorPoint[] }>
}

export type DescriptorPoint = {
  method: string
  path: string
  params: string[]
  select?: Record<string, any>
}

export type StationEvent = {
  t: number
  plugin?: string
  api?: string
  corr?: string
  kind: 'construct' | 'op' | 'http' | 'error' | 'feature' | 'station'
  op?: { entity: string, op: string, outcome: string, durationMs: number }
  http?: {
    method: string, host: string, path: string,
    status: number, durationMs: number, bytes: number
  }
  err?: { code?: string, status?: number, message: string }
  meta?: Record<string, any>
}

export type Binding = {
  // The INSTANCE name (a ref). Keeps the field name for wire
  // compatibility - a consumer that only knows `plugin` keeps working
  // and simply sees instance-grained bindings (§7.3).
  plugin: string
  instance?: string
  base?: string
  placeholder?: string
  secretname?: string
  rung: 'none' | 'R1' | 'R2'
}

export type PluginEntry = {
  name: string
  api: string
  descriptor: Descriptor
  rung: 'none' | 'R1' | 'R2'
  client: any
  warnings: string[]
  secretname?: string
  secretnames: string[]
  place: Place | false
}

export type Place = { in: 'header' | 'query' | 'cookie', name: string, prefix: string }

// One bound plugin's gates, as solo mode applies them.
export type PolicyStatus = {
  plugin: string
  api: string
  mode: 'live' | 'record' | 'replay' | 'mock' | 'block'
  hosts: string[] | null
  allow?: { op?: string[], method?: string[] }
  budget?: { rps?: number, concurrency?: number }
  resolve: 'library' | 'proxy'
  capture?: 'meta' | 'headers' | 'full'
  agentWrite: boolean
}

// What `secrets()` reports of a bound plugin's secret: names and stores, never a value.
export type SecretStatus = {
  plugin: string
  secret?: string
  secrets?: string[]
  placement: string
  chain: string[]
  store?: string
  resolution: string
  remediation?: string
}

export type ResolvedInstance = {
  name: string
  api: string
  active: boolean
  live: boolean
  rung: 'none' | 'R1' | 'R2'
  block: SdkBlock
}
