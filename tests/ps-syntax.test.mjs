import test from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { spawnSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { join } from 'node:path'

const SCRIPTS = ['snip.ps1', 'widget.ps1']

for (const name of SCRIPTS) {
  test(`${name} stays ASCII-only and parses under Windows PowerShell 5.1`, { skip: process.platform !== 'win32' }, () => {
    const script = fileURLToPath(new URL(`../scripts/${name}`, import.meta.url))
    const raw = readFileSync(script)
    for (const byte of raw) {
      assert.ok(byte < 128, `${name} must stay ASCII-only: PowerShell 5.1 misreads BOM-less UTF-8 with non-ASCII text`)
    }
    const powershell = join(process.env.SystemRoot || 'C:\\Windows', 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe')
    const quoted = script.replace(/'/g, "''")
    const command = `$tokens=$null;$errors=$null;[void][System.Management.Automation.Language.Parser]::ParseFile('${quoted}',[ref]$tokens,[ref]$errors); if ($errors.Count -gt 0) { $errors | ForEach-Object { Write-Output $_.Message }; exit 1 }`
    const result = spawnSync(powershell, ['-NoProfile', '-NonInteractive', '-Command', command], { encoding: 'utf8' })
    assert.equal(result.status, 0, `${result.stdout}${result.stderr}`)
  })
}
