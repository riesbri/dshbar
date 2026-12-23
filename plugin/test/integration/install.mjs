// Documented installer path into an isolated managed profile: install from a bundled
// app copy, run keyless, reinstall from the app copy itself, fail an upgrade before
// and after pnpm mutates the profile, move the app, remove it, then uninstall. The
// final section installs and uninstalls through the Desktop-app default layout into
// an isolated ~/.dsh, again with no production profile touched.
//
//   DSH_PREFIX=<npm prefix> WORK=<empty scratch dir> node test/integration/install.mjs

import assert from 'node:assert/strict'
import { execFile, execFileSync, spawn } from 'node:child_process'
import { appendFileSync, chmodSync, copyFileSync, cpSync, existsSync, mkdirSync, readFileSync, readdirSync, realpathSync, renameSync, rmSync, writeFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { dirname, join } from 'node:path'
import { promisify } from 'node:util'
import { fileURLToPath, pathToFileURL } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const repo = join(here, '../../..')
const pluginDir = join(here, '../..')
const helper = realpathSync(join(here, '../../../.build/debug/dshbar-status-writer'))
const prefix = process.env.DSH_PREFIX
const work = process.env.WORK
assert.ok(prefix && work && existsSync(helper))
const require = createRequire(join(prefix, 'package.json'))
const { startMockLlmServer } = await import(pathToFileURL(require.resolve('@deepseek-ai/dsh-llm-mock-server')))
const dsh = join(prefix, 'node_modules/.bin/dsh')
const home = join(work, 'dsh-home')
const statusDir = join(work, 'status')
const root = join(work, 'root')
// A space and an apostrophe exercise the installer's YAML scalar and shell quoting.
const support = join(process.env.HOME, 'Library/Caches', `dshbar-install-test-${process.pid}-${Date.now()} support's dir`)
const desktopUserHome = join(work, 'desktop-user-home')
const desktopHome = join(desktopUserHome, '.dsh')
const desktopStatusDir = join(work, 'desktop-status')
const desktopSupport = join(work, "desktop support's dir")
const desktopApp = join(work, 'Desktop Applications', 'DeepSeek Harness.app')
const app = join(work, 'DshBar.app')
const movedApp = join(work, 'DshBar moved.app')
const profile = join(home, 'profiles/headless')
const profilePatch = join(profile, 'cordis.patch.yml')
const installerScript = join(repo, 'scripts/install-harness-plugin.sh')
mkdirSync(home, { recursive: true })
mkdirSync(root, { recursive: true })
const env = { ...process.env, DSH_HOME: home, DSHBAR_STATUS_DIR: statusDir, DSHBAR_SUPPORT_DIR: support }
const run = promisify(execFile)
process.on('exit', () => {
  rmSync(support, { recursive: true, force: true })
  rmSync(desktopSupport, { recursive: true, force: true })
})

const unrelatedPatch = '# Unrelated user override; the installer must not rewrite this file.\n- id: fs-sandbox\n  config: {}\n'

function makeApp() {
  rmSync(app, { recursive: true, force: true })
  mkdirSync(join(app, 'Contents/Resources'), { recursive: true })
  mkdirSync(join(app, 'Contents/Helpers'), { recursive: true })
  mkdirSync(join(app, 'Contents/MacOS'), { recursive: true })
  writeFileSync(join(app, 'Contents/Info.plist'), 'test bundle')
  writeFileSync(join(app, 'Contents/MacOS/DshBar'), '#!/bin/sh\nexit 0\n')
  chmodSync(join(app, 'Contents/MacOS/DshBar'), 0o755)
  cpSync(pluginDir, join(app, 'Contents/Resources/harness-plugin'), { recursive: true })
  copyFileSync(helper, join(app, 'Contents/Helpers/dshbar-status-writer'))
  chmodSync(join(app, 'Contents/Helpers/dshbar-status-writer'), 0o755)
  copyFileSync(installerScript, join(app, 'Contents/Resources/install-harness-plugin.sh'))
  chmodSync(join(app, 'Contents/Resources/install-harness-plugin.sh'), 0o755)
}

function installerArgs(...args) {
  return ['--dsh', dsh, '--home', home, '--root', root, ...args]
}

async function installer(...args) {
  return run(installerScript, installerArgs(...args), { env })
}

async function installerExpectFailure(args, dshPath = dsh, extraEnv = {}) {
  try {
    await run(installerScript, ['--dsh', dshPath, '--home', home, '--root', root, ...args], { env: { ...env, ...extraEnv } })
  } catch (error) {
    return { code: error.code, stdout: error.stdout, stderr: error.stderr }
  }
  assert.fail('the installer unexpectedly succeeded')
}

async function dump(runtimeDsh = dsh, runEnv = env) {
  return run(runtimeDsh, ['--profile', 'headless', '--dump-config'], { env: runEnv })
}

async function prompt(runtimeDsh = dsh, runEnv = env, directory = statusDir) {
  const server = await startMockLlmServer({ sequence: ['success'], repeatLast: true, apiKey: 'mock-key' })
  const names = new Set()
  const timer = setInterval(() => {
    try { for (const n of readdirSync(directory)) if (n.endsWith('.json') && !n.startsWith('.')) names.add(n) } catch { /* absent */ }
  }, 2)
  const child = spawn(runtimeDsh, ['--profile', 'headless', 'hi'], {
    env: { ...runEnv, DEEPSEEK_BASE_URL: `${server.baseURL}/v1`, DEEPSEEK_API_KEY: 'mock-key' }, stdio: 'ignore',
  })
  const code = await new Promise(resolve => child.on('close', resolve))
  clearInterval(timer)
  await server.close()
  return { code, records: names.size, remaining: existsSync(directory) ? readdirSync(directory).length : 0 }
}

function shellQuote(value) {
  return `'${value.replaceAll("'", "'\\''")}'`
}

function supportProfile() {
  const key = readdirSync(support).find(name => /^\d+$/.test(name))
  return key === undefined ? undefined : join(support, key)
}

const result = {}
// Initialize the profile first so the unrelated user patch is not the template
// that profile initialization would create.
await run(dsh, ['plugin', '--profile', 'headless', 'list'], { env })
mkdirSync(profile, { recursive: true })
writeFileSync(profilePatch, unrelatedPatch)
makeApp()

const installed = await installer('--app', app, '--profile', 'headless')
result.add = installed.stdout.split('\n').filter(l => l.includes('Installed')).join(' ').trim()
const manifest = JSON.parse(readFileSync(join(profile, 'package.json'), 'utf8'))
assert.ok(manifest.dsh.profile.bundles.includes('dsh-plugin-dshbar'))
let dependency = manifest.dependencies['dsh-plugin-dshbar']
assert.match(dependency, /^file:/)
assert.equal(readFileSync(profilePatch, 'utf8'), unrelatedPatch, 'the user patch must not be rewritten')
const installedPlugin = join(profile, 'node_modules/dsh-plugin-dshbar')
assert.ok(existsSync(join(installedPlugin, 'package.json')))
assert.ok(existsSync(join(installedPlugin, 'src/index.js')))
const supportDir = supportProfile()
assert.ok(supportDir)
let helperPath = join(dependency.replace(/^file:/, ''), 'Helpers/dshbar-status-writer')
assert.ok(existsSync(helperPath))
const supportReal = realpathSync(supportDir)
assert.ok(dependency.startsWith(`file:${supportReal}/`))
let installedPatch = readFileSync(join(installedPlugin, 'cordis.patch.yml'), 'utf8')
assert.ok(installedPatch.includes(`helper: '${helperPath.replaceAll("'", "''")}'`), installedPatch)
assert.ok(!installedPatch.includes(app), 'the app path must not leak into the installed copy')
const dumpInstalled = await dump()
result.composedRow = /dshbar-status/.test(dumpInstalled.stdout)
result.composedHelper = /dshbar-status-writer/.test(dumpInstalled.stdout)
assert.ok(result.composedRow && result.composedHelper)
result.installedRun = await prompt()
assert.equal(result.installedRun.code, 0)
assert.equal(result.installedRun.records, 1, 'installed bundle publishes')
assert.equal(result.installedRun.remaining, 0)

// The copied installer at Contents/Resources must resolve its enclosing app when
// called from an arbitrary cwd with no --app.
appendFileSync(join(app, 'Contents/Resources/harness-plugin/src/tracker.js'), '\n// bundle-relative-marker\n')
const bundledInstaller = join(app, 'Contents/Resources/install-harness-plugin.sh')
const fromBundle = await run(bundledInstaller, ['--dsh', dsh, '--home', home, '--root', root, '--profile', 'headless'], { env, cwd: work })
result.bundleRelative = fromBundle.stdout.split('\n').filter(l => l.includes('Installed')).join(' ').trim()
assert.ok(readFileSync(join(installedPlugin, 'src/tracker.js'), 'utf8').includes('bundle-relative-marker'))
const secondDependency = JSON.parse(readFileSync(join(profile, 'package.json'), 'utf8')).dependencies['dsh-plugin-dshbar']
assert.notEqual(secondDependency, dependency)
assert.ok(existsSync(secondDependency.replace(/^file:/, '')))
assert.ok(!existsSync(dependency.replace(/^file:/, '')), 'the old generation is removed')
dependency = secondDependency

// Re-running the installer after changing the app must replace the installed copy.
appendFileSync(join(app, 'Contents/Resources/harness-plugin/src/tracker.js'), '\n// upgrade-marker\n')
await installer('--app', app, '--profile', 'headless')
assert.ok(readFileSync(join(installedPlugin, 'src/tracker.js'), 'utf8').includes('upgrade-marker'))
dependency = JSON.parse(readFileSync(join(profile, 'package.json'), 'utf8')).dependencies['dsh-plugin-dshbar']
result.upgraded = true

// Moving the app must not break the stable copies or the profile.
renameSync(app, movedApp)
const dumpMoved = await dump()
result.composedAfterMove = /dshbar-status/.test(dumpMoved.stdout)
assert.ok(result.composedAfterMove)
result.movedRun = await prompt()
assert.equal(result.movedRun.code, 0)
assert.equal(result.movedRun.records, 1, 'relocated app still publishes')
assert.equal(result.movedRun.remaining, 0)

// Fail the add before it mutates anything: the previous working install stays.
const wrapper = join(work, 'rollback-dsh')
const flag = join(work, 'rollback-flag')
writeFileSync(wrapper, `#!/bin/sh
set -eu
if [ -f "$ROLLBACK_FLAG" ] && [ "$1" = plugin ]; then
    case " $* " in
        *" add "*)
            rm -f "$ROLLBACK_FLAG"
            if [ "\${ROLLBACK_MODE:-before}" = after ]; then
                "$ROLLBACK_DSH" "$@"
            fi
            exit 1
            ;;
    esac
fi
exec "$ROLLBACK_DSH" "$@"
`)
chmodSync(wrapper, 0o755)
const before = dependency
const beforeHelper = join(before.replace(/^file:/, ''), 'Helpers/dshbar-status-writer')
const beforeHelperBytes = readFileSync(beforeHelper)
const beforePatch = readFileSync(join(installedPlugin, 'cordis.patch.yml'), 'utf8')
writeFileSync(flag, '1')
const failedBefore = await installerExpectFailure(['--app', movedApp, '--profile', 'headless'], wrapper,
  { ROLLBACK_DSH: dsh, ROLLBACK_FLAG: flag, ROLLBACK_MODE: 'before' })
result.failedBefore = { code: failedBefore.code, kept: JSON.parse(readFileSync(join(profile, 'package.json'), 'utf8')).dependencies['dsh-plugin-dshbar'] === before }
assert.notEqual(failedBefore.code, 0)
assert.ok(result.failedBefore.kept)
assert.match(failedBefore.stderr, /still composed|Previous install restored/)
assert.deepEqual(readFileSync(beforeHelper), beforeHelperBytes, 'failed-before keeps the old helper')
assert.equal(readFileSync(join(installedPlugin, 'cordis.patch.yml'), 'utf8'), beforePatch, 'failed-before keeps the old plugin/helper pair')
const beforeRun = await prompt()
assert.equal(beforeRun.code, 0)
assert.equal(beforeRun.records, 1, 'failed upgrade before mutation keeps publishing')

// Fail the add after pnpm replaced the package: the installer must reinstall the
// previous copy rather than leave the profile empty.
writeFileSync(flag, '1')
const failedAfter = await installerExpectFailure(['--app', movedApp, '--profile', 'headless'], wrapper,
  { ROLLBACK_DSH: dsh, ROLLBACK_FLAG: flag, ROLLBACK_MODE: 'after' })
result.failedAfter = { code: failedAfter.code, restored: /Previous install restored/.test(failedAfter.stderr) }
assert.notEqual(failedAfter.code, 0)
assert.ok(result.failedAfter.restored, failedAfter.stderr)
assert.equal(JSON.parse(readFileSync(join(profile, 'package.json'), 'utf8')).dependencies['dsh-plugin-dshbar'], before)
assert.deepEqual(readFileSync(beforeHelper), beforeHelperBytes, 'restored install keeps the old helper')
assert.equal(readFileSync(join(installedPlugin, 'cordis.patch.yml'), 'utf8'), beforePatch, 'restored install keeps the old plugin/helper pair')
const afterRun = await prompt()
assert.equal(afterRun.code, 0)
assert.equal(afterRun.records, 1, 'restored install still publishes')

// Removing the app must not break composition, and uninstall must work without it.
rmSync(movedApp, { recursive: true, force: true })
const dumpAfterRemoval = await dump()
result.composedAfterAppRemoval = /dshbar-status/.test(dumpAfterRemoval.stdout)
const uninstalled = await installer('--profile', 'headless', '--uninstall')
result.uninstall = uninstalled.stdout.trim()
const after = await dump()
result.removedFromComposition = !/dshbar-status|dsh-plugin-dshbar/.test(after.stdout)
assert.ok(!existsSync(installedPlugin))
assert.ok(!existsSync(supportDir))
assert.ok(!existsSync(support))
assert.equal(readFileSync(profilePatch, 'utf8'), unrelatedPatch, 'uninstall must not rewrite the user patch')
result.uninstalledRun = await prompt()
assert.equal(result.uninstalledRun.code, 0)
assert.equal(result.uninstalledRun.records, 0, 'nothing published after uninstall')
const again = await installer('--profile', 'headless', '--uninstall')
result.repeatedUninstall = /was not installed/.test(again.stdout)
assert.ok(result.repeatedUninstall)
assert.ok(result.composedAfterAppRemoval && result.removedFromComposition)
rmSync(support, { recursive: true, force: true })

// Desktop-app default layout: no --dsh/--home/--root, scratch HOME and a fake
// Desktop app bundle carrying a real supported runtime. The installer must use
// the Desktop app's bundled dsh and ${HOME}/.dsh without touching the real home.
const actualDesktopDsh = '/Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin/dsh'
let desktopRuntimeDsh = dsh
if (existsSync(actualDesktopDsh)) {
  try {
    const version = path => execFileSync(path, ['--version'], { encoding: 'utf8' }).trim()
    if (version(actualDesktopDsh) === version(dsh)) {
      desktopRuntimeDsh = actualDesktopDsh
    }
  } catch { /* fall back to the npm prefix runtime */ }
}
result.desktopRuntime = desktopRuntimeDsh === actualDesktopDsh ? 'DeepSeek Harness Desktop app' : 'DSH_PREFIX runtime'
const desktopBundledDsh = join(desktopApp, 'Contents/Resources/runtime/cli/bin/dsh')
mkdirSync(dirname(desktopBundledDsh), { recursive: true })
mkdirSync(join(desktopApp, 'Contents/MacOS'), { recursive: true })
writeFileSync(join(desktopApp, 'Contents/Info.plist'),
  '<plist version="1.0"><dict><key>CFBundleShortVersionString</key><string>0.3.0</string></dict></plist>\n')
writeFileSync(join(desktopApp, 'Contents/MacOS/DeepSeek Harness'), '#!/bin/sh\nexit 0\n')
chmodSync(join(desktopApp, 'Contents/MacOS/DeepSeek Harness'), 0o755)
writeFileSync(desktopBundledDsh, `#!/bin/sh\nexec ${shellQuote(desktopRuntimeDsh)} "$@"\n`)
chmodSync(desktopBundledDsh, 0o755)
mkdirSync(desktopHome, { recursive: true })
const desktopEnv = {
  ...process.env,
  HOME: desktopUserHome,
  DSH_HOME: '',
  DSHRS_HARNESS: '',
  DSHRS_DESKTOP_APP: desktopApp,
  DSHBAR_STATUS_DIR: desktopStatusDir,
  DSHBAR_SUPPORT_DIR: desktopSupport,
}
await run(desktopRuntimeDsh, ['plugin', '--profile', 'headless', 'list'], { env: { ...desktopEnv, DSH_HOME: desktopHome } })
mkdirSync(join(desktopHome, 'profiles/headless'), { recursive: true })
const desktopProfilePatch = join(desktopHome, 'profiles/headless/cordis.patch.yml')
writeFileSync(desktopProfilePatch, unrelatedPatch)
makeApp()
const desktopBundledInstaller = join(app, 'Contents/Resources/install-harness-plugin.sh')
const desktopInstalled = await run(desktopBundledInstaller, ['--profile', 'headless'], { env: desktopEnv, cwd: work })
result.desktopDefault = desktopInstalled.stdout.split('\n').filter(l => l.includes('Installed')).join(' ').trim()
const desktopManifestPath = join(desktopHome, 'profiles/headless/package.json')
const desktopManifest = JSON.parse(readFileSync(desktopManifestPath, 'utf8'))
assert.ok(desktopManifest.dsh.profile.bundles.includes('dsh-plugin-dshbar'))
const desktopDependency = desktopManifest.dependencies['dsh-plugin-dshbar']
assert.match(desktopDependency, /^file:/)
const desktopSupportDir = readdirSync(desktopSupport).find(name => /^\d+$/.test(name))
assert.ok(desktopSupportDir)
const desktopSupportDirPath = realpathSync(join(desktopSupport, desktopSupportDir))
assert.ok(desktopDependency.startsWith(`file:${desktopSupportDirPath}/`))
assert.equal(readFileSync(desktopProfilePatch, 'utf8'), unrelatedPatch)
const desktopInstalledPlugin = join(desktopHome, 'profiles/headless/node_modules/dsh-plugin-dshbar')
assert.ok(existsSync(join(desktopInstalledPlugin, 'package.json')))
assert.ok(existsSync(join(desktopInstalledPlugin, 'src/index.js')))
const desktopRunEnv = { ...desktopEnv, DSH_HOME: desktopHome }
const desktopDump = await dump(desktopRuntimeDsh, desktopRunEnv)
assert.ok(/dshbar-status/.test(desktopDump.stdout) && /dshbar-status-writer/.test(desktopDump.stdout))
result.desktopRun = await prompt(desktopRuntimeDsh, desktopRunEnv, desktopStatusDir)
assert.equal(result.desktopRun.code, 0)
assert.equal(result.desktopRun.records, 1, 'Desktop runtime session publishes')
assert.equal(result.desktopRun.remaining, 0)
const desktopUninstalled = await run(desktopBundledInstaller, ['--profile', 'headless', '--uninstall'], { env: desktopEnv, cwd: work })
result.desktopUninstall = desktopUninstalled.stdout.trim()
const desktopAfter = await dump(desktopRuntimeDsh, desktopRunEnv)
assert.ok(!/dshbar-status|dsh-plugin-dshbar/.test(desktopAfter.stdout))
assert.ok(!existsSync(desktopInstalledPlugin))
assert.ok(!existsSync(desktopSupportDirPath))
assert.equal(readFileSync(desktopProfilePatch, 'utf8'), unrelatedPatch)
result.desktopUninstalledRun = await prompt(desktopRuntimeDsh, desktopRunEnv, desktopStatusDir)
assert.equal(result.desktopUninstalledRun.code, 0)
assert.equal(result.desktopUninstalledRun.records, 0, 'nothing published after Desktop uninstall')
const desktopAgain = await run(desktopBundledInstaller, ['--profile', 'headless', '--uninstall'], { env: desktopEnv, cwd: work })
assert.match(desktopAgain.stdout, /was not installed/)
rmSync(desktopSupport, { recursive: true, force: true })
console.log(JSON.stringify(result, null, 2))
