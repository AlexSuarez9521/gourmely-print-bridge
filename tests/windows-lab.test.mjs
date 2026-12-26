import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { test } from 'node:test';
import assert from 'node:assert/strict';

const read = (name) => readFileSync(new URL('../' + name, import.meta.url), 'utf8');
const script = 'ops/windows-lab.ps1';

test('only the disposable branch; read-only checkout; only summary uploaded', () => {
  const workflow = read('.github/workflows/windows-lab.yml');
  for (const text of ['branches: [lab/windows]', 'contents: read', 'windows-latest',
    'persist-credentials: false', 'if: always()', 'path: lab-results/summary.json',
    'runner.environment', 'createUpdaterArtifacts', 'false']) assert.ok(workflow.includes(text), text);
  assert.doesNotMatch(workflow, /secrets\.|contents: write|release-action|pull_request|self-hosted/i);
});

test('refuses local execution before doing any work', () => {
  const result = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-File', script], {
    env: { ...process.env, GITHUB_ACTIONS: 'false' }, encoding: 'utf8',
  });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /Disposable hosted Windows runner required/);
});

test('both transitions check real TLS, pairing and configuration, with a bounded rollback', () => {
  const ps = read(script);
  assert.match(ps, /Start-Checked '0.1.7'[\s\S]*Start-Checked '0.1.8'[\s\S]*Start-Checked '0.1.7'/);
  for (const text of ['Get-FileHash', '.digest', '.relay.paired', 'configuration_security',
    'Get-Acl', '--resolve', 'TotalSeconds -ge 300']) assert.ok(ps.includes(text), text);
  assert.doesNotMatch(ps, /--insecure|SkipCertificateCheck|Bypass|Disable-Net|Set-NetFirewall|Restart-Computer/);
});

test('a paused virtual job must survive restart, not acknowledge early or print twice', () => {
  const ps = read(script);
  for (const text of ['127.0.0.1', 'Get-PrintJob', 'Restart-Service Spooler', 'printIntentId',
    'Queue paused', 'Test-Queue', 'Unexpected output', 'Duplicate output', 'HasExited']) {
    assert.ok(ps.includes(text), text);
  }
});

test('transport client compiles and the parsed health check rejects drift on replay', () => {
  const result = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-Command', `
    $ErrorActionPreference = 'Stop'
    $errors = $tokens = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile((Resolve-Path ops/windows-lab.ps1), [ref]$tokens, [ref]$errors)
    if ($errors) { throw $errors[0] }
    Add-Type -TypeDefinition ($tokens | Where-Object Kind -eq HereStringLiteral).Value
    $check = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Check-Health' }, $false)
    . ([scriptblock]::Create($check.Extent.Text))
    $bridge = @{ HasExited = $false }
    $name = 'fixture.invalid'
    $configHash = 'original'
    $config = $data = 'fixture'
    $report = @{}
    $healthFixture = @{ ok=$true; version='0.1.7'; relay=@{paired=$true}; local_print_intents=@{ok=$true}; configuration_security=$null }
    function curl.exe { $script:LASTEXITCODE = 0; $healthFixture | ConvertTo-Json }
    function Record { }
    function Get-Acl { @{ Sddl = 'private' } }
    function Get-FileHash { @{ Hash = $current } }
    $current = 'original'
    Check-Health '0.1.7'
    $healthFixture.version = '0.1.8'
    Check-Health '0.1.8'
    $current = 'modified'
    try { Check-Health '0.1.8'; throw 'missed change' }
    catch { if ($_.Exception.Message -ne 'Configuration or ACL changed') { throw } }
    $current = 'original'
    $healthFixture.relay.paired = $false
    try { Check-Health '0.1.8'; throw 'missed unpair' }
    catch { if ($_.Exception.Message -ne 'Unexpected version, pairing or ledger') { throw } }
    $healthFixture.relay.paired = 'false'
    try { Check-Health '0.1.8'; throw 'missed nonboolean pairing' }
    catch { if ($_.Exception.Message -ne 'Unexpected version, pairing or ledger') { throw } }
    exit 0
  `], { encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
});

test('replay must return the recorded unconfirmed outcome for that exact paused job', () => {
  const result = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-Command', `
    $ErrorActionPreference = 'Stop'
    $e = $t = $null
    $tree = [Management.Automation.Language.Parser]::ParseFile((Resolve-Path ops/windows-lab.ps1), [ref]$t, [ref]$e)
    $function = $tree.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Assert-PausedOutcome' }, $false)
    if (!$function) { throw 'No check for job identity and exact stored outcome' }
    . ([scriptblock]::Create($function.Extent.Text))
    $first = @{id='first'; ok=$false; error='Windows no confirmó la impresión del trabajo 7. Revisa el papel y la cola antes de volver a imprimir. No se reenvió.'}
    $replay = @{id='replay'; ok=$false; error=$first.error}
    Assert-PausedOutcome $first 7 $replay
    try { Assert-PausedOutcome $first 70 $replay; throw 'wrong job accepted' }
    catch { if ($_.Exception.Message -ne 'Wrong paused outcome') { throw } }
    foreach ($errorText in @('print intent ID conflicts with prior payload', 'local print intent ledger unavailable', '')) {
      $replay.error = $errorText
      try { Assert-PausedOutcome $first 7 $replay; throw 'mismatched replay accepted' }
      catch { if ($_.Exception.Message -ne 'Wrong replay outcome') { throw } }
    }
    exit 0
  `], { encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
});
