import test from 'node:test'
import assert from 'node:assert/strict'
import { mkdtemp, mkdir, writeFile, utimes, rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { safeBucket, listPngFiles, pruneCache } from '../lib/cache.js'

test('safeBucket turns session ids into one safe path segment', () => {
  assert.equal(safeBucket('session-abc_123'), 'session-abc_123')
  assert.equal(safeBucket('C:\\Users\\someone\\x/y'), 'C_Users_someone_x_y')
  assert.equal(safeBucket('../../etc/passwd'), '_.._etc_passwd')
  assert.equal(safeBucket(''), 'default')
  assert.equal(safeBucket(null), 'default')
  assert.equal(safeBucket('...'), 'default')
  assert.equal(safeBucket('a'.repeat(200)).length, 64)
})

test('pruneCache trims the oldest files once the count exceeds max', async () => {
  const root = await mkdtemp(join(tmpdir(), 'dsh-shotcam-'))
  try {
    await mkdir(join(root, 's1'))
    await mkdir(join(root, 's2'))
    const base = Date.now() - 300000
    for (let i = 0; i < 105; i += 1) {
      const dir = i % 2 === 0 ? 's1' : 's2'
      const file = join(root, dir, `shot-${String(i).padStart(3, '0')}.png`)
      await writeFile(file, `png-${i}`)
      const when = new Date(base + i * 1000)
      await utimes(file, when, when)
    }
    await writeFile(join(root, 'notes.txt'), 'not an image')

    const before = await listPngFiles(root)
    assert.equal(before.length, 105)

    const result = await pruneCache(root, 100)
    assert.deepEqual(result, { total: 105, removed: 5, kept: 100 })

    const after = await listPngFiles(root)
    assert.equal(after.length, 100)
    const names = new Set(after.map((f) => f.path))
    for (let i = 0; i < 5; i += 1) {
      const dir = i % 2 === 0 ? 's1' : 's2'
      assert.equal(names.has(join(root, dir, `shot-${String(i).padStart(3, '0')}.png`)), false)
    }
    assert.equal(names.has(join(root, 's1', 'shot-104.png')), true)
  } finally {
    await rm(root, { recursive: true, force: true })
  }
})

test('pruneCache leaves a cache at or below the limit untouched', async () => {
  const root = await mkdtemp(join(tmpdir(), 'dsh-shotcam-'))
  try {
    for (let i = 0; i < 100; i += 1) {
      await writeFile(join(root, `shot-${i}.png`), 'x')
    }
    const result = await pruneCache(root, 100)
    assert.deepEqual(result, { total: 100, removed: 0, kept: 100 })
    assert.equal((await listPngFiles(root)).length, 100)
  } finally {
    await rm(root, { recursive: true, force: true })
  }
})
