import { execFileSync } from 'node:child_process'
import { copyFileSync, existsSync, mkdirSync, readFileSync, readdirSync, renameSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { basename, dirname, join, resolve } from 'node:path'
import { packager } from '@electron/packager'

const release = process.argv.includes('--package')
const platform = process.platform
const executable = platform === 'win32' ? 'PullList.exe' : 'PullList'
const backend = resolve('build/backend')
mkdirSync(backend, { recursive: true })

// Assemble plugins against this checkout, not the published main branch.
function swiftPackage() {
  if (!existsSync('plugins.txt')) return '.'
  const plugins = readFileSync('plugins.txt', 'utf8').split(/\r?\n/).map(s => s.trim())
    .filter(s => s && !s.startsWith('#')).map(line => {
      const [name, source] = line.split(/\s+/, 2)
      if (!source || !/^[A-Za-z_]\w*$/.test(name)) throw Error(`Invalid plugin: ${line}`)
      const remote = /^(https?:\/\/|git@)/.test(source)
      const path = remote ? source : resolve(source.replace(/^~(?=\/)/, homedir()))
      const dependency = remote ? `url: ${JSON.stringify(path)}, branch: "main"` : `path: ${JSON.stringify(path)}`
      return { name, dependency, identity: basename(path, '.git') }
    })
  if (!plugins.length) return '.'
  const dir = resolve('build/assembly')
  mkdirSync(join(dir, 'Sources/PullList'), { recursive: true })
  writeFileSync(join(dir, 'Package.swift'), `// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "Assembly", platforms: [.macOS(.v14)], dependencies: [
  .package(name: "Core", path: "../.."),
  ${plugins.map(p => `.package(${p.dependency})`).join(',\n  ')}
], targets: [.executableTarget(name: "PullList", dependencies: [
  .product(name: "PullListCore", package: "Core"),
  ${plugins.map(p => `.product(name: "${p.name}", package: ${JSON.stringify(p.identity)})`).join(',\n  ')}
])])
`)
  writeFileSync(join(dir, 'Sources/PullList/App.swift'), `import PullListCore
${plugins.map(p => `import ${p.name}`).join('\n')}
@main enum App {
  @MainActor static func main() async {
    await DesktopHost.run(plugins: ${plugins.map(p => `${p.name}.pullListPlugins()`).join(' + ')})
  }
}
`)
  return dir
}

const args = ['build', '--package-path', swiftPackage(), '-c', release ? 'release' : 'debug']
if (release && platform === 'linux') args.push('--static-swift-stdlib')
execFileSync('swift', [...args, '--product', 'PullList'], { stdio: 'inherit' })
const bin = execFileSync('swift', [...args, '--show-bin-path'], { encoding: 'utf8' }).trim()
// Replacing the inode avoids macOS reusing the previous executable's code signature.
const staged = join(backend, `${executable}.${process.pid}`)
copyFileSync(join(bin, executable), staged)
renameSync(staged, join(backend, executable))
if (platform === 'win32') {
  const runtime = execFileSync('where.exe', ['swiftCore.dll'], { encoding: 'utf8' }).split(/\r?\n/)[0]
  for (const dir of [dirname(runtime), bin]) {
    for (const file of readdirSync(dir).filter(f => f.toLowerCase().endsWith('.dll'))) {
      copyFileSync(join(dir, file), join(backend, file))
    }
  }
}

if (release) {
  let icon
  if (platform === 'darwin') {
    const set = 'build/PullList.iconset'
    mkdirSync(set, { recursive: true })
    for (const size of [16, 32, 128, 256, 512]) {
      for (const scale of [1, 2]) {
        const pixels = String(size * scale)
        const file = `icon_${size}x${size}${scale === 2 ? '@2x' : ''}.png`
        execFileSync('sips', ['-z', pixels, pixels, 'Icon/icon-1024.png', '--out', join(set, file)])
      }
    }
    icon = 'build/PullList.icns'
    execFileSync('iconutil', ['-c', 'icns', set, '-o', icon])
  }
  const output = await packager({
    dir: '.', out: 'dist', overwrite: true, asar: true, icon,
    name: 'Pull List', appBundleId: 'com.emlawsoftware.pulllist.desktop',
    extraResource: [backend],
    ignore: path => Boolean(path) && (!/^\/(desktop|Icon|node_modules|package\.json)(\/|$)/.test(path)
      || /^\/desktop\/(test|build\.mjs)/.test(path) || path.endsWith('.swift'))
  })
  console.log(output.join('\n'))
}
