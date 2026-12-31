import test from 'node:test';
import { strict as assert } from 'node:assert';
import { spawnSync } from 'node:child_process';
import { appendFileSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { files, pack } from '../ops/setup/pack.mjs';

const cwd = new URL('../', import.meta.url);
const read = path => readFileSync(new URL(path, cwd), 'utf8').replaceAll('\r\n', '\n');
const pwsh = (...args) => spawnSync('pwsh', ['-NoProfile', '-NonInteractive', ...args], { cwd, encoding: 'utf8', timeout: 60000 });

test('a power cut at any step ends with exactly one program that prints', () => {
  const run = pwsh('-File', 'tests/setup-flow.ps1');
  assert.equal(run.status, 0, run.stdout + run.stderr);
  assert.match(run.stdout, /Setup flow passed; \d{2,} power cuts/);
});

test('every script parses, and Windows PowerShell 5.1 reads its accents', () => {
  for (const name of ['aviso', 'flow', 'machine', 'setup']) {
    const raw = readFileSync(new URL(`ops/setup/${name}.ps1`, cwd));
    const accents = raw.some(byte => byte > 127);
    assert.equal(accents, raw[0] === 0xef && raw[1] === 0xbb && raw[2] === 0xbf, `${name}: byte order mark`);
    // Syntax of PowerShell 7 that 5.1 does not have.
    assert.doesNotMatch(raw.toString('utf8').replace(/#.*$/gm, ''), /\?\?|\?\.|&&|\|\||-Parallel|utf8NoBOM/);
  }
  const run = pwsh('-Command', "foreach ($f in Get-ChildItem ops/setup/*.ps1) { $e=$null; [void][Management.Automation.Language.Parser]::ParseFile($f.FullName,[ref]$null,[ref]$e); if ($e.Count) { throw $f.Name } }");
  assert.equal(run.status, 0, run.stderr);
});

test('a changed or missing file stops the installer', () => {
  const dir = mkdtempSync(join(tmpdir(), 'kit-'));
  writeFileSync(join(dir, 'fake.msi'), 'not a package');
  const kit = join(dir, 'kit');
  assert.equal(pack(join(dir, 'fake.msi'), kit).length, files.length);
  const check = () => pwsh('-Command', `. ./ops/setup/machine.ps1; Assert-Kit '${kit}'`);
  assert.equal(check().status, 0, check().stderr);
  appendFileSync(join(kit, 'flow.ps1'), ' ');
  const changed = check();
  assert.notEqual(changed.status, 0);
  assert.match(changed.stderr, /incompletos o cambiaron/);
  assert.match(read('ops/setup/machine.ps1'), new RegExp(files.map(f => `'${f.replace('.', '\\.')}'`).join(', ')));
});

test('the installer has no timed return, no network download, no force and no secret', () => {
  const all = ['flow', 'machine', 'setup', 'aviso'].map(n => read(`ops/setup/${n}.ps1`)).join('\n');
  assert.doesNotMatch(all, /Restart-Computer|Stop-Computer|Invoke-WebRequest|DownloadFile|taskkill|Set-ExecutionPolicy|localSecret/);
  // The token is only tested for presence, never copied to a variable or a log.
  assert.deepEqual(all.match(/stationToken/g).length, 2);
  // The minute-long repetition only exists until the state is final.
  const flow = read('ops/setup/flow.ps1');
  assert.match(flow, /Set-Phase \$State 'done'\n    Set-Notice 'listo'\n    Unregister-Resume/);
  assert.match(flow, /Set-Phase \$State 'returned'\n    Set-Notice 'regreso'\n    Unregister-Resume/);
});

test('the notice always closes by itself', () => {
  const notice = read('ops/setup/aviso.ps1');
  assert.match(notice, /NO APAGUEN ESTE COMPUTADOR/);
  assert.match(notice, /\$script:closing -and \$now -gt \$script:closing\) -or \$silent -gt 240 -or .*TotalMinutes -gt 20/);
  assert.match(notice, /'Escape'/);
  for (const word of ['instalando', 'listo', 'regreso', 'sin-cambios']) assert.ok(notice.includes(`'${word}'`));
});
