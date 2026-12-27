import { strict as assert } from 'node:assert';
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import test from 'node:test';

test('isolated hosted MSI build from the pinned Tauri release, never a publication', () => {
  const yaml = readFileSync(new URL('../.github/workflows/service-msi.yml', import.meta.url), 'utf8');
  assert.match(yaml, /branches: \[feat\/m649-service-020\]/);
  assert.match(yaml, /permissions:\s+contents: read\s+jobs:/);
  assert.match(yaml, /runs-on: windows-latest/);
  assert.match(yaml, /75b4cb1270b13888224152e144671a5d64987a14/);
  assert.match(yaml, /npm run tauri -- build --bundles msi/);
  assert.match(yaml, /--lib windows_acl::handoff::tests/);
  assert.equal(yaml.match(/persist-credentials: false/g)?.length, 2);
  assert.doesNotMatch(yaml, /secrets|upload-artifact|self-hosted|workflow_dispatch/i);
});

test('MSI service identity, order, rollback, lab guard and failure probes', () => {
  const result = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-File', 'tests/service-msi.ps1'], {
    cwd: new URL('../', import.meta.url), encoding: 'utf8', timeout: 20000,
  });
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stderr + result.stdout);
  assert.match(result.stdout, /MSI probes passed/);
});

test('MSI lab refuses before touching this computer, even if launched outside CI', () => {
  const result = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-File', 'ops/msi/lab.ps1'], {
    cwd: new URL('../', import.meta.url), encoding: 'utf8', timeout: 20000,
    env: { ...process.env, LAB_ENVIRONMENT: 'not-hosted' },
  });
  assert.ifError(result.error);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /Disposable hosted Windows runner required/);
});

test('block outbound legacy update checks only after hosted guard, before install', () => {
  const lab = readFileSync(new URL('../ops/msi/lab.ps1', import.meta.url), 'utf8');
  const guard = lab.indexOf('Assert-LabRunner');
  const rule = lab.indexOf('New-NetFirewallRule');
  assert.ok(guard >= 0 && guard < rule && rule < lab.indexOf('Transaction service'));
  assert.match(lab, /-Program \$exe -Direction Outbound -Action Block/);
});


test('the real WiX template is linked before compiling either Rust application', () => {
  const yaml = readFileSync(new URL('../.github/workflows/service-msi.yml', import.meta.url), 'utf8');
  const probe = yaml.indexOf('npm run tauri -- bundle --bundles msi');
  const lookup = yaml.indexOf("Resolve-LabWix (Join-Path $env:LOCALAPPDATA 'tauri')");
  const packages = [...yaml.matchAll(/\.\/ops\/msi\/build\.ps1/g)].map(m => m.index);
  const build = yaml.indexOf('npm run tauri -- build --bundles msi');
  const tests = yaml.indexOf('cargo test --release');
  assert.equal(packages.length, 2);
  assert.ok(probe >= 0 && probe < lookup && lookup < packages[0] && packages[0] < build);
  assert.ok(build < packages[1] && packages[1] < tests);
  assert.doesNotMatch(yaml, /WixTools/);
});

test('the Windows compiler gets names relative to the same working directory as the probe', () => {
  const yaml = readFileSync(new URL('../.github/workflows/service-msi.yml', import.meta.url), 'utf8');
  assert.match(yaml, /Push-Location \$probeBin[\s\S]+Set-Content -LiteralPath 'Probe.cs'[\s\S]+\/out:print-bridge\.exe Probe\.cs\s+\$stub = \(Get-Item -LiteralPath 'print-bridge\.exe'\).FullName\s+Pop-Location/);
  assert.doesNotMatch(yaml, /\$probe\/Probe\.cs/);
});
