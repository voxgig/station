// Solardemo test API server: planets and their moons, plain CRUD. No auth,
// as solardemo's model declares none. No dependencies.

const http = require('node:http')

const PORT = parseInt(process.env.SOLARDEMO_PORT || '8901', 10)

let seq = 4
const planets = {
  p1: { id: 'p1', name: 'Mercury', kind: 'rocky', diameter: 4879 },
  p2: { id: 'p2', name: 'Venus', kind: 'rocky', diameter: 12104 },
  p3: { id: 'p3', name: 'Earth', kind: 'rocky', diameter: 12742 },
}
const moons = {
  m1: { id: 'm1', name: 'Moon', planet_id: 'p3', kind: 'rocky', diameter: 3474 },
}

function send(res, status, body) {
  const out = null == body ? '' : JSON.stringify(body)
  res.writeHead(status, { 'content-type': 'application/json' })
  res.end(out)
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    let data = ''
    req.on('data', (c) => (data += c))
    req.on('end', () => {
      try { resolve(data ? JSON.parse(data) : {}) }
      catch (e) { reject(e) }
    })
    req.on('error', reject)
  })
}

// One collection, addressed by id, with `scope` fixing the fields a
// parent path decides.
async function crud(req, res, store, id, scope, prefix) {
  const inScope = (item) => Object.keys(scope).every((k) => scope[k] === item[k])
  if (!id && 'GET' === req.method) {
    return send(res, 200, Object.values(store).filter(inScope))
  }
  if (!id && 'POST' === req.method) {
    const body = await readBody(req)
    const nid = prefix + seq++
    store[nid] = { ...body, ...scope, id: nid }
    return send(res, 201, store[nid])
  }
  if (!store[id] || !inScope(store[id])) {
    return send(res, 404, { error: { code: 'not_found', message: id } })
  }
  if ('GET' === req.method) {
    return send(res, 200, store[id])
  }
  if ('PUT' === req.method) {
    const body = await readBody(req)
    store[id] = { ...store[id], ...body, ...scope, id }
    return send(res, 200, store[id])
  }
  if ('DELETE' === req.method) {
    delete store[id]
    return send(res, 204, null)
  }
  return send(res, 405, { error: { code: 'bad_method', message: req.method } })
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, 'http://localhost')
  const parts = url.pathname.split('/').filter((p) => '' !== p)
  try {
    if ('api' !== parts[0] || 'planet' !== parts[1] || 5 < parts.length) {
      return send(res, 404, { error: { code: 'no_route', message: url.pathname } })
    }
    const [, , pid, sub, mid] = parts
    if (undefined === sub) {
      return await crud(req, res, planets, pid, {}, 'p')
    }
    if (!planets[pid]) {
      return send(res, 404, { error: { code: 'not_found', message: pid } })
    }
    if ('moon' === sub) {
      return await crud(req, res, moons, mid, { planet_id: pid }, 'm')
    }
    if (('terraform' === sub || 'forbid' === sub) && undefined === mid && 'POST' === req.method) {
      await readBody(req)
      return send(res, 200, { ...planets[pid], [sub]: true })
    }
    return send(res, 404, { error: { code: 'no_route', message: url.pathname } })
  }
  catch (e) {
    return send(res, 400, { error: { code: 'bad_body', message: e.message } })
  }
})

server.listen(PORT, '127.0.0.1', () => {
  console.log(`solardemo listening on 127.0.0.1:${server.address().port}`)
})
