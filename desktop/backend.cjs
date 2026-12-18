const { spawn } = require('node:child_process')
const { createInterface } = require('node:readline')
const { join } = require('node:path')
const { readFileSync } = require('node:fs')

const headers = {
  'content-security-policy': "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'",
  'x-content-type-options': 'nosniff',
  'referrer-policy': 'no-referrer',
  'cache-control': 'no-store'
}

const assets = new Map([
  ['/app.js', ['text/javascript', 'board.js']],
  ['/app.css', ['text/css', 'app.css']],
  ['/desktop/settings', ['text/html', 'settings.html']],
  ['/desktop/settings.js', ['text/javascript', 'settings.js']],
  ['/apple-touch-icon.png', ['image/png', '../Icon/icon-1024.png']]
])

function startBackend({ directory, suite, binary, token, preview, notify, failed }) {
  const child = spawn(binary, [], {
    env: { ...process.env, PULL_LIST_DATA: directory, PULL_LIST_SUITE: suite },
    windowsHide: true, stdio: ['pipe', 'pipe', 'inherit']
  })
  let nextID = 0
  let stopped = false
  const pending = new Map()
  function fail(error) {
    if (stopped) return
    stopped = true
    for (const request of pending.values()) request.reject(error)
    pending.clear()
    failed(error)
  }
  child.once('error', fail)
  child.stdin.on('error', fail)
  child.once('exit', (code, signal) => fail(Error(`Pull List backend stopped (${signal || code}).`)))
  createInterface({ input: child.stdout }).on('line', line => {
    try {
      const message = JSON.parse(line)
      if (message.event) return notify(message.event, message.value)
      pending.get(message.id)?.resolve(message.response)
      pending.delete(message.id)
    } catch (error) {
      fail(error)
    }
  })
  child.stdin.write(JSON.stringify({ token, preview }) + '\n')

  function page(desktop, method, url, body = '') {
    const path = url.pathname
    if (!desktop && path.startsWith('/desktop/')) return { status: 403, body: 'Desktop only.' }
    if (method === 'GET' && assets.has(path)) {
      const [type, file] = assets.get(path)
      return { status: 200, type, body: readFileSync(join(__dirname, file)) }
    }
    if (stopped) throw Error('Backend unavailable.')
    const fields = Object.fromEntries(method === 'GET' ? url.searchParams : new URLSearchParams(body))
    const id = ++nextID
    return new Promise((resolve, reject) => {
      pending.set(id, { resolve, reject })
      child.stdin.write(JSON.stringify({ id, desktop, method, path, fields }) + '\n')
    })
  }
  function close() {
    stopped = true
    child.stdin.end()
  }
  return { page, close }
}

module.exports = { startBackend, headers }
