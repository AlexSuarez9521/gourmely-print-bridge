import { strict as assert } from 'node:assert';
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import test from 'node:test';

test('operator channel is ASCII, pinned to local TLS and has no alternate credential route', () => {
  const code = readFileSync(new URL('../ops/trial/channel.ps1', import.meta.url), 'utf8');
  assert.doesNotMatch(code, /[^\x00-\x7f]|CertificateValidationCallback|Invoke-WebRequest|Start-Process|\?token=|Write-Host|Write-Verbose/i);
  assert.match(code, /IPAddress.Loopback, 8181/);
  assert.match(code, /AuthenticateAsClient\("localhost.gourmelyhub.busticco.com"/);
  assert.match(code, /Authorization: Bearer /);
  assert.match(code, /X-Gourmelyprint-token: /i);
  assert.doesNotMatch(code, /Origin:|https?:\/\/|wss?:\/\//);
});

test('mocked Windows identity, boot witness, transport, strict acknowledgements and no retry', () => {
  const result = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-File', 'tests/trial-channel.ps1'], {
    cwd: new URL('../', import.meta.url), encoding: 'utf8', timeout: 20000,
  });
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stderr + result.stdout);
  assert.equal(result.stdout.trim(), 'Trial channel probes passed');
});
