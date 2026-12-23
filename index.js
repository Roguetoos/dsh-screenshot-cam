/**
 * dsh-screenshot-cam — host half.
 *
 * Coordinates a persistent native camera widget (scripts/widget.ps1, a
 * borderless topmost WinForms window that lives outside the DSH renderer):
 *
 *   GET /api/dsh-screenshot-cam.start   retarget the widget at a session and
 *                                       launch it when it is not running yet
 *   GET /api/dsh-screenshot-cam.next    long-poll (up to 25s) for the next
 *                                       completed snip; answers image/png or
 *                                       `{ closed: true }` once the widget quit,
 *                                       or 204 when nothing happened yet
 *   GET /api/dsh-screenshot-cam.stop    ask the widget to close
 *
 * The widget itself hides DSH, drives the native Windows snipping overlay via
 * scripts/snip.ps1, stores each PNG under `$DSH_HOME/screenshot-cache/<bucket>/`
 * and drops a `result-*.json` verdict file into the shared run directory. The
 * host only relays those verdicts to the browser half, which pastes the image
 * into the originating composer through DSH's own paste route and counts the
 * cache down to the newest 100 PNGs.
 *
 * @module dsh-screenshot-cam
 */
import { execFile, spawn } from 'node:child_process'
import { mkdirSync, writeFileSync } from 'node:fs'
import { mkdir, readFile, readdir, rm, writeFile } from 'node:fs/promises'
import { homedir } from 'node:os'
import { dirname, join, resolve, sep } from 'node:path'
import { fileURLToPath } from 'node:url'
import { pruneCache, safeBucket } from './lib/cache.js'

export const name = 'dsh-screenshot-cam'
export const inject = ['connection']

const HERE = dirname(fileURLToPath(import.meta.url))
const SNIP_SCRIPT = join(HERE, 'scripts', 'snip.ps1')
const WIDGET_SCRIPT = join(HERE, 'scripts', 'widget.ps1')

const START_PATH = '/api/dsh-screenshot-cam.start'
const NEXT_PATH = '/api/dsh-screenshot-cam.next'
const STOP_PATH = '/api/dsh-screenshot-cam.stop'

/** Maximum number of cached PNGs; once exceeded the oldest are removed. */
const MAX_CACHE_IMAGES = 100
/** How long one long-poll waits before answering 204 and letting the client retry. */
const LONG_POLL_MS = 25000
/** Polling interval inside the long-poll loop. */
const POLL_MS = 110
/** How long the user may spend selecting a region. */
const SELECTION_TIMEOUT_SECONDS = 120
/** Hard ceiling for the PowerShell helper (selection timeout + start/stop slack). */
const HELPER_TIMEOUT_MS = (SELECTION_TIMEOUT_SECONDS + 40) * 1000

const POWERSHELL = join(
  process.env.SystemRoot || process.env.windir || 'C:\\Windows',
  'System32',
  'WindowsPowerShell',
  'v1.0',
  'powershell.exe',
)

const delay = (ms) => new Promise((resolvePromise) => { setTimeout(resolvePromise, ms) })

/** DSH home root (`DSH_HOME` or ~/.dsh). */
export function dshHome() {
  return process.env.DSH_HOME && process.env.DSH_HOME.trim() !== ''
    ? process.env.DSH_HOME
    : join(homedir(), '.dsh')
}

/** Root directory for cached screenshots; lives inside the DSH home. */
export function cacheRoot() {
  return join(dshHome(), 'screenshot-cache')
}

/** Shared run directory where the widget leaves verdicts and reads targets. */
export function runRoot() {
  return join(dshHome(), 'screenshot-cam', 'run')
}

function isAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false
  try {
    process.kill(pid, 0)
    return true
  } catch (error) {
    return Boolean(error && error.code === 'EPERM')
  }
}

/**
 * Register the start / next / stop routes.
 * @param ctx host context with the Connection service.
 */
export function apply(ctx) {
  let widgetChild = null
  let widgetPid = 0
  const dir = runRoot()
  const pidFile = join(dir, 'widget.pid')
  const stopFile = join(dir, 'stop')
  const outFile = join(dir, 'outdir.txt')
  const triggerFile = join(dir, 'trigger')
  const doneFile = join(dir, 'done')

  const json = (value, status = 200) => new Response(JSON.stringify(value), {
    status,
    headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' },
  })

  async function widgetAlive() {
    if (widgetChild !== null) {
      if (widgetChild.exitCode === null && widgetChild.signalCode === null) return true
      widgetChild = null
      widgetPid = 0
    }
    if (widgetPid > 0 && isAlive(widgetPid)) return true
    let pid = 0
    try {
      pid = parseInt((await readFile(pidFile, 'utf8')).trim(), 10)
    } catch {
      pid = 0
    }
    if (Number.isInteger(pid) && pid > 0 && isAlive(pid)) {
      widgetPid = pid
      return true
    }
    widgetPid = 0
    return false
  }

  async function clearRunFlags() {
    let names = []
    try {
      names = await readdir(dir)
    } catch {
      return
    }
    await Promise.all(
      names
        .filter((entry) => /^result-.*\.json$/.test(entry))
        .map((entry) => rm(join(dir, entry), { force: true }).catch(() => {})),
    )
    await Promise.all([
      rm(triggerFile, { force: true }).catch(() => {}),
      rm(doneFile, { force: true }).catch(() => {}),
    ])
  }

  async function ensureWidget(x, y) {
    await mkdir(dir, { recursive: true })
    if (await widgetAlive()) return
    await rm(pidFile, { force: true }).catch(() => {})
    const args = [
      '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden',
      '-File', WIDGET_SCRIPT,
      '-ModeDir', dir,
      '-ParentPid', String(process.ppid),
    ]
    if (Number.isFinite(x) && Number.isFinite(y)) {
      args.push('-X', String(Math.round(x)), '-Y', String(Math.round(y)))
    }
    const child = spawn(POWERSHELL, args, { windowsHide: true, stdio: 'ignore' })
    widgetChild = child
    widgetPid = child.pid || 0
    child.on('exit', () => {
      if (widgetChild === child) {
        widgetChild = null
        widgetPid = 0
      }
    })
    child.on('error', (error) => {
      console.warn('[dsh-screenshot-cam] widget spawn failed:', error)
      if (widgetChild === child) {
        widgetChild = null
        widgetPid = 0
      }
    })
    if (widgetPid > 0) await writeFile(pidFile, String(widgetPid), 'utf8').catch(() => {})
  }

  /** Target capture directory requested by the latest start call. */
  async function currentOutDir() {
    let raw = ''
    try {
      raw = (await readFile(outFile, 'utf8')).trim()
    } catch {
      raw = ''
    }
    const base = resolve(cacheRoot())
    const dirPath = resolve(raw)
    if (raw !== '' && dirPath.startsWith(base + sep)) return dirPath
    return join(base, 'default')
  }

  /** True while the widget left a "take a screenshot now" trigger file. */
  async function hasTrigger() {
    try {
      await readFile(triggerFile, 'utf8')
      return true
    } catch {
      return false
    }
  }

  ctx.effect(() => ctx.connection.fetch.register({
    path: START_PATH,
    methods: ['GET'],
    requestBody: 'buffered',
    fetch: async (request) => {
      try {
        const url = new URL(request.url)
        const bucket = safeBucket(url.searchParams.get('session'))
        const outDir = join(cacheRoot(), bucket)
        await mkdir(outDir, { recursive: true })
        await mkdir(dir, { recursive: true })
        await rm(stopFile, { force: true }).catch(() => {})
        const alive = await widgetAlive()
        if (!alive) await clearRunFlags()
        else {
          await rm(triggerFile, { force: true }).catch(() => {})
          await rm(doneFile, { force: true }).catch(() => {})
        }
        await writeFile(outFile, outDir, 'utf8')
        const x = Number(url.searchParams.get('x'))
        const y = Number(url.searchParams.get('y'))
        await ensureWidget(x, y)
        return json({ ok: true, running: true })
      } catch (error) {
        console.warn('[dsh-screenshot-cam] start failed:', error)
        return json({ ok: false, error: 'internal-error', message: error instanceof Error ? error.message : String(error) }, 500)
      }
    },
  }), 'dsh-screenshot-cam: start route')

  ctx.effect(() => ctx.connection.fetch.register({
    path: NEXT_PATH,
    methods: ['GET'],
    requestBody: 'buffered',
    fetch: async () => {
      try {
        const started = Date.now()
        while (Date.now() - started < LONG_POLL_MS) {
          if (await hasTrigger()) {
            await rm(triggerFile, { force: true }).catch(() => {})
            const outDir = await currentOutDir()
            await mkdir(outDir, { recursive: true })
            let result = null
            try {
              result = await runSnip(outDir)
            } finally {
              // Let the widget show itself again whatever happened.
              await writeFile(doneFile, '1', 'utf8').catch(() => {})
            }
            if (result !== null && result.ok === true) {
              const shotPath = resolve(String(result.path || ''))
              const base = resolve(cacheRoot())
              if (!shotPath.startsWith(base + sep)) {
                return json({ ok: false, error: 'invalid-path' }, 500)
              }
              const bytes = await readFile(shotPath).catch(() => null)
              if (bytes !== null && bytes.length > 0) {
                try {
                  await pruneCache(cacheRoot(), MAX_CACHE_IMAGES)
                } catch (error) {
                  console.warn('[dsh-screenshot-cam] cache prune failed:', error)
                }
                return new Response(bytes, {
                  status: 200,
                  headers: {
                    'content-type': 'image/png',
                    'content-length': String(bytes.length),
                    'cache-control': 'no-store',
                    'x-dsh-shot-bytes': String(bytes.length),
                  },
                })
              }
            }
            // Cancelled / timed out / failed: keep waiting for the next press.
            continue
          }
          if (!(await widgetAlive())) {
            return json({ ok: false, closed: true }, 200)
          }
          await delay(POLL_MS)
        }
        return new Response(null, { status: 204, headers: { 'cache-control': 'no-store' } })
      } catch (error) {
        console.warn('[dsh-screenshot-cam] next failed:', error)
        await writeFile(doneFile, '1', 'utf8').catch(() => {})
        return json({ ok: false, error: 'internal-error', message: error instanceof Error ? error.message : String(error) }, 500)
      }
    },
  }), 'dsh-screenshot-cam: next route')

  ctx.effect(() => ctx.connection.fetch.register({
    path: STOP_PATH,
    methods: ['GET'],
    requestBody: 'buffered',
    fetch: async () => {
      try {
        await mkdir(dir, { recursive: true })
        await writeFile(stopFile, '1', 'utf8')
        return json({ ok: true })
      } catch (error) {
        console.warn('[dsh-screenshot-cam] stop failed:', error)
        return json({ ok: false, error: 'internal-error' }, 500)
      }
    },
  }), 'dsh-screenshot-cam: stop route')

  ctx.effect(() => () => {
    // Ask the widget to quit when the plugin (or DSH) unloads.
    try {
      mkdirSync(dir, { recursive: true })
      writeFileSync(stopFile, '1')
    } catch {
      /* best effort */
    }
    try {
      if (widgetChild !== null && widgetChild.exitCode === null) widgetChild.kill()
    } catch {
      /* best effort */
    }
  }, 'dsh-screenshot-cam: widget teardown')
}

/**
 * Run the PowerShell snipping helper and parse its single JSON output line.
 * @param {string} outDir directory the PNG is saved into.
 * @returns {Promise<Record<string, any>>} helper verdict.
 */
function runSnip(outDir) {
  return new Promise((resolvePromise) => {
    execFile(
      POWERSHELL,
      [
        '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-STA',
        '-File', SNIP_SCRIPT,
        '-OutDir', outDir,
        '-TimeoutSeconds', String(SELECTION_TIMEOUT_SECONDS),
        '-ParentPid', String(process.ppid),
      ],
      {
        windowsHide: true,
        timeout: HELPER_TIMEOUT_MS,
        maxBuffer: 8 * 1024 * 1024,
        encoding: 'utf8',
      },
      (error, stdout, stderr) => {
        const lines = String(stdout || '').split(/\r?\n/).map((line) => line.trim()).filter(Boolean)
        for (let i = lines.length - 1; i >= 0; i -= 1) {
          try {
            const parsed = JSON.parse(lines[i])
            if (parsed !== null && typeof parsed === 'object') {
              resolvePromise(parsed)
              return
            }
          } catch {
            /* not the JSON verdict line */
          }
        }
        const detail = String(stderr || '').trim() || (error ? error.message : '')
        resolvePromise({ ok: false, error: error && error.killed ? 'timeout' : 'helper-failed', message: detail })
      },
    )
  })
}
