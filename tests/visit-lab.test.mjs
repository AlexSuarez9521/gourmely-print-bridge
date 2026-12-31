import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const root = new URL('../', import.meta.url);
const read = name => readFileSync(new URL(name, root), 'utf8').replace(/\r\n/g, '\n');

test('the rehearsal of the visit builds, signs and publishes nothing', () => {
  const yaml = read('.github/workflows/visit-lab.yml');
  assert.match(yaml, /on:\n  push:\n    branches: \[lab\/m649-visit\]\n\npermissions:\n  contents: read\n(?:  #.*\n)?  actions: read\n\njobs:/);
  assert.doesNotMatch(yaml, /secrets\.|^\s+environment:|: write|cargo|npm |rust-toolchain|release/im);
  assert.equal(yaml.match(/run-id: 52928447506/g).length, 2);
  for (const name of ['service-msi.yml', 'release.yml']) assert.doesNotMatch(read(`.github/workflows/${name}`), /m649-visit|ops\/visit/);
  const lab = read('ops/visit/lab.ps1');
  assert.match(lab, /GITHUB_REF -cne 'refs\/heads\/lab\/m649-visit'/);
  assert.match(lab, /throw "Not the approved package: \$name"/);
  const hashes = read('ops/visit/candidate.sha256');
  assert.match(hashes, /^dd004ebde30e04ab02e5bfd70e6614748644fffb4591ea0d26d0cbd0ae5b0b3b  service\.msi$/m);
  assert.equal(hashes.trim().split('\n').length, 8);
});

test('the scripts of the visit are plain, and say nothing of a shop', () => {
  for (const name of ['visita.sh', 'pb.sh', ...readdirSync(new URL('ops/visit/remoto', root)).map(file => `remoto/${file}`)]) {
    const text = read(`ops/visit/${name}`);
    assert.doesNotMatch(text, /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-|\bDAYANA\b|SoporteIA|pizza/i, name);
    // Windows PowerShell 5.1 reads a file without a mark in the old encoding.
    if (name.endsWith('.ps1')) assert.doesNotMatch(text, /[^\x00-\x7f]/, name);
  }
  // The command line of Windows ends at 8191 characters.
  for (const name of ['mirar-1', 'mirar-2']) assert.ok(read(`ops/visit/remoto/${name}.ps1`).length * 8 / 3 < 7900, name);
  const bash = spawnSync('bash', ['-n', fileURLToPath(new URL('ops/visit/visita.sh', root))]);
  if (!bash.error) assert.equal(bash.status, 0, String(bash.stderr));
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
