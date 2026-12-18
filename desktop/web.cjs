const { createServer } = require('node:https')
const { createHash, randomBytes, randomInt, randomUUID, X509Certificate } = require('node:crypto')
const { networkInterfaces } = require('node:os')
const { existsSync, readFileSync, renameSync, writeFileSync } = require('node:fs')
const { join } = require('node:path')
const { headers } = require('./backend.cjs')

function privateAddress(address) {
  const ip = address?.toLowerCase().replace(/^::ffff:/, '') || ''
  if (ip === '::1' || ip.startsWith('fe80:')) return true
  if (/^f[cd][\da-f]{2}:/.test(ip)) return !ip.startsWith('fd7a:115c:a1e0:')
  return /^(127\.|10\.|192\.168\.|169\.254\.|172\.(1[6-9]|2\d|3[01])\.)/.test(ip)
}

function writePrivate(path, data) {
  writeFileSync(path + '.tmp', data, { mode: 0o600 })
  renameSync(path + '.tmp', path)
}

const digest = token => createHash('sha256').update(token).digest('hex')

class Pairing {
  start() {
    this.code = String(randomInt(1000000)).padStart(6, '0')
    this.expires = Date.now() + 300000
    this.attempts = 5
  }

  accept(code) {
    if (!this.code || Date.now() >= this.expires) return false
    const matched = this.code === code
    if (matched || --this.attempts === 0) this.code = null
    return matched
  }
}

function createWeb(directory, page, preview) {
  const settings = join(directory, 'web.json')
  const credentials = join(directory, 'certificate.json')
  const config = existsSync(settings) ? JSON.parse(readFileSync(settings, 'utf8')) : { port: 8443, enabled: false, devices: [] }
  if (preview) config.enabled = false
  const save = () => writePrivate(settings, JSON.stringify(config))
  const pairing = new Pairing()
  let server, fingerprint

  async function handle(req, res) {
    const reply = (status, body, extra = {}) => {
      res.writeHead(status, { ...headers, 'content-type': 'text/plain; charset=utf-8', ...extra })
      res.end(body)
    }
    if (!privateAddress(req.socket.remoteAddress)) return reply(403, 'Local network only.')
    const url = new URL(req.url, 'https://localhost')
    const method = req.method
    if (!['GET', 'POST'].includes(method)) return reply(405)
    if (method === 'POST' && req.headers.origin !== `https://${req.headers.host}`) return reply(403, 'Invalid origin.')
    const token = req.headers.cookie?.split(/;\s*/).find(v => v.startsWith('__Host-pull-list='))?.split('=')[1]
    const device = token && config.devices.find(d => d.hash === digest(token))
    if (!device && !['/pair', '/logo.svg', '/apple-touch-icon.png', '/app.css'].includes(url.pathname)) {
      return reply(303, '', { location: '/pair' })
    }
    const chunks = []
    let size = 0
    for await (const chunk of req) {
      size += chunk.length
      if (size > (url.pathname === '/pair' ? 4096 : 262144)) return reply(413)
      chunks.push(chunk)
    }
    const body = Buffer.concat(chunks).toString()
    if (url.pathname === '/pair' && method === 'POST') {
      const fields = new URLSearchParams(body)
      if (!pairing.accept(fields.get('code')?.trim())) return reply(303, '', { location: '/pair?error=1' })
      const key = randomBytes(32).toString('base64url')
      const name = fields.get('name')?.trim().slice(0, 60) || 'Unnamed device'
      config.devices.push({ id: randomUUID(), name, hash: digest(key), paired: Date.now() })
      save()
      return reply(303, '', { location: '/', 'set-cookie': `__Host-pull-list=${key}; Path=/; Max-Age=31536000; Secure; HttpOnly; SameSite=Strict` })
    }
    if (device && !config.devices.includes(device)) return reply(403)
    if (device && (!device.lastSeen || Date.now() - device.lastSeen > 300000)) {
      device.lastSeen = Date.now()
      save()
    }
    const result = await page(false, method, url, body)
    if (result.location) return reply(303, '', { location: result.location })
    reply(result.status, result.body, { 'content-type': result.type || 'text/plain' })
  }

  async function start() {
    if (server) return
    let cert = existsSync(credentials) && JSON.parse(readFileSync(credentials, 'utf8'))
    if (!cert || Date.parse(new X509Certificate(cert.cert).validTo) <= Date.now()) {
      const { generate } = require('selfsigned')
      const pair = await generate([{ name: 'commonName', value: 'Pull List' }], { keySize: 2048, algorithm: 'sha256' })
      cert = { key: pair.private, cert: pair.cert }
      writePrivate(credentials, JSON.stringify(cert))
    }
    fingerprint = new X509Certificate(cert.cert).fingerprint256
    const listener = createServer(cert, (req, res) => {
      handle(req, res).catch(error => {
        console.error('Web request failed:', error.message)
        if (!res.headersSent) res.writeHead(500, headers)
        res.end('Web request failed.')
      })
    })
    await new Promise((resolve, reject) => {
      listener.once('error', reject)
      listener.listen(config.port, resolve)
    })
    server = listener
  }
  function stop() {
    pairing.code = null
    server?.close()
    server?.closeAllConnections()
    server = null
    config.enabled = false
    save()
  }
  async function control(fields) {
    switch (fields.action) {
      case 'start': {
        const port = Number(fields.port)
        if (!Number.isInteger(port) || port < 1024 || port > 65535) throw Error('Use a port from 1024 to 65535.')
        if (server) throw Error('Stop web access before changing ports.')
        config.port = port
        await start()
        config.enabled = true
        save()
        break
      }
      case 'stop': stop(); break
      case 'pair':
        if (!server) throw Error('Start web access before pairing.')
        pairing.start()
        break
      case 'revoke':
        config.devices = config.devices.filter(d => d.id !== fields.id)
        save()
        break
    }
    const urls = Object.values(networkInterfaces()).flat().filter(i => i.family === 'IPv4' && privateAddress(i.address))
      .map(i => `https://${i.address}:${config.port}`)
    return {
      port: config.port, running: Boolean(server), fingerprint, urls,
      code: Date.now() < pairing.expires ? pairing.code : null, expires: pairing.expires,
      devices: config.devices.map(({ id, name, paired, lastSeen }) => ({ id, name, paired, lastSeen }))
    }
  }
  return { control, stop, restore: async () => { if (config.enabled) await start() } }
}

module.exports = { createWeb, privateAddress, writePrivate, Pairing }
