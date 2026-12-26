import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { test } from 'node:test';
import assert from 'node:assert/strict';

const read = (name) => readFileSync(new URL('../' + name, import.meta.url), 'utf8');
const script = 'ops/windows-lab.ps1';

test('only the disposable branch; read-only checkout; only summary and successful rehearsed MSI uploaded', () => {
  const workflow = read('.github/workflows/windows-lab.yml');
  for (const text of ['branches: [lab/windows]', 'contents: read', 'windows-latest',
    'persist-credentials: false', 'if: always()', 'path: lab-results/summary.json',
    'runner.environment', 'createUpdaterArtifacts', 'false']) assert.ok(workflow.includes(text), text);
  assert.equal(workflow.match(/npm run tauri -- build/g)?.length, 1);
  const uploads = workflow.split(/^      - /m).filter(step => step.includes('upload-artifact'));
  assert.equal(uploads.length, 2);
  for (const [i, [condition, file]] of [
    ['always()', 'summary.json'],
    ['success()', 'GourmelyPrint-Bridge-0.1.8.msi'],
  ].entries()) {
    const lines = uploads[i].trim().split(/\r?\n/).map(line => line.trim());
    assert.deepEqual(lines.slice(1), [
      'if: ' + condition, 'uses: actions/upload-artifact@v4', 'with:',
      'name: ' + (i ? 'windows-tested-msi' : 'windows-rehearsal'),
      'path: lab-results/' + file, 'if-no-files-found: error', 'retention-days: 7',
    ]);
  }
  const rehearsal = workflow.indexOf('run: ./ops/windows-lab.ps1');
  assert.ok(rehearsal > 0 && rehearsal < workflow.indexOf(uploads[0]));
  assert.equal(workflow.match(/upload-artifact/g)?.length, 2);
  assert.doesNotMatch(workflow, /continue-on-error|always\(\).*msi/i);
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

test('one candidate is measured, installed, rolled back and verified before success', () => {
  const ps = read(script);
  assert.match(ps, /Move-Item -LiteralPath \$new\[0\].FullName -Destination \$candidate/);
  assert.match(ps, /\$candidate = Join-Path .*'lab-results\/GourmelyPrint-Bridge-0\.1\.8\.msi'/);
  assert.match(ps, /Invoke-Rehearsal \$old \$candidate\s*$/);
  const result = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-Command', `
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    $e = $t = $null
    $tree = [Management.Automation.Language.Parser]::ParseFile((Resolve-Path ops/windows-lab.ps1), [ref]$t, [ref]$e)
    if ($e) { throw $e[0] }
    $fn = $tree.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-Rehearsal' }, $false)
    if (!$fn) { throw 'Cannot prove which file was installed' }
    . ([scriptblock]::Create($fn.Extent.Text))
    $tmp = [IO.Directory]::CreateTempSubdirectory('msi-proof-').FullName
    try {
      $candidate = Join-Path $tmp 'lab package.msi'
      $exe = Join-Path $tmp 'absent.exe'
      [IO.File]::WriteAllBytes($candidate, [byte[]](1,2,3,4))
      $digest = (Get-FileHash $candidate -Algorithm SHA256).Hash
      $script:expectedSecurity = $false
      function Install-Msi($file, $verb = '/i') {
        if ($file -eq 'old') { return }
        if ($file -ne $candidate -or (Get-FileHash $file).Hash -ne $digest) { throw 'Wrong MSI installed' }
        $calls.Add($verb)
      }
      function Start-Checked($version) { $calls.Add($version) }
      function Stop-Bridge {}
      function Record($stage) {}
      function Test-Queue {
        switch ($mode) {
          'queue' { throw 'simulated queue failure' }
          'digest' { $report.candidateSha256 = '0' * 64 }
          'size' { $report.candidateSizeBytes++ }
          'name' { $report.candidateName = 'other.msi' }
        }
      }
      foreach ($mode in 'pass','queue','digest','size','name','rollback') {
        $report = [ordered]@{outcome='failed'}
        $calls = [Collections.Generic.List[string]]::new()
        $failed = $false
        if ($mode -eq 'rollback') {
          function Start-Checked($version) {
            if ($version -eq '0.1.7' -and $calls.Count -gt 0) { throw 'rollback failed' }
            $calls.Add($version)
          }
        }
        try { Invoke-Rehearsal 'old' $candidate } catch {
          if ($mode -eq 'pass') { throw }
          $failed = $true
        }
        if ($mode -eq 'pass') {
          if ($report.candidateName -cne 'lab package.msi' -or $report.candidateSizeBytes -ne 4 -or
              $report.candidateSha256 -cne $digest -or $report.outcome -ne 'passed hosted checks only') { throw 'Identity missing' }
          if (($calls -join ',') -ne '0.1.7,/i,0.1.8,/x,0.1.7') { throw 'MSI sequence changed' }
        } elseif (!$failed -or $report.outcome -ne 'failed') { throw "Accepted $mode" }
      }
    } finally { [IO.Directory]::Delete($tmp, $true) }
    exit 0
  `], { encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
});
