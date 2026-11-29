
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { describe, test } from 'node:test'
import { ok } from 'node:assert'

import { Station } from '../src/Station'

const MODEL = join(__dirname, '..', '..', '..', 'sdkgen-station', '.sdk', 'model', 'feature', 'station.aontu')

// The option names the feature's config declares, in options or optspec.
function declared(): string[] {
  const model = readFileSync(MODEL, 'utf8')
  const config = model.slice(model.indexOf('\n  config: {'), model.indexOf('\n  hook: {'))
  return [...config.matchAll(/^ {6}([A-Za-z]+): /gm)].map((m) => m[1])
}

describe('feature-model', () => {

  // sdkgen closes a feature's option spec, so a generated SDK refuses any
  // key under feature.station that the model leaves out.
  test('the station feature declares every key connect puts in feature.station', () => {
    const names = declared()
    ok(names.includes('instance'), 'no option names read from ' + MODEL)
    for (const opts of [{}, { as: 'live' }, { feature: { station: { instance: 'billing' } } }]) {
      const st = new Station({ config: null })
      let seen: any
      class SDK { constructor(o: any) { seen = o } }
      st.connect(SDK, opts)
      st.close()
      for (const key of Object.keys(seen.feature.station)) {
        ok(names.includes(key), 'feature.station.' + key + ' is not declared by the station feature model')
      }
    }
  })
})
