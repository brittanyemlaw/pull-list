const { app, BrowserWindow, clipboard, dialog, Menu, protocol, safeStorage, session, shell } = require('electron')
const { existsSync, mkdirSync, readFileSync, rmSync } = require('node:fs')
const { join } = require('node:path')
const { createHash } = require('node:crypto')
const { startBackend, headers } = require('./backend.cjs')
const { createWeb, writePrivate } = require('./web.cjs')

const preview = process.argv.includes('--preview')
const profile = join(app.getPath('appData'), preview ? 'Pull List Preview' : 'Pull List Desktop')
app.setPath('userData', profile)
const directory = join(profile, 'data')
const credential = join(directory, 'github.enc')
const home = 'pull-list://app/'
const icon = join(__dirname, '../Icon/icon-1024.png')
let mainWindow, backend, web

protocol.registerSchemesAsPrivileged([{
  scheme: 'pull-list', privileges: { standard: true, secure: true, supportFetchAPI: true }
}])

function report(error) {
  dialog.showErrorBox('Pull List', error.message)
}

function checkStorage() {
  if (!safeStorage.isEncryptionAvailable() ||
      (process.platform === 'linux' && safeStorage.getSelectedStorageBackend() === 'basic_text')) {
    throw Error('No secure credential store is available. Sign-in cannot be saved. Unlock your system keyring and restart Pull List.')
  }
}

function openExternal(value, fromBackend = false) {
  const url = new URL(value)
  const project = fromBackend && (value === 'ghapp://' || (url.protocol === 'ghapp:' && url.host === 'project' && url.pathname === '/new'))
  if (project || ['https:', 'http:'].includes(url.protocol)) shell.openExternal(url.href).catch(report)
}

function notify(event, value) {
  try {
    switch (event) {
      case 'open': openExternal(value, true); break
      case 'copy': clipboard.writeText(value); break
      case 'stopWeb': web.stop(); break
      case 'credential':
        if (!value) rmSync(credential, { force: true })
        else {
          checkStorage()
          writePrivate(credential, safeStorage.encryptString(value))
        }
        break
    }
  } catch (error) { report(error) }
}

async function desktop(request) {
  try {
    const url = new URL(request.url)
    if (url.host !== 'app' || !['GET', 'POST'].includes(request.method)) return new Response(null, { status: 403 })
    const body = request.method === 'POST' ? await request.text() : ''
    if (url.pathname === '/desktop/web') {
      const fields = request.method === 'POST' ? Object.fromEntries(new URLSearchParams(body)) : {}
      return Response.json(await web.control(fields), { headers })
    }
    if (url.pathname === '/desktop/sign-in' && request.method === 'POST' && new URLSearchParams(body).get('action') !== 'cancel') {
      checkStorage()
    }
    const result = await backend.page(true, request.method, url, body)
    if (result.location) return Response.redirect(new URL(result.location, home).href, 303)
    return new Response(result.body, {
      status: result.status, headers: { ...headers, 'content-type': `${result.type}; charset=utf-8` }
    })
  } catch (error) {
    return new Response(error.message, { status: 500, headers: { ...headers, 'content-type': 'text/plain' } })
  }
}

async function launch() {
  mkdirSync(directory, { recursive: true, mode: 0o700 })
  let token
  if (existsSync(credential)) {
    try {
      checkStorage()
      token = safeStorage.decryptString(readFileSync(credential))
    } catch (error) { report(error) }
  }
  const resources = app.isPackaged ? process.resourcesPath : join(__dirname, '../build')
  backend = startBackend({
    directory, suite: `PullList.${createHash('sha256').update(profile).digest('hex')}`,
    binary: join(resources, 'backend', process.platform === 'win32' ? 'PullList.exe' : 'PullList'),
    token, preview, notify, failed: error => { report(error); app.quit() }
  })
  web = createWeb(directory, backend.page, preview)
  await web.restore().catch(report)
  protocol.handle('pull-list', desktop)
  session.defaultSession.setPermissionCheckHandler((_contents, permission) => permission === 'clipboard-sanitized-write')
  session.defaultSession.setPermissionRequestHandler((_contents, permission, callback) => callback(permission === 'clipboard-sanitized-write'))
  mainWindow = new BrowserWindow({
    width: 1340, height: 820, minWidth: 640, minHeight: 480, icon,
    title: preview ? 'Pull List Preview' : 'Pull List',
    webPreferences: { sandbox: true, contextIsolation: true, nodeIntegration: false }
  })
  if (preview) mainWindow.on('page-title-updated', e => e.preventDefault())
  const contents = mainWindow.webContents
  contents.setWindowOpenHandler(({ url }) => {
    openExternal(url)
    return { action: 'deny' }
  })
  contents.on('will-navigate', event => {
    if (!event.url.startsWith(home)) event.preventDefault()
  })
  const settings = { label: 'Settings…', accelerator: 'CmdOrCtrl+,', click: () => mainWindow.loadURL(home + 'desktop/settings') }
  const menu = [
    { label: 'Pull List', submenu: [settings, { type: 'separator' }, { role: 'quit' }] },
    { role: 'editMenu' },
    { label: 'View', submenu: [{ role: 'resetZoom' }, { role: 'zoomIn' }, { role: 'zoomOut' }, { role: 'togglefullscreen' }] },
    { role: 'windowMenu' }
  ]
  Menu.setApplicationMenu(Menu.buildFromTemplate(menu))
  app.dock?.setIcon(icon)
  await mainWindow.loadURL(home)
}

if (!app.requestSingleInstanceLock()) app.quit()
else {
  app.on('second-instance', () => { mainWindow?.restore(); mainWindow?.focus() })
  app.on('window-all-closed', () => app.quit())
  app.on('before-quit', () => backend?.close())
  app.whenReady().then(launch).catch(error => { report(error); app.quit() })
}
