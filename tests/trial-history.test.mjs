import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import test from 'node:test';

test('history uses a fresh, private machine backup and no plaintext shell processing', () => {
  const code = readFileSync(new URL('../ops/trial/history.ps1', import.meta.url), 'utf8');
  assert.doesNotMatch(code, /[^\x00-\x7f]|ConvertFrom-Json|Get-Content|Write-Host|Write-Verbose|Copy-Item|Set-Content|WriteAllBytes/);
  assert.match(code, /DataProtectionScope.LocalMachine/);
  assert.match(code, /FileMode.CreateNew/);
  assert.match(code, /C:\\ProgramData\\GourmelyPrint/);
  assert.match(code, /GetFileInformationByHandle/);
  assert.match(code, /D:P\(A;;FA;;;SY\)\(A;;FA;;;BA\)/);
});

test('semantic history, protected backup and restore checks with synthetic Windows boundaries', () => {
  const result = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-File', 'tests/trial-history.ps1'], {
    cwd: new URL('../', import.meta.url), encoding: 'utf8', timeout: 30000,
  });
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stderr + result.stdout);
  assert.equal(result.stdout.trim(), 'Trial history checks passed');
});
