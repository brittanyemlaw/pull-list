const { app, dialog } = require('electron')
const assert = require('node:assert/strict')
const { once } = require('node:events')
app.setPath('appData', process.env.PULL_LIST_TEST_DIR)
function fail(error) {
  console.error(error)
  app.exit(1)
}
dialog.showErrorBox = (title, message) => fail(Error(`${title}: ${message}`))
setTimeout(() => fail(Error('Timed out opening Pull List')), 30000).unref()
app.once('browser-window-created', async (_, window) => {
  try {
    const page = window.webContents
    const evaluate = code => page.executeJavaScript(code)
    page.on('console-message', details => {
      if (details.level === 'error') console.error(details.message)
    })
    await once(page, 'did-finish-load')
    assert.equal(await evaluate('document.querySelector(".signin button").textContent'), 'Sign in with GitHub')
    assert.equal(await evaluate('typeof require'), 'undefined')
    assert.equal(await evaluate('getComputedStyle(document.body).display'), 'grid')
    const result = await evaluate(`fetch('/desktop/sign-in', {method:'POST',body:new URLSearchParams({action:'cancel'})})
      .then(async r => [r.status, r.url, (await r.text()).includes('Sign in with GitHub')])`)
    assert.deepEqual(result, [200, 'pull-list://app/', true])
    const loaded = once(page, 'did-finish-load')
    await evaluate(`document.querySelector('a[href="/desktop/settings"]').click()`)
    await loaded
    assert.equal(page.getURL(), 'pull-list://app/desktop/settings')
    await evaluate(`new Promise(resolve => {
      const timer = setInterval(() => {
        if (!document.getElementById('pages').hidden || document.getElementById('status').classList.contains('error')) {
          clearInterval(timer); resolve()
        }
      }, 50)
    })`)
    assert.equal(await evaluate('document.getElementById("status").textContent'), '')
    assert.equal(await evaluate('document.getElementById("agent").options.length'), 7)
    assert.equal(await evaluate('document.getElementById("auto").checked'), false)
    assert.equal(await evaluate(`fetch('/desktop/web').then(r => r.json()).then(w => w.running)`), false)
    const saved = await evaluate(`(async () => {
      const types = document.getElementById('hiddenIssueTypes')
      types.value = 'Epic'
      types.dispatchEvent(new Event('input'))
      document.getElementById('add').click()
      const inputs = document.querySelectorAll('#pools input')
      inputs[1].value = 'team'
      inputs[1].dispatchEvent(new Event('input'))
      inputs[3].value = 'team/source'
      inputs[3].dispatchEvent(new Event('input'))
      document.getElementById('save').click()
      while (!document.getElementById('status').textContent) await new Promise(r => setTimeout(r, 30))
      const data = await (await fetch('/desktop/export')).json()
      return [data.workflow.hiddenIssueTypes, data.pools[0]?.scope, document.getElementById('status').textContent]
    })()`)
    assert.deepEqual(saved, ['Epic', 'team', 'Saved'])
    const reloaded = once(page, 'did-finish-load')
    page.reload()
    await reloaded
    assert.equal(await evaluate(`fetch('/desktop/export').then(r => r.json()).then(s => s.pools[0].source.repository._0)`), 'team/source')
    console.log('Electron sign-in, protocol, isolated settings and Swift persistence passed.')
    app.quit()
  } catch (error) { fail(error) }
})
require('../main.cjs')
