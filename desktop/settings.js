const $ = id => document.getElementById(id)
let settings, options, dirty = false
const status = (message, error = false) => {
  $('status').textContent = message
  $('status').classList.toggle('error', error)
}
function action(button, handler) {
  button.onclick = async () => {
    button.disabled = true
    status('')
    try { await handler() } catch (error) { status(error.message, true) }
    finally { button.disabled = button.id === 'save' && !dirty }
  }
}
async function api(path, fields) {
  const response = await fetch('/desktop/' + path, fields && { method: 'POST', body: new URLSearchParams(fields) })
  if (!response.ok) throw Error(await response.text())
  return response.json()
}
function changed() {
  dirty = true
  $('save').disabled = false
  status('Unsaved changes')
}
function element(tag, text) {
  const node = document.createElement(tag)
  if (text) node.textContent = text
  return node
}
function field(parent, title, value, update, type = 'text') {
  const label = element('label', title)
  const input = element(type === 'textarea' ? 'textarea' : 'input')
  if (type === 'checkbox') {
    input.type = type
    input.checked = value
    label.prepend(input)
  } else {
    input.value = value
    label.append(input)
  }
  input.oninput = () => { update(type === 'checkbox' ? input.checked : input.value); changed() }
  parent.append(label)
  return input
}
function button(parent, title, handler) {
  const node = element('button', title)
  action(node, handler)
  parent.append(node)
  return node
}
function list(value) {
  return value.split(/[,\s]+/).filter(Boolean)
}
function showSection() {
  const sections = [...document.querySelectorAll('#pages > section')]
  const current = sections.find(node => '#' + node.id === location.hash) || sections[0]
  for (const node of sections) node.hidden = node !== current
  for (const link of document.querySelectorAll('nav a')) link.classList.toggle('selected', link.hash === '#' + current.id)
  window.scrollTo(0, 0)
}
function editAgent() {
  const agent = settings.agents.find(a => a.kind === $('agent').value)
  const meta = options.agents.find(a => a.kind === agent.kind)
  const editor = $('agentEditor')
  editor.replaceChildren()
  editor.dataset.kind = agent.kind
  const label = element('label', 'Run in')
  const environment = element('select')
  for (const env of meta.environments) environment.add(new Option(env.label, env.id))
  environment.value = agent.environment
  label.append(environment)
  const access = element('p')
  editor.append(label, access)
  const model = field(editor, 'Model', agent.model, value => { agent.model = value })
  model.setAttribute('list', 'models')
  model.placeholder = 'Use default model'
  function describe() {
    access.textContent = meta.environments.find(env => env.id === agent.environment).access
    model.disabled = agent.environment === 'app'
  }
  environment.onchange = () => { agent.environment = environment.value; describe(); changed() }
  describe()
  if (meta.extras) {
    const extras = field(editor, 'Extra repositories', agent.extraRepos, value => { agent.extraRepos = value })
    extras.placeholder = 'owner/repo, owner/docs'
    editor.append(element('h3', 'Overrides'), element('p', 'A repository overrides its owner. Leave the list empty to include no extras.'))
    const overrides = element('div')
    editor.append(overrides)
    function addRule(scope, repos) {
      const row = element('div')
      row.className = 'rule'
      const key = field(row, 'Owner or repository', scope, sync)
      const value = field(row, 'Extra repositories', repos, sync)
      function sync() {
        const rules = [...overrides.children].map(r => {
          const [name, extra] = r.querySelectorAll('input')
          return [name.value.trim().toLowerCase(), extra.value]
        })
        agent.overrides = Object.fromEntries(rules)
        overrides.toggleAttribute('data-duplicates', Object.keys(agent.overrides).length !== rules.length)
      }
      button(row, 'Remove', () => { row.remove(); sync(); changed() })
      overrides.append(row)
      key.placeholder = 'owner/repo'
      value.placeholder = 'No extras'
      sync()
    }
    for (const [scope, repos] of Object.entries(agent.overrides)) addRule(scope, repos)
    button(editor, 'Add override', () => { addRule('', ''); changed() })
  }
  const prompt = field(editor, 'Prompt', agent.prompt || meta.prompt, text => { agent.prompt = text }, 'textarea')
  prompt.rows = 15
  button(editor, 'Restore default', () => { prompt.value = meta.prompt; agent.prompt = ''; changed() })
}
function editPool(pool) {
  const box = element('fieldset')
  $('pools').append(box)
  field(box, ' Enabled', pool.enabled, value => { pool.enabled = value }, 'checkbox')
  field(box, 'Applies to', pool.scope, value => { pool.scope = value.trim().toLowerCase() }).placeholder = 'owner/repo, owner or *'
  let byName = Boolean(pool.source.names)
  field(box, ' Use individual names', byName, value => { byName = value; source.value = ''; setSource('') }, 'checkbox')
  function setSource(value) {
    pool.source = byName ? { names: { _0: list(value) } } : { repository: { _0: value.trim().toLowerCase() } }
  }
  const source = field(box, 'Source repository or Codespace names', pool.source.repository?._0 ?? pool.source.names._0.join(', '), setSource)
  field(box, ' Test pull requests', pool.tests, value => { pool.tests = value }, 'checkbox')
  field(box, ' Run agents', pool.agents, value => {
    pool.agents = value
    dedicated.disabled = !value
    if (!value) { dedicated.value = ''; pool.reservation = { automatic: {} } }
  }, 'checkbox')
  const dedicated = field(box, 'Dedicated Codespace for agents', pool.reservation.dedicated?._0 || '', value => {
    pool.reservation = value.trim() ? { dedicated: { _0: value.trim() } } : { automatic: {} }
  })
  dedicated.placeholder = 'Reserve automatically'
  dedicated.disabled = !pool.agents
  const report = element('p')
  box.append(report)
  button(box, 'Verify', async () => {
    report.textContent = 'Checking tools and access…'
    try { report.textContent = (await api('verify', { data: JSON.stringify(pool) })).join('\n') }
    catch (error) { report.textContent = error.message }
  })
  button(box, 'Remove pool', () => { settings.pools.splice(settings.pools.indexOf(pool), 1); box.remove(); changed() })
}
async function web(fields) {
  const info = await api('web', fields)
  $('port').disabled = info.running
  if (document.activeElement !== $('port')) $('port').value = info.port
  $('listen').textContent = info.running ? 'Stop web access' : 'Start web access'
  $('pair').disabled = !info.running
  $('urls').textContent = info.running ? info.urls.join('\n') : 'Web access is off.'
  $('fingerprint').textContent = info.fingerprint ? `Verify this SHA-256 fingerprint before pairing:\n${info.fingerprint}` : ''
  $('code').textContent = info.code ? `${info.code} · expires at ${new Date(info.expires).toLocaleTimeString()} or after five tries` : ''
  $('devices').replaceChildren()
  for (const device of info.devices) {
    const seen = device.lastSeen ? ` · last seen ${new Date(device.lastSeen).toLocaleString()}` : ''
    const row = element('p', `${device.name} · paired ${new Date(device.paired).toLocaleString()}${seen} `)
    button(row, 'Revoke', () => web({ action: 'revoke', id: device.id }))
    $('devices').append(row)
  }
  action($('listen'), () => web({ action: info.running ? 'stop' : 'start', port: $('port').value }))
}
function transfer() {
  for (const control of document.querySelectorAll('[data-export]')) action(control, async () => {
    const file = await api('export')
    const lanes = control.dataset.export === 'lanes'
    const link = element('a')
    link.download = lanes ? 'check-lanes.json' : 'pull-list-settings.json'
    link.href = URL.createObjectURL(new Blob([JSON.stringify(lanes ? file.lanes : file, null, 2)], { type: 'application/json' }))
    link.click()
    setTimeout(() => URL.revokeObjectURL(link.href), 1000)
  })
  for (const control of document.querySelectorAll('[data-import]')) action(control, () => {
    if (dirty) throw Error('Save your changes before importing.')
    $('file').value = ''
    $('file').onchange = async () => {
      try {
        const data = await $('file').files[0].text()
        const lanes = control.dataset.import === 'lanes'
        const preview = await api(lanes ? 'lanes' : 'preview', { data })
        $('summary').textContent = lanes ? `Import these lanes. Replacing: ${preview.join(', ') || 'none'}.`
          : 'Replace all settings and turn off Auto and web access. Sign-in and item history stay on this device.'
        $('preview').querySelector('pre').textContent = JSON.stringify(JSON.parse(data), null, 2)
        $('apply').textContent = lanes ? 'Import lanes' : 'Replace settings'
        action($('apply'), async () => {
          $('preview').close()
          await api(lanes ? 'lanes' : 'import', { data, apply: '1' })
          location.reload()
        })
        $('preview').showModal()
      } catch (error) { status(error.message, true) }
    }
    $('file').click()
  })
  $('cancel').onclick = () => $('preview').close()
}
async function init() {
  [settings, options] = await Promise.all([api('export'), api('options')])
  for (const key of ['defaultModel', 'clonesFolder', 'generalPrompt', 'redacted', ...Object.keys(settings.workflow)]) {
    const target = key in settings.workflow ? settings.workflow : settings
    const prop = $(key).type === 'checkbox' ? 'checked' : 'value'
    $(key)[prop] = target[key] ?? options.general
    $(key).oninput = () => { target[key] = $(key)[prop]; changed() }
  }
  for (const id of ['clear', 'restore']) $(id).onclick = () => {
    $('generalPrompt').value = id === 'clear' ? '' : options.general
    if (id === 'clear') settings.generalPrompt = ''
    else delete settings.generalPrompt
    changed()
  }
  $('excluded').value = settings.testsDisabledRepos.join(', ')
  $('excluded').oninput = () => { settings.testsDisabledRepos = list($('excluded').value); changed() }
  $('auto').checked = options.auto
  $('auto').disabled = !options.signedIn
  $('auto').onchange = async () => {
    try {
      const response = await fetch('/auto', { method: 'POST', body: new URLSearchParams({ on: $('auto').checked ? '1' : '0' }) })
      if (!response.ok) throw Error(await response.text())
    } catch (error) { $('auto').checked = !$('auto').checked; status(error.message, true) }
  }
  $('logout').disabled = !options.signedIn
  action($('logout'), async () => {
    const response = await fetch('/desktop/sign-out', { method: 'POST' })
    if (!response.ok) throw Error(await response.text())
    location.replace('/')
  })
  $('lanes').textContent = settings.lanes.map(l => `${l.label} · ${l.match}${l.hidden ? ' (hidden)' : ''}`).join('\n') || 'No check lanes configured.'
  document.querySelector('[data-export="lanes"]').disabled = !settings.lanes.length
  transfer()
  for (const agent of options.agents) $('agent').add(new Option(agent.title, agent.kind))
  $('agent').onchange = () => {
    if ($('agentEditor').querySelector('[data-duplicates]')) {
      $('agent').value = $('agentEditor').dataset.kind
      return status('Remove duplicate repository overrides first.', true)
    }
    editAgent()
  }
  editAgent()
  api('models').then(models => {
    for (const model of models) $('models').append(new Option(model.name, model.id))
  }).catch(error => status(error.message, true))
  settings.pools.forEach(editPool)
  $('add').onclick = () => {
    const pool = { id: crypto.randomUUID(), scope: '', enabled: true, tests: true, agents: false,
      source: { repository: { _0: '' } }, reservation: { automatic: {} } }
    settings.pools.push(pool)
    editPool(pool)
    changed()
  }
  $('inventory').textContent = options.poolError || options.codespaces.join('\n') || 'None discovered yet.'
  if (!options.plugins.length) $('installed').textContent = 'No plugins compiled into this build.'
  for (const plugin of options.plugins) {
    field($('installed'), plugin.name, !settings.disabledPlugins.includes(plugin.id), enabled => {
      settings.disabledPlugins = settings.disabledPlugins.filter(id => id !== plugin.id)
      if (!enabled) settings.disabledPlugins.push(plugin.id)
    }, 'checkbox')
    $('installed').append(element('p', plugin.summary))
  }
  action($('save'), async () => {
    if ($('agentEditor').querySelector('[data-duplicates]')) throw Error('Remove duplicate repository overrides first.')
    await api('save', { data: JSON.stringify(settings) })
    dirty = false
    status('Saved')
  })
  $('pages').hidden = false
  window.onhashchange = showSection
  showSection()
  action($('pair'), () => web({ action: 'pair' }))
  await web()
  setInterval(() => {
    if (!$('web').hidden && $('port').disabled) web().catch(error => status(error.message, true))
  }, 4000)
}
init().catch(error => status(error.message, true))
