import { test } from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, writeFileSync, appendFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const root = new URL('../', import.meta.url);
const read = name => readFileSync(new URL(name, root), 'utf8').replace(/\r\n/g, '\n');

test('the rehearsal of the visit builds, signs and publishes nothing', () => {
  const yaml = read('.github/workflows/visit-lab.yml');
  const road = read('.github/workflows/visit-road.yml');
  assert.match(yaml, /on:\n  push:\n    branches: \[lab\/m649-visit\]\n\npermissions:\n  contents: read\n  actions: read\n\njobs:/);
  assert.match(road, /on:\n  workflow_call:\n/);
  assert.doesNotMatch(road, /\n  (push|schedule|workflow_dispatch|pull_request):/);
  for (const text of [yaml, road, read('.github/actions/visit-look/action.yml')]) assert.doesNotMatch(text, /secrets[.:]|^\s+environment:|: write|cargo|npm |rust-toolchain|release/im);
  assert.equal(road.match(/run-id: 52928447506/g).length, 2);
  // Every machine leaves what it saw about once a minute, and has a limit.
  assert.equal(new Set(road.match(/name: visit-.*-\d\d$/gm)).size, 17);
  assert.doesNotMatch(road, /msi\/build|npm ci/);
  assert.match(road, /timeout-minutes: 25/);
  assert.match(read('ops/visit/lab-run.ps1'), /WaitForExit\(13 \* 60000\)/);
  for (const name of ['service-msi.yml', 'release.yml']) assert.doesNotMatch(read(`.github/workflows/${name}`), /m649-visit|ops\/visit/);
  const lab = read('ops/visit/lab.ps1');
  assert.match(lab, /GITHUB_REF -cne 'refs\/heads\/lab\/m649-visit'/);
  assert.match(lab, /throw "Not the approved package: \$name"/);
  // The two packages that a visit accepts: the same program, and only one script changed.
  const visit = read('ops/visit/visita.sh');
  const accepted = [...visit.matchAll(/^  ([0-9a-f]{7})\) SUMAS=([0-9a-f]{64});;$/gm)];
  assert.deepEqual(accepted.map(row => row[1]), ['5641c6f', 'ec231b3']);
  const lists = accepted.map(([, name, sums]) => {
    const rows = read(`ops/visit/candidate-${name}.sha256`).trim().split('\n');
    assert.equal(rows.length, 8);
    assert.ok(rows.includes('dd004ebde30e04ab02e5bfd70e6614748644fffb4591ea0d26d0cbd0ae5b0b3b  service.msi'), name);
    assert.ok(rows.includes(`${sums}  SHA256SUMS`), name);
    return rows;
  });
  assert.deepEqual(lists[1].filter(row => !lists[0].includes(row)).map(row => row.slice(66)), ['machine.ps1', 'SHA256SUMS']);
});

test('the scripts of the visit are plain, and say nothing of a shop', () => {
  for (const name of ['visita.sh', 'pb.sh', ...readdirSync(new URL('ops/visit/remoto', root)).map(file => `remoto/${file}`)]) {
    const text = read(`ops/visit/${name}`);
    assert.doesNotMatch(text, /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-|\bDAYANA\b|SoporteIA|pizza/i, name);
    // Windows PowerShell 5.1 reads a file without a mark in the old encoding.
    if (name.endsWith('.ps1') && !text.startsWith('\ufeff')) assert.doesNotMatch(text, /[^\x00-\x7f]/, name);
  }
  // The command line of Windows ends at 8191 characters.
  for (const name of ['mirar-1', 'mirar-2']) assert.ok(read(`ops/visit/remoto/${name}.ps1`).length * 8 / 3 < 7900, name);
  const bash = spawnSync('bash', ['-n', fileURLToPath(new URL('ops/visit/visita.sh', root))]);
  if (!bash.error) assert.equal(bash.status, 0, String(bash.stderr));
});

test('the look at the screen is red whenever the notice was not there', { skip: spawnSync('pwsh', ['-v']).error && 'no PowerShell' }, () => {
  const look = fileURLToPath(new URL('ops/visit/lab-look.ps1', root));
  const run = (rows, first = '10:00:10', last = '10:00:26') => {
    const made = spawnSync('pwsh', ['-NoProfile', '-Command', `Set-StrictMode -Version Latest; . '${look}'; Get-NoticeFaults @(${rows.map(row => `'${row}'`).join(',') || "''"}) ([datetime]'${first}') ([datetime]'${last}')`], { encoding: 'utf8' });
    assert.equal(made.status, 0, made.stderr);
    return made.stdout.trim();
  };
  const at = (from, to, what) => Array.from({ length: to - from }, (_, i) => `10:00:${String(from + i).padStart(2, '0')}.500|${what}`);
  const good = [...at(0, 6, 'browser'), ...at(6, 27, 'working'), ...at(27, 39, 'ready'), ...at(39, 45, 'browser')];
  assert.equal(run(good), '');
  assert.equal(run(good.map(row => row.replace(':10.500|working', ':10.500|notice-of-the-installer'))), '');
  assert.match(run([]), /before the first change[\s\S]*nobody looked[\s\S]*for 0 seconds/);
  assert.match(run(good.map(row => row.replace(/working|ready/, 'other'))), /17|16 of/);
  // What the picture of 31 December showed: the desktop, in the middle of it.
  assert.match(run([...at(0, 13, 'other'), ...at(13, 27, 'working'), ...at(27, 39, 'ready')]), /before the first change[\s\S]*something else was on the screen/);
  assert.match(run([...at(6, 27, 'working'), ...at(27, 30, 'ready')]), /for 2 seconds/);
  assert.match(run([...at(6, 27, 'working'), ...at(27, 30, 'browser'), ...at(30, 41, 'ready')]), /went away before/);
  const names = spawnSync('pwsh', ['-NoProfile', '-Command', `. '${look}'; function C($h) { [Drawing.Color]::FromArgb([Convert]::ToInt32($h,16)) }; "$(@(Get-LookPlaces).Count)"; foreach ($p in @('2b1b12','e0912f'),@('2b1b12','4f9d69'),@('2b1b12','2b1b12'),@('1f6feb','1f6feb'),@('ffffff','e0912f')) { Get-LookName (@(1..6 | % { C $p[0] }) + (C $p[1])) }`], { encoding: 'utf8' });
  assert.deepEqual(names.stdout.trim().split(/\r?\n/), ['7', 'working', 'ready', 'notice-of-the-installer', 'browser', 'other']);
  // The same colours in the notice and in the look.
  const sign = read('ops/visit/remoto/cartel.ps1');
  for (const colour of ['2b1b12', 'e0912f', '4f9d69']) { assert.ok(sign.includes(`#${colour}`)); assert.ok(read('ops/visit/lab-look.ps1').includes(colour)); }
});

test('each look shows only what is new and copies the evidence; the end has three answers', { skip: spawnSync('pwsh', ['-v']).error && 'no PowerShell' }, () => {
  const work = mkdtempSync(join(tmpdir(), 'look-'));
  mkdirSync(join(work, 'evidence', 'registro'), { recursive: true });
  const env = { ...process.env, RUNNER_TEMP: work, GITHUB_ENV: join(work, 'env'), GITHUB_OUTPUT: join(work, 'out') };
  const run = (file, ...args) => spawnSync('pwsh', ['-NoProfile', '-File', fileURLToPath(new URL(`ops/visit/${file}`, root)), ...args], { encoding: 'utf8', env });
  const log = join(work, 'evidence', 'lab.log');
  assert.equal(run('lab-follow.ps1', '-Seconds', '1').status, 0);
  writeFileSync(log, 'uno «sí»\ndos\nmedia lí');
  writeFileSync(join(work, 'evidence', 'registro', 'visita.log'), 'x');
  const first = run('lab-follow.ps1', '-Seconds', '1');
  assert.match(first.stdout, /uno «sí»\r?\ndos/);
  assert.doesNotMatch(first.stdout, /media/);
  assert.ok(existsSync(join(work, 'look', 'registro', 'visita.log')));
  assert.ok(!existsSync(env.GITHUB_ENV));
  appendFileSync(log, 'nea\n');
  writeFileSync(join(work, 'evidence', 'exit.txt'), '0');
  const last = run('lab-follow.ps1', '-Seconds', '30');
  assert.match(last.stdout, /media línea/);
  assert.doesNotMatch(last.stdout, /dos/);
  assert.match(readFileSync(env.GITHUB_ENV, 'utf8'), /VISIT_ENDED=true/);
  for (const [code, status, usable] of [['0', 0, 'true'], ['3', 0, 'false'], ['1', 1, 'true'], ['90', 1, 'true']]) {
    writeFileSync(join(work, 'evidence', 'exit.txt'), code);
    writeFileSync(env.GITHUB_OUTPUT, '');
    assert.equal(run('lab-result.ps1').status, status, code);
    assert.match(readFileSync(env.GITHUB_OUTPUT, 'utf8'), new RegExp(`usable=${usable}`), code);
  }
});

test('the stand-in server speaks like the real one and gives one paper back', async () => {
  const port = 20000 + Math.floor(Math.random() * 20000);
  const server = spawn(process.execPath, [fileURLToPath(new URL('ops/visit/lab-server.mjs', root)), String(port)]);
  try {
    await new Promise(done => server.stdout.once('data', done));
    const state = async () => (await fetch(`http://127.0.0.1:${port}/lab/estado`)).text();
    assert.match(await state(), /^ESTACION_HACE=9999$/m);
    const socket = new WebSocket(`ws://127.0.0.1:${port}/socket.io/?EIO=4&transport=websocket`);
    const joined = new Promise(done => {
      socket.onmessage = ({ data }) => {
        if (data.startsWith('0{')) socket.send('40/print,{"stationToken":"x"}');
        else if (data.startsWith('40/print,')) { socket.send(`42/print,${JSON.stringify(['station-hello', { bridgeVersion: '0.2.0', printers: ['CAJA', 'x'.repeat(300)] }])}`); setTimeout(done, 200); }
        else if (data.startsWith('42/print,')) {
          const [name, job] = JSON.parse(data.slice(9));
          assert.equal(name, 'print-job');
          assert.equal(job.osPrinterName, 'CAJA');
          socket.send(`42/print,${JSON.stringify(['print-result', { jobId: job.jobId, ok: true, error: null }])}`);
        }
      };
    });
    await joined;
    assert.match(await state(), /^ESTACION_HACE=0$/m);
    const answer = await fetch(`http://127.0.0.1:${port}/lab/papel`, { method: 'POST', body: 'QQ==' });
    assert.equal((await answer.json()).ok, true);
    socket.close();
  } finally { server.kill(); }
});
