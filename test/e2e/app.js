// The §11 quickstart as an application: copied into a folder of its own,
// with station.json and node_modules beside it, and run from there.
//
//   node app.js declarative <ref> <Entity>
//   node app.js imperative <package> <export> <Entity> [<instance>]
//
// The instance is named so that its profile's base reaches the SDK when
// it is constructed, as an unnamed connect() cannot (station.md §3.6).
//
// Prints one JSON line per step. After `ready` it serves live until its
// stdin ends, then closes the station.

const { Station } = require('@voxgig/station')

const [mode, name, a, b, instance] = process.argv.slice(2)
const out = (o) => process.stdout.write(JSON.stringify(o) + '\n')

async function list(sdk, entity) {
  try {
    const found = await sdk[entity]().list()
    return { ok: true, n: found.length, data: found.map((e) => e.data()) }
  }
  catch (e) {
    return { ok: false, code: e.code, status: e.status, message: e.message }
  }
}

async function main() {
  const station = Station.open()
  const sdk = 'declarative' === mode
    ? station.sdk(name)
    : station.connect(require(name)[a], null == instance ? {} : { instance })
  const entity = 'declarative' === mode ? a : b

  const first = await list(sdk, entity)
  out({ step: 'first', mode: station.status().mode, ...first })

  const end = Date.now() + 5000
  while ('probing' === station.status().proxy?.link && Date.now() < end) {
    await new Promise((r) => setTimeout(r, 20))
  }

  const second = await list(sdk, entity)
  out({ step: 'second', mode: station.status().mode, ...second })
  out({ step: 'state', status: station.status(), options: sdk.options(), events: station.events() })
  out({ step: 'ready' })

  process.stdin.on('end', async () => {
    await station.close()
    out({ step: 'closed' })
  })
  process.stdin.resume()
}

main().catch((e) => {
  out({ step: 'error', code: e.code, message: e.message })
  process.exit(1)
})
