const assert = require('node:assert/strict')
const test = require('node:test')
const { mkdtempSync, rmSync, readFileSync } = require('node:fs')
const { join } = require('node:path')
const { tmpdir } = require('node:os')
const https = require('node:https')
const { createServer } = require('node:net')
const { once } = require('node:events')
const { privateAddress, Pairing, createWeb } = require('../web.cjs')

test('private network scope includes mapped IPv4, not public or carrier networks', () => {
  for (const address of ['::1', '::ffff:192.168.1.2', '172.31.7.1', '10.0.0.1', 'fd12::1']) assert.ok(privateAddress(address))
  for (const address of ['::ffff:8.8.8.8', '172.32.0.1', '100.64.0.1', 'fd7a:115c:a1e0::2', '2001:db8::1']) assert.ok(!privateAddress(address))
})

test('pairing codes are single-use and expire after five failures or five minutes', () => {
  const pairing = new Pairing()
  pairing.start()
  const code = pairing.code
  for (let i = 0; i < 5; i++) assert.ok(!pairing.accept('bad'))
  assert.ok(!pairing.accept(code))
  pairing.start()
  pairing.expires = Date.now() - 1
  assert.ok(!pairing.accept(pairing.code))
  pairing.start()
  const current = pairing.code
  assert.ok(pairing.accept(current))
  assert.ok(!pairing.accept(current))
})

test('HTTPS requires pairing and a matching origin, never grants desktop rights and honors revocation', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'pull-list-web-'))
  const probe = createServer().listen(0)
  await once(probe, 'listening')
  const { port } = probe.address()
  await new Promise(resolve => probe.close(resolve))
  const calls = []
  const web = createWeb(dir, (desktop, method, url) => {
    calls.push([desktop, method, url.pathname])
    return { status: 200, body: 'board' }
  }, true)
  t.after(() => { web.stop(); rmSync(dir, { recursive: true, force: true }) })
  await web.control({ action: 'start', port })
  const origin = `https://127.0.0.1:${port}`
  let cookie = ''
  function request(path, body, source = origin) {
    return new Promise((resolve, reject) => {
      const req = https.request(origin + path, {
        method: body ? 'POST' : 'GET', headers: { cookie, origin: source }, rejectUnauthorized: false
      }, res => { res.resume(); resolve(res) })
      req.on('error', reject)
      req.end(body)
    })
  }
  assert.equal((await request('/')).headers.location, '/pair')
  const { code } = await web.control({ action: 'pair' })
  const paired = await request('/pair', `name=Tablet&code=${code}`)
  cookie = paired.headers['set-cookie'][0].split(';')[0]
  assert.ok(!readFileSync(join(dir, 'web.json'), 'utf8').includes(cookie.split('=')[1]))
  assert.equal((await request('/menu', 'cmd=notes', 'https://example.org')).statusCode, 403)
  assert.equal((await request('/menu', 'desktop=true')).statusCode, 200)
  assert.deepEqual(calls, [[false, 'POST', '/menu']])
  const { devices } = await web.control({})
  await web.control({ action: 'revoke', id: devices[0].id })
  assert.equal((await request('/')).headers.location, '/pair')
})
