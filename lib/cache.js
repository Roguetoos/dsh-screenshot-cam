/**
 * Screenshot cache helpers (pure Node, no DSH dependencies so tests can
 * import this file directly).
 */
import { readdir, stat, unlink } from 'node:fs/promises'
import { join } from 'node:path'

/**
 * Turn a session / workspace id into a single safe path segment.
 * @param {unknown} value raw id from the browser.
 * @param {string} [fallback] segment to use when nothing usable is left.
 * @returns {string} sanitized segment (never empty, never contains separators).
 */
export function safeBucket(value, fallback = 'default') {
  const raw = typeof value === 'string' ? value.trim() : ''
  if (raw === '') return fallback
  const cleaned = raw
    .replace(/[^A-Za-z0-9._-]+/g, '_')
    .replace(/^\.+/, '')
    .slice(0, 64)
  if (cleaned === '' || cleaned === '.' || cleaned === '..') return fallback
  return cleaned
}

/**
 * Collect every regular PNG file under a directory tree.
 * @param {string} root directory to walk.
 * @returns {Promise<Array<{ path: string, mtimeMs: number, size: number }>>}
 */
export async function listPngFiles(root) {
  const files = []
  const walk = async (dir) => {
    let entries
    try {
      entries = await readdir(dir, { withFileTypes: true })
    } catch {
      return
    }
    for (const entry of entries) {
      const full = join(dir, entry.name)
      if (entry.isDirectory()) {
        await walk(full)
      } else if (entry.isFile() && entry.name.toLowerCase().endsWith('.png')) {
        try {
          const info = await stat(full)
          files.push({ path: full, mtimeMs: info.mtimeMs, size: info.size })
        } catch {
          /* file vanished between readdir and stat */
        }
      }
    }
  }
  await walk(root)
  return files
}

/**
 * Enforce a count-based cache limit: whenever the cache holds more than `max`
 * PNGs, delete the oldest files until only `max` remain.
 * @param {string} root cache root directory.
 * @param {number} [max] maximum number of PNGs to keep.
 * @returns {Promise<{ total: number, removed: number, kept: number }>}
 */
export async function pruneCache(root, max = 100) {
  const limit = Math.max(0, Math.floor(Number.isFinite(max) ? max : 100))
  const files = await listPngFiles(root)
  if (files.length <= limit) return { total: files.length, removed: 0, kept: files.length }
  files.sort((a, b) => a.mtimeMs - b.mtimeMs || a.path.localeCompare(b.path))
  const excess = files.length - limit
  let removed = 0
  for (let i = 0; i < excess; i += 1) {
    try {
      await unlink(files[i].path)
      removed += 1
    } catch {
      /* keep counting only successful deletions */
    }
  }
  return { total: files.length, removed, kept: files.length - removed }
}
