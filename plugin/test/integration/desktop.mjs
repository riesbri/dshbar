// Keyless lifecycle check through the Desktop profile's real host process
// (`apps/desktop-host` from the matching upstream deepseek-harness tag) and its
// bundled Web UI (headless Chrome over the Chrome DevTools Protocol).
//
//   DSH_PREFIX=<npm prefix with @deepseek-ai/dsh and @deepseek-ai/dsh-llm-mock-server>
//   DSH_DESKTOP_SOURCE=<deepseek-harness checkout at the matching dsh tag, e.g. dsh-v0.3.0-rc.5>
//   WORK=<empty scratch directory>  node test/integration/desktop.mjs [scenario...]
//
// Desktop is the Electron shell around the shared Web application; Electron runs
// the private `@deepseek-ai/dsh-desktop-host` Node process, which boots the
// reserved `desktop` profile through the shared profile runner. The npm CLI
// refuses `--profile desktop`, so this harness runs that real Desktop Host entry
// from the matching upstream tag against the npm-installed Harness packages,
// loads the plugin through an isolated `profiles/desktop` profile, and drives
// the authenticated Web UI exactly as the Electron shell does.
// Everything runs in an isolated DSH_HOME and status directory with no API key.
// Chrome needs `ws` from the Harness prefix and is launched headless; all child
// processes are killed on exit.

import assert from 'node:assert/strict'
import { spawn, spawnSync } from 'node:child_process'
import { cpSync, existsSync, mkdirSync, readFileSync, readdirSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'node:fs'
import { createRequire, stripTypeScriptTypes } from 'node:module'
import net from 'node:net'
import { basename, dirname, join, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { dismissPreviewNotice } from './preview-notice.mjs'
import { startDelayedSseProxy } from './sse-delay.mjs'

const here = dirname(fileURLToPath(import.meta.url))
const pluginDir = resolve(join(here, '../..'))
const helper = realpathSync(join(here, '../../../.build/debug/dshbar-status-writer'))
const prefix = process.env.DSH_PREFIX
const desktopSource = process.env.DSH_DESKTOP_SOURCE
const work = process.env.WORK
assert.ok(prefix && desktopSource && work, 'set DSH_PREFIX, DSH_DESKTOP_SOURCE and WORK')
assert.ok(existsSync(helper), 'build the helper first: swift build --product dshbar-status-writer')
const require = createRequire(join(prefix, 'package.json'))
const WebSocket = require('ws')
const { startMockLlmServer } = await import(pathToFileURL(require.resolve('@deepseek-ai/dsh-llm-mock-server')))
const dshVersion = JSON.parse(readFileSync(join(prefix, 'node_modules/@deepseek-ai/dsh/package.json'), 'utf8')).version
const sourceVersion = JSON.parse(readFileSync(join(desktopSource, 'apps/desktop/package.json'), 'utf8')).version
assert.equal(sourceVersion, dshVersion, `DSH_DESKTOP_SOURCE is ${sourceVersion}, DSH_PREFIX has @deepseek-ai/dsh ${dshVersion}; use the matching upstream tag`)
const supported = JSON.parse(readFileSync(join(pluginDir, 'package.json'), 'utf8')).engines.dsh.split(' || ')
assert.ok(supported.includes(dshVersion), `DSH_PREFIX has @deepseek-ai/dsh ${dshVersion}; supported: ${supported.join(', ')}`)
assert.ok(existsSync(join(desktopSource, 'apps/desktop-host/src/index.ts')), 'DSH_DESKTOP_SOURCE lacks apps/desktop-host/src/index.ts')
const CHROME = process.env.DSHBAR_CHROME ?? '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
assert.ok(existsSync(CHROME), `Chrome not found at ${CHROME}; set DSHBAR_CHROME`)

const LONG_TEXT = 'DshBar keyless status check. '.repeat(12)
const escalate = JSON.stringify({ command: 'echo dshbar', description: 'status check', sandbox_permissions: 'danger-full-access', justification: 'keyless approval check' })
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms))

// Build a runtime tree once per invocation: npm-installed Harness packages plus the
// matching tag's Desktop Host source. Node 26 strips erasable TypeScript on import;
// 0.3 uses two parameter properties, rewritten here to fields so
// the same upstream source runs without a build step.
const runtimeDir = join(work, 'desktop-runtime')
function prepareDesktopRuntime() {
  rmSync(runtimeDir, { recursive: true, force: true })
  const modules = join(runtimeDir, 'node_modules')
  mkdirSync(join(modules, '@deepseek-ai'), { recursive: true })
  for (const entry of readdirSync(join(prefix, 'node_modules'))) {
    if (entry === '@deepseek-ai') continue
    symlinkSync(join(prefix, 'node_modules', entry), join(modules, entry))
  }
  for (const entry of readdirSync(join(prefix, 'node_modules/@deepseek-ai'))) {
    symlinkSync(join(prefix, 'node_modules/@deepseek-ai', entry), join(modules, '@deepseek-ai', entry))
  }
  const hostDir = join(runtimeDir, 'host')
  cpSync(join(desktopSource, 'apps/desktop-host/src'), hostDir, { recursive: true })
  const shared = join(hostDir, 'shared-texture.ts')
  const sharedOld = '  constructor(ctx: Context, private readonly loadHop: (path: string | undefined) => SharedTextureHopAddon) {\n    super(ctx)'
  const sharedNew = '  loadHop: (path: string | undefined) => SharedTextureHopAddon\n\n  constructor(ctx: Context, loadHop: (path: string | undefined) => SharedTextureHopAddon) {\n    super(ctx)\n    this.loadHop = loadHop'
  let text = readFileSync(shared, 'utf8')
  assert.ok(text.includes(sharedOld), 'shared-texture.ts parameter-property shape changed')
  writeFileSync(shared, text.replace(sharedOld, sharedNew))
  const auth = join(hostDir, 'authentication.ts')
  const authOld = "  constructor(readonly kind: 'shutdown' | 'disconnected') {\n    super(kind === 'shutdown'"
  const authNew = "  kind: 'shutdown' | 'disconnected'\n\n  constructor(kind: 'shutdown' | 'disconnected') {\n    super(kind === 'shutdown'"
  text = readFileSync(auth, 'utf8')
  assert.ok(text.includes(authOld), 'authentication.ts parameter-property shape changed')
  text = text.replace(authOld, authNew)
  text = text.replace("    this.name = 'DesktopAuthenticationEnd'\n  }", "    this.kind = kind\n    this.name = 'DesktopAuthenticationEnd'\n  }")
  writeFileSync(auth, text)
  // Compile the matching tag source when the prefix does not provide the
  // published desktop-authentication package.
  const pkgDir = join(modules, '@deepseek-ai', 'dsh-host-authentication-desktop')
  if (!existsSync(pkgDir)) {
    const source = join(desktopSource, 'packages/host/authentication-desktop/src/index.ts')
    assert.ok(existsSync(source), 'DSH_DESKTOP_SOURCE lacks packages/host/authentication-desktop/src/index.ts and DSH_PREFIX lacks @deepseek-ai/dsh-host-authentication-desktop')
    mkdirSync(join(pkgDir, 'lib'), { recursive: true })
    writeFileSync(join(pkgDir, 'lib/index.js'), stripTypeScriptTypes(readFileSync(source, 'utf8')))
    const manifest = JSON.parse(readFileSync(join(desktopSource, 'packages/host/authentication-desktop/package.json'), 'utf8'))
    manifest.main = 'lib/index.js'
    manifest.exports = { '.': './lib/index.js' }
    writeFileSync(join(pkgDir, 'package.json'), JSON.stringify(manifest, null, 2))
  }
}
prepareDesktopRuntime()

// The npm CLI refuses the desktop profile. The app's bundled `dsh` is the same CLI with
// `manageDesktopProfile` set (upstream apps/desktop-host/src/cli.ts).
const desktopDsh = join(runtimeDir, 'dsh')
writeFileSync(join(runtimeDir, 'dsh.mjs'), "import { runCli } from '@deepseek-ai/dsh/lib/bin.js'\nawait runCli({ manageDesktopProfile: true })\n")
writeFileSync(desktopDsh, `#!/bin/sh\nexec '${process.execPath}' '${join(runtimeDir, 'dsh.mjs')}' "$@"\n`, { mode: 0o755 })

/** Seed a fresh Desktop profile as the app does, then run the shipped installer on it. */
function prepareDesktopProfile(name, home) {
  const profileDir = join(home, 'profiles/desktop')
  mkdirSync(profileDir, { recursive: true })
  const manifestPath = join(profileDir, 'package.json')
  writeFileSync(manifestPath, JSON.stringify({
    name: 'dsh-profile-desktop', private: true, dependencies: {},
    dsh: { profile: { bundles: ['@deepseek-ai/dsh-base', '@deepseek-ai/dsh-web-app'] } },
  }, null, 2) + '\n')
  writeFileSync(join(profileDir, 'pnpm-workspace.yaml'), 'packages:\n  - .\n\nnodeLinker: hoisted\nautoInstallPeers: false\n')
  writeFileSync(join(profileDir, 'cordis.patch.yml'), '[]\n')
  writeFileSync(join(profileDir, 'cordis.yml'), '[]\n')

  const app = join(work, 'DshBar.app')
  mkdirSync(join(app, 'Contents/Resources'), { recursive: true })
  mkdirSync(join(app, 'Contents/Helpers'), { recursive: true })
  cpSync(pluginDir, join(app, 'Contents/Resources/harness-plugin'), { recursive: true, filter: source => !source.includes('/node_modules') })
  cpSync(helper, join(app, 'Contents/Helpers/dshbar-status-writer'))
  const installed = spawnSync(join(pluginDir, '../scripts/install-harness-plugin.sh'), [
    '--app', app, '--dsh', desktopDsh, '--home', home, '--profile', 'desktop',
  ], {
    encoding: 'utf8',
    // An unset app path keeps a Desktop app running on this Mac out of the test.
    env: { ...process.env, DSHBAR_SUPPORT_DIR: join(work, `${name}-support`), DSHRS_DESKTOP_APP: join(work, 'no-app') },
  })
  assert.equal(installed.status, 0, `${installed.stdout}\n${installed.stderr}`)
  assert.ok(JSON.parse(readFileSync(manifestPath, 'utf8')).dsh.profile.bundles.includes('dsh-plugin-dshbar'))
  // macOS scans a freshly copied binary on its first run, which would delay the first record.
  const spec = JSON.parse(readFileSync(manifestPath, 'utf8')).dependencies['dsh-plugin-dshbar']
  spawnSync(join(spec.replace(/^file:/, ''), 'Helpers/dshbar-status-writer'), ['identity', String(process.pid)])
  return profileDir
}

/** Observe every published revision of every record until the host exits. */
function observe(statusDir) {
  const seen = new Map()
  const capture = () => {
    let names = []
    try { names = readdirSync(statusDir) } catch { return }
    for (const name of names) {
      if (name.startsWith('.') || !name.endsWith('.json')) continue
      try {
        const record = JSON.parse(readFileSync(join(statusDir, name), 'utf8'))
        const list = seen.get(name) ?? []
        if (list.at(-1)?.revision !== record.revision) list.push(record)
        seen.set(name, list)
      } catch { /* replaced mid-read */ }
    }
  }
  const timer = setInterval(capture, 2)
  return { seen, capture, stop: () => clearInterval(timer) }
}

const states = list => list.map(x => x.state).filter((s, i, a) => s !== a[i - 1])
const live = dir => (existsSync(dir) ? readdirSync(dir).filter(n => !n.startsWith('.') && n.endsWith('.json')) : [])

function writerStats(stderr) {
  return [...stderr.matchAll(/dshbar-status: (\{[^}]*\})/g)].map(m => JSON.parse(m[1])).at(-1)
}

async function waitFor(fn, timeout, label) {
  const deadline = Date.now() + timeout
  let lastError
  while (Date.now() < deadline) {
    try {
      const value = await fn()
      if (value) return value
    } catch (error) { lastError = error }
    await sleep(50)
  }
  throw new Error(`timeout waiting for ${label}${lastError ? `: ${lastError.message}` : ''}`)
}

async function freePort() {
  return new Promise((resolve, reject) => {
    const server = net.createServer()
    server.once('error', reject)
    server.listen(0, '127.0.0.1', () => {
      const { port } = server.address()
      server.close(() => resolve(port))
    })
  })
}

class CDP {
  constructor(url) {
    this.ws = new WebSocket(url)
    this.nextId = 0
    this.pending = new Map()
    this.closed = false
    this.ready = new Promise((resolve, reject) => {
      this.ws.once('open', resolve)
      this.ws.once('error', reject)
    })
    this.ws.on('message', (data) => {
      let message
      try { message = JSON.parse(data) } catch { return }
      if (message.id === undefined || !this.pending.has(message.id)) return
      const { resolve, reject, timer } = this.pending.get(message.id)
      this.pending.delete(message.id)
      clearTimeout(timer)
      if (message.error) reject(new Error(`CDP ${JSON.stringify(message.error)}`))
      else resolve(message.result)
    })
    this.ws.on('close', () => {
      this.closed = true
      for (const { reject, timer } of this.pending.values()) {
        clearTimeout(timer)
        reject(new Error('CDP socket closed'))
      }
      this.pending.clear()
    })
  }
  async send(method, params = {}) {
    await this.ready
    if (this.closed) throw new Error(`CDP closed before ${method}`)
    const id = ++this.nextId
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        if (this.pending.delete(id)) reject(new Error(`CDP timeout: ${method}`))
      }, 10000)
      this.pending.set(id, { resolve, reject, timer })
      this.ws.send(JSON.stringify({ id, method, params }))
    })
  }
  async evaluate(expression) {
    const result = await this.send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true })
    if (result.exceptionDetails) {
      throw new Error(`page error: ${result.exceptionDetails.exception?.description ?? result.exceptionDetails.text}`)
    }
    return result.result?.value
  }
  close() {
    try { this.ws.terminate() } catch { /* already closed */ }
  }
}

async function startDesktopHost(name, server, { home, statusDir, baseURL = server.baseURL }) {
  const profileDir = prepareDesktopProfile(name, home)
  const child = spawn(process.execPath, [join(runtimeDir, 'host/index.ts'), runtimeDir, profileDir, ''], {
    cwd: profileDir,
    env: {
      ...process.env, DSH_HOME: home, DSHBAR_STATUS_DIR: statusDir, DSHBAR_STATUS_DEBUG: '1',
      DEEPSEEK_BASE_URL: `${baseURL}/v1`, DEEPSEEK_API_KEY: 'mock-key',
    },
    stdio: ['ignore', 'pipe', 'pipe', 'ipc'],
  })
  let stdout = ''
  let stderr = ''
  child.stdout.on('data', d => { stdout += d })
  child.stderr.on('data', d => { stderr += d })
  const closed = new Promise(resolve => child.on('close', (code, signal) => resolve({ code, signal })))
  const secret = Buffer.from(Array.from({ length: 32 }, (_, i) => i + 1)).toString('base64url')
  const fatal = new Promise((_, reject) => {
    child.on('message', message => {
      // 0.3's Desktop Host receives its private loopback credential from the
      // Electron parent over IPC before starting the profile runner.
      if (message?.type === 'starting') {
        child.send({ type: 'desktop-auth', secret })
      }
      if (message?.type === 'fatal') reject(new Error(`Desktop Host fatal: ${message.message ?? 'unknown'}`))
    })
  })
  fatal.catch(() => {})
  const url = await new Promise((resolveUrl, reject) => {
    const timer = setInterval(() => {
      const match = stdout.match(/dsh web: (http:\/\/\S+)/)
      if (match) { clearInterval(timer); resolveUrl(match[1]) }
    }, 25)
    setTimeout(() => {
      clearInterval(timer)
      reject(new Error(`Desktop Host did not print a URL: ${stdout}\n${stderr}`))
    }, 25000)
    fatal.catch(error => { clearInterval(timer); reject(error) })
  }).catch(async (error) => {
    try { child.kill('SIGKILL') } catch {}
    await Promise.race([closed, sleep(500)])
    throw error
  })
  const shutdown = async () => {
    try { if (child.connected) child.send({ type: 'shutdown' }) } catch { /* already gone */ }
    let exit = await Promise.race([closed, sleep(7000).then(() => 'timeout')])
    if (exit === 'timeout') {
      try { child.kill('SIGTERM') } catch { /* exited */ }
      exit = await Promise.race([closed, sleep(1500).then(() => 'timeout')])
      if (exit === 'timeout') {
        try { child.kill('SIGKILL') } catch { /* gone */ }
        exit = await Promise.race([closed, sleep(1000).then(() => ({ code: null, signal: 'SIGKILL' }))])
      }
    }
    return { exit, stderr }
  }
  return { child, url, shutdown, get stdout() { return stdout }, get stderr() { return stderr } }
}

async function startChrome(workDir, name, url) {
  const port = await freePort()
  const profileDir = join(workDir, `${name}-chrome`)
  const proc = spawn(CHROME, [
    '--headless=new', '--no-sandbox', '--disable-setuid-sandbox', '--disable-crash-reporter', '--disable-breakpad',
    '--disable-gpu', '--no-first-run', '--no-default-browser-check', '--disable-background-networking',
    '--disable-component-update', '--disable-sync', '--metrics-recording-only', '--mute-audio', '--disable-extensions',
    '--window-size=1440,1000', `--user-data-dir=${profileDir}`, `--remote-debugging-port=${port}`, url,
  ], { stdio: ['ignore', 'ignore', 'pipe'], detached: true })
  let stderr = ''
  proc.stderr.on('data', d => { stderr += d })
  const target = await new Promise((resolve, reject) => {
    const timer = setInterval(async () => {
      try {
        const response = await fetch(`http://127.0.0.1:${port}/json/list`)
        if (!response.ok) return
        const list = await response.json()
        const page = list.find(item => item.type === 'page' && item.webSocketDebuggerUrl)
        if (page) { clearInterval(timer); resolve(page) }
      } catch { /* Chrome not ready */ }
    }, 100)
    setTimeout(() => { clearInterval(timer); reject(new Error(`Chrome did not expose a page target: ${stderr.slice(-500)}`)) }, 15000)
  }).catch(async (error) => {
    try { process.kill(-proc.pid, 'SIGKILL') } catch {}
    throw error
  })
  const cdp = new CDP(target.webSocketDebuggerUrl)
  const close = async () => {
    cdp.close()
    try { process.kill(-proc.pid, 'SIGKILL') } catch { /* exited */ }
    await Promise.race([new Promise(resolve => proc.once('close', resolve)), sleep(1000)])
  }
  try {
    await cdp.send('Runtime.enable')
    await cdp.send('Page.enable')
    await cdp.send('Page.bringToFront')
    await cdp.send('Emulation.setFocusEmulationEnabled', { enabled: true })
    await waitFor(async () => await cdp.evaluate(
      `document.readyState === 'complete' && document.title === 'DeepSeek Harness' && document.body.innerText.includes('New Session')`,
    ), 20000, 'Web UI to load')
    await dismissPreviewNotice(cdp)
  } catch (error) {
    await close()
    throw error
  }
  return { cdp, proc, port, close }
}

async function rpc(cdp, method, args) {
  const text = await cdp.evaluate(`(async () => {
    const method = ${JSON.stringify(method)}
    const response = await fetch('/api/' + method, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        type: 'client-request',
        rpcId: crypto.randomUUID(),
        method,
        payload: { args: ${JSON.stringify(args)} },
      }),
    })
    return await response.text()
  })()`)
  let envelope
  try { envelope = JSON.parse(text) } catch { throw new Error(`non-JSON RPC response: ${text.slice(0, 300)}`) }
  if (envelope.result?.ok !== true) throw new Error(`RPC ${method} failed: ${text.slice(0, 500)}`)
  return envelope.result.value
}

async function waitUiReady(cdp) {
  await waitFor(async () => await cdp.evaluate(
    `document.readyState === 'complete' && document.title === 'DeepSeek Harness' && document.body.innerText.includes('New Session')`,
  ), 15000, 'Web UI')
}

async function clickNewSession(cdp) {
  const clicked = await cdp.evaluate(`(() => {
    const button = [...document.querySelectorAll('button')].find(b => b.getAttribute('aria-label') === 'New session' && b.innerText.includes('New Session'))
    if (!button) return false
    button.click()
    return true
  })()`)
  assert.equal(clicked, true, 'New Session button')
}

async function openNewSession(cdp, projectBase) {
  const draftReady = () => cdp.evaluate(`Boolean(
    document.querySelector('[contenteditable="true"]') &&
    document.querySelector('button[aria-label="Send message"]')
  )`)
  await clickNewSession(cdp)
  await sleep(200)
  let ready = await waitFor(draftReady, 2500, 'new-session composer').catch(() => false)
  if (!ready) {
    await cdp.evaluate(`(() => {
      const row = [...document.querySelectorAll('[role="treeitem"]')].find(el => el.innerText.includes(${JSON.stringify(projectBase)}))
      row?.click()
      return Boolean(row)
    })()`)
    await sleep(250)
    const clicked = await cdp.evaluate(`(() => {
      const button = [...document.querySelectorAll('button')].find(b => b.getAttribute('aria-label') === ${JSON.stringify(`New session in ${projectBase}`)})
      if (!button) return false
      button.click()
      return true
    })()`)
    if (clicked) ready = await waitFor(draftReady, 3000, 'new-session composer').catch(() => false)
  }
  assert.ok(ready, 'new-session composer ready')
}

async function sendPrompt(cdp, text) {
  await dismissPreviewNotice(cdp, { timeoutMs: 0 })
  let typed = false
  for (let attempt = 0; attempt < 3 && !typed; attempt++) {
    const focused = await cdp.evaluate(`(() => {
      const editor = document.querySelector('[contenteditable="true"]')
      if (!editor) return false
      editor.focus()
      return true
    })()`)
    assert.equal(focused, true, 'composer focus')
    await sleep(150)
    if (attempt === 0) await cdp.send('Input.insertText', { text })
    if (attempt > 0) {
      await cdp.evaluate(`(() => {
        const editor = document.querySelector('[contenteditable="true"]')
        if (!editor) return false
        editor.focus()
        return document.execCommand('insertText', false, ${JSON.stringify(text)})
      })()`)
    }
    try {
      await waitFor(async () => {
        const value = await cdp.evaluate(`document.querySelector('[contenteditable="true"]')?.innerText ?? ''`)
        return value.includes(text)
      }, 1200, 'prompt text in composer')
      typed = true
    } catch { /* retry with execCommand */ }
  }
  if (!typed) {
    const state = await cdp.evaluate(`JSON.stringify({
      active: document.activeElement?.tagName,
      editors: [...document.querySelectorAll('[contenteditable]')].map(e => e.innerText.slice(0, 80)),
    })`)
    throw new Error(`prompt text never reached the composer: ${state}`)
  }
  const sent = await waitFor(async () => await cdp.evaluate(`(() => {
    const button = [...document.querySelectorAll('button')].find(b => b.getAttribute('aria-label') === 'Send message')
    if (!button) return false
    button.click()
    return true
  })()`), 3000, 'Send message button')
  assert.equal(sent, true, 'Send message button')
}

async function setupUi(name, serverOptions, { baseURL, hostOptions = {} } = {}) {
  const home = join(work, `${name}-home`)
  const statusDir = join(work, `${name}-status`)
  const project = join(work, `${name}-project`)
  mkdirSync(home, { recursive: true })
  mkdirSync(project, { recursive: true })
  const server = await startMockLlmServer(serverOptions)
  const observer = observe(statusDir)
  let host
  let chrome
  let proxy
  const cleanup = async () => {
    try { if (chrome) await chrome.close() } catch {}
    try { if (host) await host.shutdown() } catch {}
    try { if (proxy) await Promise.race([proxy.close(), sleep(1000)]) } catch {}
    try { await Promise.race([server.close().catch(() => {}), sleep(1000)]) } catch {}
    observer.stop()
  }
  try {
    if (baseURL === 'proxy') proxy = await startDelayedSseProxy(server.baseURL, 60)
    host = await startDesktopHost(name, server, { home, statusDir, baseURL: proxy ? proxy.url : server.baseURL, ...hostOptions })
    chrome = await startChrome(work, name, host.url)
    await waitUiReady(chrome.cdp)
    const workspace = await rpc(chrome.cdp, 'workspace/create', { request: { path: project } })
    assert.equal(workspace.created, true, 'workspace created')
    const projectBase = basename(project)
    await waitFor(async () => (await chrome.cdp.evaluate('document.body.innerText')).includes(projectBase), 5000, 'workspace in sidebar')
    return {
      home, statusDir, project, projectBase, server, observer, host, chrome,
      rpc: (method, args) => rpc(chrome.cdp, method, args),
      openNewSession: () => openNewSession(chrome.cdp, projectBase),
      sendPrompt: text => sendPrompt(chrome.cdp, text),
      records: () => [...observer.seen.values()],
      capture: () => observer.capture(),
      async finishHost() {
        const result = await host.shutdown()
        host = undefined
        return result
      },
      cleanup,
    }
  } catch (error) {
    await cleanup()
    throw error
  }
}

const scenarios = {
  async lifecycle() {
    const ui = await setupUi('lifecycle', {
      sequence: ['tool_call_success', 'slow_success'], repeatLast: true, toolName: 'bash', toolArguments: escalate,
      chunkDelayMs: 40, chunkSize: 8, successText: LONG_TEXT, apiKey: 'mock-key',
    })
    try {
      await ui.openNewSession()
      // New Session creates a blank persisted Session; let its initial Ready record land.
      await waitFor(() => {
        ui.capture()
        const list = ui.records()[0]
        return list?.at(-1)?.state === 'ready' ? list : undefined
      }, 3000, 'initial Ready record').catch(() => undefined)
      await ui.sendPrompt('say hi')
      const approval = await waitFor(async () => {
        ui.capture()
        const list = ui.records()[0]
        if (!list?.some(record => record.state === 'approval')) return undefined
        const uiText = await ui.chrome.cdp.evaluate('document.body.innerText')
        const allow = await ui.chrome.cdp.evaluate(
          `Boolean([...document.querySelectorAll('button')].find(b => b.innerText.trim() === 'Allow once'))`,
        )
        return allow && /Waiting for approval/.test(uiText) ? { uiText } : undefined
      }, 15000, 'approval state and Web Allow once button')
      assert.ok(approval.uiText.includes('Allow once'))
      const clicked = await ui.chrome.cdp.evaluate(`(() => {
        const button = [...document.querySelectorAll('button')].find(b => b.innerText.trim() === 'Allow once')
        if (!button) return false
        button.click()
        return true
      })()`)
      assert.equal(clicked, true, 'click Allow once in the Web UI')
      await waitFor(() => {
        ui.capture()
        const list = ui.records()[0]
        const last = list?.at(-1)
        return last?.state === 'ready' && last?.turn_outcome === 'completed' ? list : undefined
      }, 20000, 'completed turn')
      ui.capture()
      const lists = ui.records()
      assert.equal(lists.length, 1, 'one Web session, one record')
      const seq = states(lists[0])
      for (const s of ['ready', 'working', 'waiting', 'tool', 'approval', 'generating']) assert.ok(seq.includes(s), `${s} in ${seq}`)
      assert.equal(seq.at(-1), 'ready')
      const final = lists[0].at(-1)
      assert.equal(final.turn_outcome, 'completed')
      assert.equal(final.turn, 1)
      assert.ok(Number.isSafeInteger(final.turn_ended_uptime_ms) && final.turn_ended_uptime_ms > 0)
      assert.ok(final.tokens_per_second > 0)
      assert.equal(lists[0].find(x => x.state === 'tool')?.tool_label, 'Bash')
      assert.equal(live(ui.statusDir).length, 1)
      const shutdown = await ui.finishHost()
      await sleep(100)
      assert.deepEqual(live(ui.statusDir), [], 'record removed when the Web host exits')
      const writer = writerStats(shutdown.stderr)
      assert.equal(shutdown.exit.code, 0, shutdown.stderr)
      assert.equal(writer.failures, 0)
      assert.equal(writer.faults, 0)
      return { ok: true, states: seq, final, writer, remaining: live(ui.statusDir).length }
    } finally {
      await ui.cleanup()
    }
  },

  async thinking() {
    const ui = await setupUi('thinking', {
      sequence: ['reasoning_success'], repeatLast: true, chunkDelayMs: 0, chunkSize: 4,
      reasoningText: 'Checking the status lifecycle step by step. '.repeat(4), successText: LONG_TEXT, apiKey: 'mock-key',
    }, { baseURL: 'proxy' })
    try {
      await ui.openNewSession()
      await ui.sendPrompt('reason about it')
      await waitFor(() => {
        ui.capture()
        const list = ui.records()[0]
        const last = list?.at(-1)
        return last?.state === 'ready' && last?.turn_outcome === 'completed' ? list : undefined
      }, 20000, 'completed reasoning turn')
      ui.capture()
      const lists = ui.records()
      assert.equal(lists.length, 1)
      const seq = states(lists[0])
      for (const s of ['ready', 'working', 'waiting', 'thinking', 'generating']) assert.ok(seq.includes(s), `${s} in ${seq}`)
      assert.equal(lists[0].at(-1).turn_outcome, 'completed')
      const shutdown = await ui.finishHost()
      await sleep(100)
      assert.deepEqual(live(ui.statusDir), [])
      const writer = writerStats(shutdown.stderr)
      assert.equal(shutdown.exit.code, 0, shutdown.stderr)
      assert.equal(writer.failures, 0)
      assert.equal(writer.faults, 0)
      return { ok: true, states: seq, writer }
    } finally {
      await ui.cleanup()
    }
  },

  async twoRoots() {
    const ui = await setupUi('two-roots', {
      sequence: ['slow_success'], repeatLast: true, toolName: 'bash', toolArguments: escalate,
      chunkDelayMs: 30, chunkSize: 8, successText: LONG_TEXT, apiKey: 'mock-key',
    })
    try {
      await ui.openNewSession()
      await ui.sendPrompt('first root')
      await waitFor(() => {
        ui.capture()
        const list = ui.records()[0]
        return list?.some(record => record.state !== 'ready' || record.turn !== undefined) ? list : undefined
      }, 10000, 'first root prompt running')
      await ui.openNewSession()
      await ui.sendPrompt('second root')
      await waitFor(() => {
        ui.capture()
        const lists = ui.records()
        return lists.length === 2 && lists.every(list => {
          const last = list.at(-1)
          return last?.state === 'ready' && last?.turn_outcome === 'completed'
        })
      }, 25000, 'both Web roots completed')
      ui.capture()
      const lists = ui.records()
      assert.equal(lists.length, 2, 'two roots, two records, no phantom blank record')
      assert.equal(live(ui.statusDir).length, 2)
      assert.equal(new Set(lists.map(list => list[0].pid)).size, 1, 'one Web host process')
      assert.equal(new Set(lists.map(list => list[0].instance_id.split('-').slice(-1)[0])).size, 2, 'independent root keys')
      const perRecord = lists.map(list => ({
        states: states(list),
        final: { state: list.at(-1).state, turn: list.at(-1).turn, outcome: list.at(-1).turn_outcome },
        toolLabel: list.find(record => record.state === 'tool')?.tool_label,
      }))
      for (const record of perRecord) {
        assert.deepEqual(record.final, { state: 'ready', turn: 1, outcome: 'completed' })
        for (const s of ['ready', 'working', 'waiting', 'generating']) assert.ok(record.states.includes(s), `${s} in ${record.states}`)
      }
      const shutdown = await ui.finishHost()
      await sleep(100)
      assert.deepEqual(live(ui.statusDir), [], 'both records removed when the Web host exits')
      const writer = writerStats(shutdown.stderr)
      assert.equal(shutdown.exit.code, 0, shutdown.stderr)
      assert.equal(writer.failures, 0)
      assert.equal(writer.faults, 0)
      return { ok: true, perRecord, writer, remaining: live(ui.statusDir).length }
    } finally {
      await ui.cleanup()
    }
  },
}

const selected = process.argv.slice(2).length ? process.argv.slice(2) : Object.keys(scenarios)
const results = {}
for (const name of selected) {
  try {
    results[name] = await scenarios[name]()
  } catch (error) {
    results[name] = { ok: false, error: String(error?.stack ?? error).slice(0, 2000) }
  }
}
process.stdout.write(`${JSON.stringify(results, null, 2)}\n`, () => {
  process.exit(Object.values(results).every(r => r.ok) ? 0 : 1)
})
