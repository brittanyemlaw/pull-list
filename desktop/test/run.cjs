const { spawnSync } = require('node:child_process')
const { mkdtempSync, rmSync } = require('node:fs')
const { tmpdir } = require('node:os')
const { join } = require('node:path')

const directory = mkdtempSync(join(tmpdir(), 'pull-list-smoke-'))
try {
  const result = spawnSync(require('electron'), [join(__dirname, 'smoke.cjs'), '--preview'], {
    env: { ...process.env, PULL_LIST_TEST_DIR: directory }, stdio: 'inherit', timeout: 45000
  })
  if (result.error) throw result.error
  process.exitCode = result.status ?? 1
} finally {
  rmSync(directory, { recursive: true, force: true, maxRetries: 5 })
}
