// Focused installer tests with a fake `dsh`, so they run without a managed
// Harness runtime or network. test/integration/install.mjs covers the same
// script against the real runtime, including the keyless load proof.

import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
import { chmodSync, copyFileSync, cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { test } from 'node:test'

const here = dirname(fileURLToPath(import.meta.url))
const repo = join(here, '../..')
const installer = join(repo, 'scripts/install-harness-plugin.sh')

function yamlQuote(value) {
  return `'${value.replaceAll("'", "''")}'`
}

function profileKey(home, profile) {
  return execFileSync('cksum', [], { input: `${home}\n${profile}` }).toString().trim().split(/\s+/)[0]
}

function fixture(t) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), 'dshbar-installer-')))
  t.after(() => rmSync(root, { recursive: true, force: true }))
  const home = join(root, 'harness-home')
  const userHome = join(root, 'user-home')
  const managed = join(root, 'managed-root')
  const work = join(root, 'work')
  const support = join(root, "DshBar support's dir")
  const state = join(root, 'fake-dsh-state')
  const app = join(root, 'Elsewhere', 'DshBar App.app')
  for (const dir of [home, userHome, managed, work, support, state, join(app, 'Contents/Resources/harness-plugin'), join(app, 'Contents/Helpers'), join(app, 'Contents/MacOS')]) {
    mkdirSync(dir, { recursive: true })
  }
  writeFileSync(join(app, 'Contents/Info.plist'), 'fake')
  writeFileSync(join(app, 'Contents/MacOS/DshBar'), '#!/bin/sh\nexit 0\n')
  chmodSync(join(app, 'Contents/MacOS/DshBar'), 0o755)
  writeFileSync(join(app, 'Contents/Helpers/dshbar-status-writer'), '#!/bin/sh\nexit 0\n')
  chmodSync(join(app, 'Contents/Helpers/dshbar-status-writer'), 0o755)
  for (const name of ['package.json', 'cordis.patch.yml']) {
    cpSync(join(repo, 'plugin', name), join(app, 'Contents/Resources/harness-plugin', name))
  }
  cpSync(join(repo, 'plugin/src'), join(app, 'Contents/Resources/harness-plugin/src'), { recursive: true })
  cpSync(installer, join(app, 'Contents/Resources/install-harness-plugin.sh'))
  chmodSync(join(app, 'Contents/Resources/install-harness-plugin.sh'), 0o755)

  const supportProfile = join(realpathSync(support), profileKey(home, 'headless'))
  const helperPath = () => {
    return helperPathFor(home)
  }
  const supportProfileFor = (harnessHome, profile = 'headless') => join(support, profileKey(harnessHome, profile))
  const helperPathFor = (harnessHome, profile = 'headless') => {
    const dir = supportProfileFor(harnessHome, profile)
    if (!existsSync(dir)) return undefined
    const generation = readdirSync(dir).filter(name => name.startsWith('HarnessPlugin.')).sort().at(-1)
    return generation === undefined ? undefined : join(dir, generation, 'Helpers/dshbar-status-writer')
  }
  const dsh = join(root, 'fake-dsh')
  writeFileSync(dsh, `#!/bin/sh
set -eu
state="$FAKE_DSH_STATE"
profile=
action=
dump=0
spec=
printf '%s\\n' "$0 $*" >> "$state/calls.log"
if [ "\${1:-}" = --version ] || [ "\${1:-}" = -V ]; then
    version=0.3.0-rc.4
    if [ -f "$0.version" ]; then
        version=$(cat "$0.version")
    elif [ -n "\${FAKE_DSH_VERSION:-}" ]; then
        version=$FAKE_DSH_VERSION
    fi
    if [ -f "$0.version-fail" ]; then
        exit 1
    fi
    printf '%s\\n' "$version"
    exit 0
fi
while [ $# -gt 0 ]; do
    case "$1" in
        --profile) profile=$2; shift 2 ;;
        plugin) shift ;;
        --dump-config) dump=1; shift ;;
        add|remove) action=$1; shift; spec="\${1:-}"; [ $# -gt 0 ] && shift || true ;;
        *) shift ;;
    esac
done
[ -n "$profile" ] || exit 2
manifest="$DSH_HOME/profiles/$profile/package.json"
installed="$DSH_HOME/profiles/$profile/node_modules/dsh-plugin-dshbar"
if [ "$profile" = desktop ]; then
    [ "$dump" = 0 ] || { echo 'error: profile "desktop" is managed exclusively by the Electron application' >&2; exit 1; }
    [ -f "$manifest" ] || { echo 'desktop profile is not initialized' >&2; exit 1; }
fi
if [ "$dump" = 1 ]; then
    if [ -f "$state/dump-after-add" ] && [ -f "$state/added" ]; then
        rm -f "$state/dump-after-add" "$state/added"
        exit 0
    fi
    [ -f "$installed/package.json" ] || exit 0
    printf -- '- id: dshbar-status\\n  name: dsh-plugin-dshbar\\n  config:\\n    helper: fake-dshbar-status-writer\\n'
    exit 0
fi
case "$action" in
    add)
        if [ -f "$state/fail-add" ]; then
            mode=$(cat "$state/fail-add")
            rm -f "$state/fail-add"
            [ "$mode" = before ] && exit 1
            source="\${spec#file:}"
            mkdir -p "$(dirname "$installed")"
            rm -rf "$installed"
            cp -R "$source" "$installed"
            printf '{"dependencies":{"dsh-plugin-dshbar":"%s"},"dsh":{"profile":{"bundles":["dsh-plugin-dshbar"]}}}\\n' "$spec" > "$manifest"
            exit 1
        fi
        source="\${spec#file:}"
        mkdir -p "$(dirname "$installed")"
        rm -rf "$installed"
        cp -R "$source" "$installed"
        printf '{"dependencies":{"dsh-plugin-dshbar":"%s"},"dsh":{"profile":{"bundles":["dsh-plugin-dshbar"]}}}\\n' "$spec" > "$manifest"
        : > "$state/added"
        ;;
    remove)
        if [ -f "$state/fail-remove" ]; then
            rm -f "$state/fail-remove"
            exit 1
        fi
        rm -rf "$installed"
        mkdir -p "$(dirname "$manifest")"
        printf '{"dependencies":{},"dsh":{"profile":{"bundles":[]}}}\\n' > "$manifest"
        ;;
    *) exit 2 ;;
esac
`)
  chmodSync(dsh, 0o755)

  const makeDesktopApp = (desktopApp) => {
    const bundledDsh = join(desktopApp, 'Contents/Resources/runtime/cli/bin/dsh')
    mkdirSync(dirname(bundledDsh), { recursive: true })
    mkdirSync(join(desktopApp, 'Contents/MacOS'), { recursive: true })
    writeFileSync(join(desktopApp, 'Contents/Info.plist'), 'fake')
    writeFileSync(join(desktopApp, 'Contents/MacOS/DeepSeek Harness'), '#!/bin/sh\nexit 0\n')
    chmodSync(join(desktopApp, 'Contents/MacOS/DeepSeek Harness'), 0o755)
    copyFileSync(dsh, bundledDsh)
    chmodSync(bundledDsh, 0o755)
    return bundledDsh
  }
  const calls = () => {
    const log = join(state, 'calls.log')
    return existsSync(log) ? readFileSync(log, 'utf8').trim().split('\n').filter(Boolean) : []
  }
  const setDshVersion = (path, version) => writeFileSync(`${path}.version`, `${version}\n`)

  const env = {
    ...process.env,
    HOME: userHome,
    DSHBAR_SUPPORT_DIR: support,
    FAKE_DSH_STATE: state,
    DSH_HOME: '',
    DSHRS_HARNESS: 'managed',
    DSHRS_DESKTOP_APP: '',
  }
  const profileDir = join(home, 'profiles/headless')

  return {
    app, calls, dsh, desktopHome: join(userHome, '.dsh'), helperPath, helperPathFor, home, makeDesktopApp, managed, root, setDshVersion, support, supportProfile, supportProfileFor, state, userHome, env, profileDir, work,
    run: (args, extra = {}) => spawnSync(installer, args, { env: { ...env, ...extra }, cwd: work, encoding: 'utf8' }),
    runBundled: (args, extra = {}) => spawnSync(join(app, 'Contents/Resources/install-harness-plugin.sh'), args,
      { env: { ...env, ...extra }, cwd: work, encoding: 'utf8' }),
    install: (extra = {}) => spawnSync(installer, ['--app', app, '--dsh', dsh, '--home', home, '--root', managed,
      '--profile', 'headless'], { env: { ...env, ...extra }, cwd: work, encoding: 'utf8' }),
  }
}

const dep = manifest => JSON.parse(readFileSync(manifest, 'utf8')).dependencies['dsh-plugin-dshbar']
const userPatch = '# unrelated profile override\n- id: fs-sandbox\n  config: {}\n'

function seedProfile(home, profile = 'headless') {
  const dir = join(home, `profiles/${profile}`)
  mkdirSync(dir, { recursive: true })
  const manifest = join(dir, 'package.json')
  const patch = join(dir, 'cordis.patch.yml')
  const manifestText = JSON.stringify({
    dependencies: { 'dsh-plugin-dshbar': 'file:/previous/generation' },
    dsh: { profile: { bundles: ['dsh-plugin-dshbar'] } },
  }) + '\n'
  writeFileSync(manifest, manifestText)
  writeFileSync(patch, userPatch)
  return { dir, manifest, patch, manifestText, patchText: userPatch }
}

function setupManagedRoot(f, { active, versions = [], selection = true, selectionText } = {}) {
  const root = join(f.userHome, 'Library/Application Support/dshrs')
  const home = join(root, 'harness-home')
  mkdirSync(home, { recursive: true })
  const dshs = {}
  for (const version of versions) {
    const runtimeDsh = join(root, `runtimes/harness-${version}/node_modules/.bin/dsh`)
    mkdirSync(dirname(runtimeDsh), { recursive: true })
    copyFileSync(f.dsh, runtimeDsh)
    chmodSync(runtimeDsh, 0o755)
    f.setDshVersion(runtimeDsh, version)
    dshs[version] = runtimeDsh
  }
  if (selection) {
    mkdirSync(join(root, 'state'), { recursive: true })
    writeFileSync(join(root, 'state/selection.json'), selectionText
      ?? `${JSON.stringify(active === undefined ? { previous: null } : { active, previous: null })}\n`)
  }
  return { root, home, dshs }
}

function assertProfileUntouched(f, profile, home) {
  assert.equal(readFileSync(profile.manifest, 'utf8'), profile.manifestText)
  assert.equal(readFileSync(profile.patch, 'utf8'), profile.patchText)
  assert.ok(!f.calls().some(line => / (plugin|--dump-config)\b/.test(line)), f.calls().join('\n'))
  assert.ok(!existsSync(f.supportProfileFor(home)), 'refusal must not create a stable plugin copy')
}

test('install resolves the enclosing app, keeps the user patch, and uses its own bundle patch', t => {
  const f = fixture(t)
  mkdirSync(f.profileDir, { recursive: true })
  const patch = '# unrelated profile override\n- id: fs-sandbox\n  config: {}\n'
  writeFileSync(join(f.profileDir, 'cordis.patch.yml'), patch)
  const result = f.runBundled(['--dsh', f.dsh, '--home', f.home, '--root', f.managed, '--profile', 'headless'])
  assert.equal(result.status, 0, result.stderr)
  assert.equal(readFileSync(join(f.profileDir, 'cordis.patch.yml'), 'utf8'), patch)
  const spec = dep(join(f.profileDir, 'package.json'))
  assert.ok(spec.startsWith(`file:${realpathSync(f.support)}/`), spec)
  assert.ok(existsSync(join(f.profileDir, 'node_modules/dsh-plugin-dshbar/src/index.js')))
  const helper = f.helperPath()
  assert.ok(helper && existsSync(helper))
  const installedPatch = readFileSync(join(f.profileDir, 'node_modules/dsh-plugin-dshbar/cordis.patch.yml'), 'utf8')
  assert.ok(installedPatch.includes('helper: ' + yamlQuote(helper)), installedPatch)
  assert.ok(!installedPatch.includes(f.app), 'the app path must not leak into the installed patch')
})

test('a downloaded helper is copied without quarantine, and a blocked one is explained', {
  skip: process.platform !== 'darwin' ? 'macOS only' : false,
}, t => {
  const f = fixture(t)
  const source = join(f.app, 'Contents/Helpers/dshbar-status-writer')
  execFileSync('xattr', ['-w', 'com.apple.quarantine', '00c1;676960f0;Safari;', source])
  const result = f.install()
  assert.equal(result.status, 0, result.stderr)
  assert.ok(!execFileSync('xattr', [f.helperPath()], { encoding: 'utf8' }).includes('com.apple.quarantine'))
  writeFileSync(source, '#!/bin/sh\nkill -9 $$\n')
  const blocked = f.install()
  assert.notEqual(blocked.status, 0)
  assert.match(blocked.stderr, /xattr -dr com\.apple\.quarantine/)
})

test('a failed add keeps or restores the previous working install', t => {
  const f = fixture(t)
  assert.equal(f.install().status, 0)
  const first = dep(join(f.profileDir, 'package.json'))
  const generations = () => readdirSync(f.supportProfile).filter(name => name.startsWith('HarnessPlugin.'))

  writeFileSync(join(f.state, 'fail-add'), 'before')
  let result = f.install()
  assert.notEqual(result.status, 0)
  assert.match(result.stderr, /still composed|Previous install restored/)
  assert.equal(dep(join(f.profileDir, 'package.json')), first)
  assert.deepEqual(generations(), [first.split('/').pop()])

  writeFileSync(join(f.state, 'fail-add'), 'after')
  result = f.install()
  assert.notEqual(result.status, 0)
  assert.match(result.stderr, /Previous install restored/)
  assert.equal(dep(join(f.profileDir, 'package.json')), first)
  assert.deepEqual(generations(), [first.split('/').pop()])
})

test('a failed upgrade keeps the previous helper paired with its plugin', t => {
  const f = fixture(t)
  assert.equal(f.install().status, 0)
  const first = dep(join(f.profileDir, 'package.json'))
  const firstHelper = f.helperPath()
  const firstBytes = readFileSync(firstHelper)
  const firstPatch = readFileSync(join(f.profileDir, 'node_modules/dsh-plugin-dshbar/cordis.patch.yml'), 'utf8')
  // The app ships a different helper; a failed upgrade must not leave it paired
  // with the restored old plugin.
  writeFileSync(join(f.app, 'Contents/Helpers/dshbar-status-writer'), '#!/bin/sh\nexit 9\n')
  chmodSync(join(f.app, 'Contents/Helpers/dshbar-status-writer'), 0o755)

  for (const mode of ['before', 'after']) {
    writeFileSync(join(f.state, 'fail-add'), mode)
    const result = f.install()
    assert.notEqual(result.status, 0, mode)
    assert.equal(dep(join(f.profileDir, 'package.json')), first, mode)
    assert.equal(f.helperPath(), firstHelper, mode)
    assert.deepEqual(readFileSync(firstHelper), firstBytes, mode)
    assert.equal(readFileSync(join(f.profileDir, 'node_modules/dsh-plugin-dshbar/cordis.patch.yml'), 'utf8'), firstPatch, mode)
  }
})

test('a failed composition check restores the previous working install', t => {
  const f = fixture(t)
  assert.equal(f.install().status, 0)
  const first = dep(join(f.profileDir, 'package.json'))
  rmSync(join(f.state, 'added'), { force: true })
  writeFileSync(join(f.state, 'dump-after-add'), '1')
  const result = f.install()
  assert.notEqual(result.status, 0)
  assert.match(result.stderr, /Previous install restored/)
  assert.equal(dep(join(f.profileDir, 'package.json')), first)
  assert.deepEqual(readdirSync(f.supportProfile).filter(name => name.startsWith('HarnessPlugin.')), [first.split('/').pop()])
})

test('a missing stable copy does not strand upgrade or uninstall', t => {
  const f = fixture(t)
  assert.equal(f.install().status, 0)
  const first = dep(join(f.profileDir, 'package.json'))
  rmSync(first.replace(/^file:/, ''), { recursive: true, force: true })
  let result = f.install()
  assert.equal(result.status, 0, result.stderr)
  const second = dep(join(f.profileDir, 'package.json'))
  assert.notEqual(second, first)
  assert.ok(existsSync(second.replace(/^file:/, '')))
  rmSync(f.supportProfile, { recursive: true, force: true })
  result = f.run(['--dsh', f.dsh, '--home', f.home, '--root', f.managed, '--profile', 'headless', '--uninstall'])
  assert.equal(result.status, 0, result.stderr)
  assert.equal(dep(join(f.profileDir, 'package.json')), undefined)
})

test('default managed root uses dshrs only', t => {
  const f = fixture(t)
  const absentDesktop = { DSHRS_HARNESS: '', DSHRS_DESKTOP_APP: join(f.root, 'missing-desktop.app') }
  const dshrsRoot = join(f.env.HOME, 'Library/Application Support/dshrs')
  mkdirSync(join(dshrsRoot, 'harness-home'), { recursive: true })
  const result = f.run(['--app', f.app, '--dsh', f.dsh, '--profile', 'headless'], { ...absentDesktop, XDG_DATA_HOME: '' })
  assert.equal(result.status, 0, result.stderr)
  assert.ok(existsSync(join(dshrsRoot, 'harness-home/profiles/headless/package.json')))

  // Only a legacy dshline-rust root exists: it is not used.
  const legacyOnly = fixture(t)
  const legacy = join(legacyOnly.env.HOME, 'Library/Application Support/dshline-rust')
  mkdirSync(join(legacy, 'harness-home'), { recursive: true })
  const legacyResult = legacyOnly.run(['--app', legacyOnly.app, '--dsh', legacyOnly.dsh, '--profile', 'headless'], {
    ...absentDesktop, DSHRS_DESKTOP_APP: join(legacyOnly.root, 'missing-desktop.app'), XDG_DATA_HOME: '',
  })
  assert.notEqual(legacyResult.status, 0)
  assert.match(legacyResult.stderr, /dshrs managed root not found/)
  assert.ok(!existsSync(join(legacy, 'harness-home/profiles/headless/package.json')))

  // XDG_DATA_HOME selects $XDG_DATA_HOME/dshrs.
  const xdg = fixture(t)
  const xdgData = join(xdg.root, 'xdg-data')
  const xdgDshrs = join(xdgData, 'dshrs')
  mkdirSync(join(xdgDshrs, 'harness-home'), { recursive: true })
  const xdgResult = xdg.run(['--app', xdg.app, '--dsh', xdg.dsh, '--profile', 'headless'], {
    ...absentDesktop, DSHRS_DESKTOP_APP: join(xdg.root, 'missing-desktop.app'), XDG_DATA_HOME: xdgData,
  })
  assert.equal(xdgResult.status, 0, xdgResult.stderr)
  assert.ok(existsSync(join(xdgDshrs, 'harness-home/profiles/headless/package.json')))

  // Neither root: fail with an actionable dshrs message.
  const missing = fixture(t)
  const absent = missing.run(['--app', missing.app, '--dsh', missing.dsh, '--profile', 'headless'], {
    ...absentDesktop, DSHRS_DESKTOP_APP: join(missing.root, 'missing-desktop.app'), XDG_DATA_HOME: '',
  })
  assert.notEqual(absent.status, 0)
  assert.match(absent.stderr, /dshrs managed root not found/)
})

test('a failed uninstall leaves the working install and stable copies', t => {
  const f = fixture(t)
  assert.equal(f.install().status, 0)
  const first = dep(join(f.profileDir, 'package.json'))
  writeFileSync(join(f.state, 'fail-remove'), '1')
  let result = f.run(['--dsh', f.dsh, '--home', f.home, '--root', f.managed, '--profile', 'headless', '--uninstall'])
  assert.notEqual(result.status, 0)
  assert.equal(dep(join(f.profileDir, 'package.json')), first)
  assert.ok(f.helperPath() && existsSync(f.helperPath()))
  result = f.run(['--dsh', f.dsh, '--home', f.home, '--root', f.managed, '--profile', 'headless', '--uninstall'])
  assert.equal(result.status, 0, result.stderr)
  assert.equal(dep(join(f.profileDir, 'package.json')), undefined)
})

test('repeated installs refresh the copy and remove older generations', t => {
  const f = fixture(t)
  assert.equal(f.install().status, 0)
  const first = dep(join(f.profileDir, 'package.json'))
  assert.equal(f.install().status, 0)
  const second = dep(join(f.profileDir, 'package.json'))
  assert.notEqual(second, first)
  assert.ok(existsSync(second.replace(/^file:/, '')))
  assert.ok(!existsSync(first.replace(/^file:/, '')))
  assert.deepEqual(readdirSync(f.supportProfile).filter(name => name.startsWith('HarnessPlugin.')), [second.split('/').pop()])
})

test('uninstall needs no app, removes stable copies, and is idempotent', t => {
  const f = fixture(t)
  assert.equal(f.install().status, 0)
  rmSync(f.app, { recursive: true, force: true })
  let result = f.run(['--dsh', f.dsh, '--home', f.home, '--root', f.managed, '--profile', 'headless', '--uninstall'])
  assert.equal(result.status, 0, result.stderr)
  assert.equal(dep(join(f.profileDir, 'package.json')), undefined)
  assert.ok(!existsSync(f.supportProfile))
  result = f.run(['--dsh', f.dsh, '--home', f.home, '--root', f.managed, '--profile', 'headless', '--uninstall'])
  assert.equal(result.status, 0, result.stderr)
  assert.match(result.stdout, /was not installed/)
})

test('argument and app validation stays explicit', t => {
  const f = fixture(t)
  assert.equal(f.run(['--help']).status, 0)
  const unknown = f.run(['--bogus'])
  assert.notEqual(unknown.status, 0)
  assert.match(unknown.stderr, /unknown argument/)
  const missingApp = f.run(['--app', join(f.root, 'missing.app'), '--dsh', f.dsh, '--home', f.home, '--root', f.managed])
  assert.notEqual(missingApp.status, 0)
  assert.match(missingApp.stderr, /not a DshBar\.app/)
  const missingDsh = f.run(['--app', f.app, '--dsh', join(f.root, 'missing-dsh'), '--home', f.home, '--root', f.managed])
  assert.notEqual(missingDsh.status, 0)
  assert.match(missingDsh.stderr, /Harness executable not found/)
  rmSync(join(f.app, 'Contents/Helpers/dshbar-status-writer'))
  const missingHelper = f.run(['--app', f.app, '--dsh', f.dsh, '--home', f.home, '--root', f.managed])
  assert.notEqual(missingHelper.status, 0)
  assert.match(missingHelper.stderr, /no executable status helper/)
})

test('Desktop app default selects its bundled dsh and ~/.dsh, and uninstalls there', t => {
  const f = fixture(t)
  const desktopApp = join(f.root, 'Desktop Apps', 'DeepSeek Harness.app')
  const desktopDsh = f.makeDesktopApp(desktopApp)
  mkdirSync(f.desktopHome, { recursive: true })
  const desktopEnv = { DSHRS_HARNESS: '', DSHRS_DESKTOP_APP: desktopApp }
  const result = f.run(['--app', f.app, '--profile', 'headless'], desktopEnv)
  assert.equal(result.status, 0, result.stderr)
  const manifest = join(f.desktopHome, 'profiles/headless/package.json')
  assert.ok(dep(manifest).startsWith(`file:${realpathSync(f.support)}/`))
  assert.ok(f.calls().some(line => line.startsWith(desktopDsh + ' ')), f.calls().join('\n'))
  assert.ok(!f.calls().some(line => line.startsWith(f.dsh + ' ')), 'the managed fake dsh must not be used')
  const helper = f.helperPathFor(f.desktopHome)
  assert.ok(helper && existsSync(helper))
  const installedPatch = readFileSync(join(f.desktopHome, 'profiles/headless/node_modules/dsh-plugin-dshbar/cordis.patch.yml'), 'utf8')
  assert.ok(installedPatch.includes('helper: ' + yamlQuote(helper)), installedPatch)

  const desktopSupportProfile = f.supportProfileFor(f.desktopHome)
  const uninstall = f.run(['--profile', 'headless', '--uninstall'], desktopEnv)
  assert.equal(uninstall.status, 0, uninstall.stderr)
  assert.equal(dep(manifest), undefined)
  assert.ok(!existsSync(desktopSupportProfile))
  assert.match(uninstall.stdout, /Removed dsh-plugin-dshbar/)
})

test('DSH_HOME overrides the Desktop home and explicit --home still wins', t => {
  const f = fixture(t)
  const desktopApp = join(f.root, 'Desktop Apps', 'DeepSeek Harness.app')
  const desktopDsh = f.makeDesktopApp(desktopApp)
  const dshHome = join(f.root, 'custom-dsh-home')
  mkdirSync(dshHome, { recursive: true })
  const env = { DSHRS_HARNESS: '', DSHRS_DESKTOP_APP: desktopApp, DSH_HOME: dshHome }
  let result = f.run(['--app', f.app, '--profile', 'headless'], env)
  assert.equal(result.status, 0, result.stderr)
  const manifest = join(dshHome, 'profiles/headless/package.json')
  assert.ok(existsSync(manifest))
  assert.ok(f.calls().some(line => line.startsWith(desktopDsh + ' ')))

  const explicitHome = join(f.root, 'explicit-dsh-home')
  mkdirSync(explicitHome, { recursive: true })
  result = f.run(['--app', f.app, '--dsh', f.dsh, '--home', explicitHome, '--profile', 'headless'], env)
  assert.equal(result.status, 0, result.stderr)
  const explicitManifest = join(explicitHome, 'profiles/headless/package.json')
  assert.ok(dep(explicitManifest).startsWith(`file:${realpathSync(f.support)}/`))
  assert.ok(f.helperPathFor(explicitHome))
  assert.ok(f.calls().some(line => line.startsWith(f.dsh + ' ')), 'explicit --dsh must win over the Desktop app')
})

test('DSHRS_HARNESS=managed uses the managed runtime even with the Desktop app installed', t => {
  const f = fixture(t)
  const desktopApp = join(f.userHome, 'Applications/DeepSeek Harness.app')
  const desktopDsh = f.makeDesktopApp(desktopApp)
  mkdirSync(f.desktopHome, { recursive: true })
  const managedRoot = join(f.userHome, 'Library/Application Support/dshrs')
  const managedHome = join(managedRoot, 'harness-home')
  const runtimeDsh = join(managedRoot, 'runtimes/harness-0.3.0-rc.4/node_modules/.bin/dsh')
  mkdirSync(managedHome, { recursive: true })
  mkdirSync(dirname(runtimeDsh), { recursive: true })
  mkdirSync(join(managedRoot, 'state'), { recursive: true })
  copyFileSync(f.dsh, runtimeDsh)
  chmodSync(runtimeDsh, 0o755)
  writeFileSync(join(managedRoot, 'state/selection.json'), '{"active":"0.3.0-rc.4"}\n')

  const result = f.run(['--app', f.app, '--profile', 'headless'], {
    DSHRS_HARNESS: 'managed', DSHRS_DESKTOP_APP: desktopApp,
  })
  assert.equal(result.status, 0, result.stderr)
  assert.ok(existsSync(join(managedHome, 'profiles/headless/package.json')))
  assert.ok(!existsSync(join(f.desktopHome, 'profiles/headless/package.json')))
  assert.ok(f.calls().some(line => line.startsWith(runtimeDsh + ' ')))
  assert.ok(!f.calls().some(line => line.startsWith(desktopDsh + ' ')))
})

test('explicit --root selects the managed layout over a present Desktop app', t => {
  const f = fixture(t)
  const desktopApp = join(f.root, 'Desktop Apps', 'DeepSeek Harness.app')
  const desktopDsh = f.makeDesktopApp(desktopApp)
  mkdirSync(f.desktopHome, { recursive: true })
  const managedHome = join(f.managed, 'harness-home')
  const runtimeDsh = join(f.managed, 'runtimes/harness-0.3.0-rc.4/node_modules/.bin/dsh')
  mkdirSync(managedHome, { recursive: true })
  mkdirSync(dirname(runtimeDsh), { recursive: true })
  mkdirSync(join(f.managed, 'state'), { recursive: true })
  copyFileSync(f.dsh, runtimeDsh)
  chmodSync(runtimeDsh, 0o755)
  writeFileSync(join(f.managed, 'state/selection.json'), '{"active":"0.3.0-rc.4"}\n')

  const result = f.run(['--app', f.app, '--root', f.managed, '--profile', 'headless'], {
    DSHRS_HARNESS: '', DSHRS_DESKTOP_APP: desktopApp,
  })
  assert.equal(result.status, 0, result.stderr)
  assert.ok(existsSync(join(managedHome, 'profiles/headless/package.json')))
  assert.ok(!existsSync(join(f.desktopHome, 'profiles/headless/package.json')))
  assert.ok(f.calls().some(line => line.startsWith(runtimeDsh + ' ')))
  assert.ok(!f.calls().some(line => line.startsWith(desktopDsh + ' ')))
})

test('DSHRS_HARNESS=desktop requires the Desktop app and rejects unknown values', t => {
  const f = fixture(t)
  const missing = f.run(['--app', f.app, '--profile', 'headless'], {
    DSHRS_HARNESS: 'desktop', DSHRS_DESKTOP_APP: join(f.root, 'missing-desktop.app'),
  })
  assert.notEqual(missing.status, 0)
  assert.match(missing.stderr, /DeepSeek Harness Desktop was not found/)
  const invalid = f.run(['--app', f.app, '--profile', 'headless'], {
    DSHRS_HARNESS: 'sometimes', DSHRS_DESKTOP_APP: '',
  })
  assert.notEqual(invalid.status, 0)
  assert.match(invalid.stderr, /DSHRS_HARNESS must be auto, desktop or managed/)
})

test('stale managed selection fails early with remediation and leaves the profile untouched', t => {
  const f = fixture(t)
  const managed = setupManagedRoot(f, { active: '0.2.2-rc.5', versions: ['0.2.2-rc.5'] })
  const profile = seedProfile(managed.home)
  const result = f.run(['--app', f.app, '--profile', 'headless'], {
    DSHRS_HARNESS: 'managed', DSHRS_DESKTOP_APP: join(f.root, 'missing-desktop.app'), XDG_DATA_HOME: '',
  })
  assert.notEqual(result.status, 0)
  assert.match(result.stderr, /selected managed Harness runtime 0\.2\.2-rc\.5/)
  assert.match(result.stderr, /0\.3\.0-rc\.4/)
  assert.match(result.stderr, /DeepSeek Harness Desktop runtime and ~\/\.dsh/)
  assert.match(result.stderr, /DSHRS_HARNESS=managed dshrs setup/)
  assertProfileUntouched(f, profile, managed.home)
})

test('missing managed selection with only an incompatible runtime fails before mutating the profile', t => {
  const f = fixture(t)
  const managed = setupManagedRoot(f, { versions: ['0.2.2-rc.5'], selection: false })
  const profile = seedProfile(managed.home)
  const result = f.run(['--app', f.app, '--profile', 'headless'], {
    DSHRS_HARNESS: '', DSHRS_DESKTOP_APP: join(f.root, 'missing-desktop.app'), XDG_DATA_HOME: '',
  })
  assert.notEqual(result.status, 0)
  assert.match(result.stderr, /no compatible managed Harness runtime/)
  assert.match(result.stderr, /0\.2\.2-rc\.5/)
  assert.match(result.stderr, /0\.3\.0-rc\.4/)
  assert.match(result.stderr, /DSHRS_HARNESS=managed dshrs setup/)
  assertProfileUntouched(f, profile, managed.home)
})

test('selected managed runtime that is not installed fails without mutating the profile', t => {
  const f = fixture(t)
  const managed = setupManagedRoot(f, { active: '0.3.0-rc.4', versions: ['0.2.2-rc.5'] })
  const profile = seedProfile(managed.home)
  const result = f.run(['--app', f.app, '--profile', 'headless'], {
    DSHRS_HARNESS: '', DSHRS_DESKTOP_APP: join(f.root, 'missing-desktop.app'), XDG_DATA_HOME: '',
  })
  assert.notEqual(result.status, 0)
  assert.match(result.stderr, /managed Harness runtime 0\.3\.0-rc\.4 selected/)
  assert.match(result.stderr, /is not installed at/)
  assert.match(result.stderr, /DSHRS_HARNESS=managed dshrs setup/)
  assertProfileUntouched(f, profile, managed.home)
})

test('incompatible active selection falls back to a compatible installed managed runtime', t => {
  const f = fixture(t)
  const managed = setupManagedRoot(f, {
    active: '0.2.2-rc.5', versions: ['0.2.2-rc.5', '0.3.0-rc.4'],
  })
  const result = f.run(['--app', f.app, '--profile', 'headless'], {
    DSHRS_HARNESS: '', DSHRS_DESKTOP_APP: join(f.root, 'missing-desktop.app'), XDG_DATA_HOME: '',
  })
  assert.equal(result.status, 0, result.stderr)
  const manifest = join(managed.home, 'profiles/headless/package.json')
  assert.ok(dep(manifest).startsWith(`file:${realpathSync(f.support)}/`))
  assert.ok(f.calls().some(line => line.startsWith(managed.dshs['0.3.0-rc.4'] + ' plugin ')))
  assert.ok(!f.calls().some(line => line.startsWith(managed.dshs['0.2.2-rc.5'] + ' plugin ')))
})

test('every version in engines.dsh is accepted and near misses are refused', t => {
  const manifest = JSON.parse(readFileSync(join(here, '../package.json'), 'utf8'))
  const supported = manifest.engines.dsh.split(' || ')
  assert.ok(supported.every(version => /^\d+\.\d+\.\d+(-[a-z]+\.\d+)?$/.test(version)))
  for (const version of supported) {
    const f = fixture(t)
    f.setDshVersion(f.dsh, version)
    const result = f.install()
    assert.equal(result.status, 0, result.stderr)
  }
  for (const version of ['0.3.0', '0.3.0-rc.3', '0.3.0-rc.50', '0.3.0-rc', '||', '*', '0.4.0-alpha.2']) {
    const f = fixture(t)
    f.setDshVersion(f.dsh, version)
    const result = f.install()
    assert.notEqual(result.status, 0, version)
    assert.match(result.stderr, /refusing to modify the profile/)
  }
})

test('missing or malformed managed selection falls back to the sole compatible runtime', t => {
  for (const scenario of [{ selection: false }, { selection: true }, { selection: true, selectionText: '{not json\n' }]) {
    const f = fixture(t)
    const managed = setupManagedRoot(f, { versions: ['0.3.0-rc.4'], ...scenario })
    const result = f.run(['--app', f.app, '--profile', 'headless'], {
      DSHRS_HARNESS: '', DSHRS_DESKTOP_APP: join(f.root, 'missing-desktop.app'), XDG_DATA_HOME: '',
    })
    assert.equal(result.status, 0, result.stderr)
    const manifest = join(managed.home, 'profiles/headless/package.json')
    assert.ok(dep(manifest).startsWith(`file:${realpathSync(f.support)}/`))
    assert.ok(f.calls().some(line => line.startsWith(managed.dshs['0.3.0-rc.4'] + ' plugin ')))
  }
})

test('explicit --dsh is validated before the profile is changed', t => {
  const f = fixture(t)
  const staleDsh = join(f.root, 'stale-dsh')
  copyFileSync(f.dsh, staleDsh)
  chmodSync(staleDsh, 0o755)
  f.setDshVersion(staleDsh, '0.2.2-rc.5')
  const profile = seedProfile(f.home)
  const result = f.run(['--app', f.app, '--dsh', staleDsh, '--home', f.home, '--root', f.managed, '--profile', 'headless'])
  assert.notEqual(result.status, 0)
  assert.ok(result.stderr.includes(staleDsh), result.stderr)
  assert.match(result.stderr, /0\.2\.2-rc\.5/)
  assert.match(result.stderr, /0\.3\.0-rc\.4/)
  assert.match(result.stderr, /DSHRS_HARNESS=managed dshrs setup/)
  assertProfileUntouched(f, profile, f.home)
})

test('explicit --dsh with an unreadable version is refused before the profile is changed', t => {
  for (const mode of ['fail', 'empty']) {
    const f = fixture(t)
    const probeDsh = join(f.root, 'unreadable-dsh')
    copyFileSync(f.dsh, probeDsh)
    chmodSync(probeDsh, 0o755)
    if (mode === 'fail') {
      writeFileSync(`${probeDsh}.version-fail`, '1')
    } else {
      writeFileSync(`${probeDsh}.version`, '\n')
    }
    const profile = seedProfile(f.home)
    const result = f.run(['--app', f.app, '--dsh', probeDsh, '--home', f.home, '--root', f.managed, '--profile', 'headless'])
    assert.notEqual(result.status, 0)
    assert.match(result.stderr, mode === 'fail' ? /--version failed/ : /--version printed no version/)
    assert.match(result.stderr, /0\.3\.0-rc\.4/)
    assert.match(result.stderr, /DSHRS_HARNESS=managed dshrs setup/)
    assertProfileUntouched(f, profile, f.home)
  }
})

test('managed roots accept every supported version', t => {
  const env = f => ({ DSHRS_HARNESS: '', DSHRS_DESKTOP_APP: join(f.root, 'missing-desktop.app'), XDG_DATA_HOME: '' })
  const cases = [
    { active: '0.3.0-rc.5', versions: ['0.3.0-rc.4', '0.3.0-rc.5'], used: '0.3.0-rc.5' },
    { active: '0.2.2-rc.5', versions: ['0.2.2-rc.5', '0.4.0-alpha.1'], used: '0.4.0-alpha.1' },
  ]
  for (const { used, ...setup } of cases) {
    const f = fixture(t)
    const managed = setupManagedRoot(f, setup)
    const result = f.run(['--app', f.app, '--profile', 'headless'], env(f))
    assert.equal(result.status, 0, result.stderr)
    assert.ok(f.calls().some(line => line.startsWith(managed.dshs[used] + ' plugin ')))
  }
  const f = fixture(t)
  setupManagedRoot(f, { active: '0.2.2-rc.5', versions: ['0.2.2-rc.5', '0.3.0-rc.4', '0.3.0-rc.5'] })
  const refused = f.run(['--app', f.app, '--profile', 'headless'], env(f))
  assert.notEqual(refused.status, 0)
  assert.match(refused.stderr, /selected managed runtime 0\.2\.2-rc\.5 is missing or not supported/)
  assert.match(refused.stderr, /multiple compatible/)
})

test('multiple compatible managed runtimes are refused before mutating the profile', t => {
  const f = fixture(t)
  const managed = setupManagedRoot(f, {
    active: '0.2.2-rc.5', versions: ['0.2.2-rc.5', '0.3.0-rc.4'],
  })
  const secondCompatible = join(managed.root, 'runtimes/harness-extra/node_modules/.bin/dsh')
  mkdirSync(dirname(secondCompatible), { recursive: true })
  copyFileSync(f.dsh, secondCompatible)
  chmodSync(secondCompatible, 0o755)
  f.setDshVersion(secondCompatible, '0.3.0-rc.4')
  const profile = seedProfile(managed.home)
  const result = f.run(['--app', f.app, '--profile', 'headless'], {
    DSHRS_HARNESS: '', DSHRS_DESKTOP_APP: join(f.root, 'missing-desktop.app'), XDG_DATA_HOME: '',
  })
  assert.notEqual(result.status, 0)
  assert.match(result.stderr, /multiple compatible managed Harness runtimes/)
  assert.ok(result.stderr.includes(managed.dshs['0.3.0-rc.4']))
  assert.ok(result.stderr.includes(secondCompatible))
  assert.match(result.stderr, /DSHRS_HARNESS=managed dshrs setup/)
  assertProfileUntouched(f, profile, managed.home)
})

test('uninstall does not require a compatible runtime version', t => {
  const f = fixture(t)
  assert.equal(f.install().status, 0)
  const staleDsh = join(f.root, 'stale-dsh')
  copyFileSync(f.dsh, staleDsh)
  chmodSync(staleDsh, 0o755)
  f.setDshVersion(staleDsh, '0.2.2-rc.5')
  const result = f.run(['--dsh', staleDsh, '--home', f.home, '--root', f.managed, '--profile', 'headless', '--uninstall'])
  assert.equal(result.status, 0, result.stderr)
  assert.equal(dep(join(f.profileDir, 'package.json')), undefined)
})

test('Desktop default ignores a stale managed selection and never installs into the managed home', t => {
  const f = fixture(t)
  const desktopApp = join(f.root, 'Desktop Apps', 'DeepSeek Harness.app')
  const desktopDsh = f.makeDesktopApp(desktopApp)
  mkdirSync(f.desktopHome, { recursive: true })
  const managed = setupManagedRoot(f, { active: '0.2.2-rc.5', versions: ['0.2.2-rc.5'] })
  const profile = seedProfile(managed.home)
  const result = f.run(['--app', f.app, '--profile', 'headless'], {
    DSHRS_HARNESS: '', DSHRS_DESKTOP_APP: desktopApp, XDG_DATA_HOME: '',
  })
  assert.equal(result.status, 0, result.stderr)
  const desktopManifest = join(f.desktopHome, 'profiles/headless/package.json')
  assert.ok(dep(desktopManifest).startsWith(`file:${realpathSync(f.support)}/`))
  assert.ok(f.calls().some(line => line.startsWith(desktopDsh + ' ')))
  assert.ok(!f.calls().some(line => line.startsWith(managed.dshs['0.2.2-rc.5'] + ' ')))
  assert.equal(readFileSync(profile.manifest, 'utf8'), profile.manifestText)
  assert.equal(readFileSync(profile.patch, 'utf8'), profile.patchText)
  assert.ok(!existsSync(join(profile.dir, 'node_modules/dsh-plugin-dshbar')))
})

test('Desktop default installs into the desktop profile, and into sdk only when it exists', t => {
  for (const withSdk of [false, true]) {
    const f = fixture(t)
    const desktopApp = join(f.root, 'Desktop Apps', 'DeepSeek Harness.app')
    f.makeDesktopApp(desktopApp)
    const manifests = {}
    for (const name of withSdk ? ['desktop', 'sdk'] : ['desktop']) {
      manifests[name] = join(f.desktopHome, 'profiles', name, 'package.json')
      mkdirSync(dirname(manifests[name]), { recursive: true })
      writeFileSync(manifests[name], '{"dependencies":{},"dsh":{"profile":{"bundles":[]}}}\n')
    }
    const env = { DSHRS_HARNESS: '', DSHRS_DESKTOP_APP: desktopApp, XDG_DATA_HOME: '' }
    for (let round = 0; round < 2; round++) {
      const result = f.run(['--app', f.app], env)
      assert.equal(result.status, 0, result.stderr)
      assert.match(result.stdout, /composed in profile desktop/)
      for (const manifest of Object.values(manifests)) assert.match(dep(manifest), /^file:/)
    }
    assert.equal(existsSync(join(f.desktopHome, 'profiles/sdk')), withSdk)
    const removed = f.run(['--uninstall'], env)
    assert.equal(removed.status, 0, removed.stderr)
    for (const manifest of Object.values(manifests)) assert.equal(dep(manifest), undefined)
  }
})

test('Desktop without its own profile keeps the sdk default and says how to add the app', t => {
  const f = fixture(t)
  const desktopApp = join(f.root, 'Desktop Apps', 'DeepSeek Harness.app')
  f.makeDesktopApp(desktopApp)
  mkdirSync(f.desktopHome, { recursive: true })
  const env = { DSHRS_HARNESS: '', DSHRS_DESKTOP_APP: desktopApp, XDG_DATA_HOME: '' }
  const result = f.run(['--app', f.app], env)
  assert.equal(result.status, 0, result.stderr)
  assert.match(dep(join(f.desktopHome, 'profiles/sdk/package.json')), /^file:/)
  assert.match(result.stdout, /open it once, quit it/)
  const explicit = f.run(['--app', f.app, '--profile', 'desktop'], env)
  assert.notEqual(explicit.status, 0)
  assert.match(explicit.stderr, /open the app once/)
})

test('an incompatible Desktop runtime fails instead of installing into the managed home', t => {
  const f = fixture(t)
  const desktopApp = join(f.root, 'Desktop Apps', 'DeepSeek Harness.app')
  const desktopDsh = f.makeDesktopApp(desktopApp)
  f.setDshVersion(desktopDsh, '0.2.2-rc.5')
  mkdirSync(f.desktopHome, { recursive: true })
  const desktopProfile = seedProfile(f.desktopHome)
  const managed = setupManagedRoot(f, { active: '0.3.0-rc.4', versions: ['0.3.0-rc.4'] })
  const result = f.run(['--app', f.app, '--profile', 'headless'], {
    DSHRS_HARNESS: '', DSHRS_DESKTOP_APP: desktopApp, XDG_DATA_HOME: '',
  })
  assert.notEqual(result.status, 0)
  assert.ok(result.stderr.includes(desktopDsh), result.stderr)
  assert.match(result.stderr, /0\.2\.2-rc\.5/)
  assert.match(result.stderr, /0\.3\.0-rc\.4/)
  assert.match(result.stderr, /DSHRS_HARNESS=managed dshrs setup/)
  assert.equal(readFileSync(desktopProfile.manifest, 'utf8'), desktopProfile.manifestText)
  assert.equal(readFileSync(desktopProfile.patch, 'utf8'), desktopProfile.patchText)
  assert.ok(!existsSync(join(managed.home, 'profiles/headless')))
  assert.ok(!f.calls().some(line => / (plugin|--dump-config)\b/.test(line)), f.calls().join('\n'))
})

test('Desktop app in ~/Applications is discovered without an override', {
  skip: existsSync('/Applications/DeepSeek Harness.app') ? 'a system Desktop app takes precedence' : false,
}, t => {
  const f = fixture(t)
  const desktopApp = join(f.userHome, 'Applications/DeepSeek Harness.app')
  const desktopDsh = f.makeDesktopApp(desktopApp)
  mkdirSync(f.desktopHome, { recursive: true })
  const result = f.run(['--app', f.app, '--profile', 'headless'], { DSHRS_HARNESS: '', DSHRS_DESKTOP_APP: '' })
  assert.equal(result.status, 0, result.stderr)
  assert.ok(existsSync(join(f.desktopHome, 'profiles/headless/package.json')))
  assert.ok(f.calls().some(line => line.startsWith(desktopDsh + ' ')))
})
