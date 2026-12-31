import test, { before } from 'node:test';
import { strict as assert } from 'node:assert';
import { spawnSync } from 'node:child_process';
import { copyFileSync, mkdtempSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { verify } from '../ops/feed/minisign.mjs';
import { check, clearWaiting, current, highest, offers, stopAll } from '../ops/feed/offer.mjs';

const cwd = new URL('../', import.meta.url);
const work = mkdtempSync(join(tmpdir(), 'feed-'));
const image = Buffer.from('a pretend engine');
const A = '2af76e37-6db6-44ac-9f1e-08a098ac9cf5', B = '1af76e37-6db6-44ac-9f1e-08a098ac9cf5';
const NOW = 1_800_000_000, DAY = 86400;
const keys = {};

// The real signing tool with keys that exist only during this test.
const env = Object.fromEntries(Object.entries(process.env).filter(([k]) => !/^TAURI_/.test(k)));
const signer = (...args) => {
  const run = spawnSync(process.execPath, ['node_modules/@tauri-apps/cli/tauri.js', 'signer', ...args], { cwd, env, encoding: 'utf8' });
  assert.equal(run.status, 0, run.stderr);
};
const sign = (file, who = 'ours') => signer('sign', '-f', join(work, `${who}.key`), '--password=', file);
before(() => {
  for (const who of ['ours', 'other']) {
    signer('generate', '--ci', '--password=', '-w', join(work, `${who}.key`));
    keys[who] = readFileSync(join(work, `${who}.key.pub`), 'utf8');
  }
  writeFileSync(join(work, 'engine.exe'), image);
  sign(join(work, 'engine.exe'));
});

const order = extra => ({
  after: 4, now: NOW, weeks: 3, stations: [A, B], minimum: '0.2.0', version: '0.2.1',
  image, signature: readFileSync(join(work, 'engine.exe.sig'), 'utf8').trim(), ...extra,
});
function publish(texts, who = 'ours') {
  const folder = mkdtempSync(join(work, 'release-'));
  copyFileSync(join(work, 'engine.exe'), join(folder, 'service-x86_64.exe'));
  for (const text of texts) {
    const file = join(folder, `next-${String(JSON.parse(text).sequence).padStart(8, '0')}.json`);
    writeFileSync(file, text);
    sign(file, who);
  }
  return folder;
}

test('one approval keeps a stage open for weeks and every offer lasts seven days at most', () => {
  const list = offers(order()).map(t => JSON.parse(t));
  assert.deepEqual(list.map(o => o.sequence), [5, 6, 7]);
  for (const [i, offer] of list.entries()) {
    assert.equal(offer.expires_at - offer.issued_at, 7 * DAY);
    if (i) assert.ok(offer.issued_at < list[i - 1].expires_at, 'no day without an offer');
  }
  assert.deepEqual(list[0].stations, [B, A]);
});

test('a wrong list, version or length never becomes an offer', () => {
  for (const bad of [
    { stations: [] }, { stations: [A, A] }, { stations: [A.toUpperCase()] }, { stations: ['*'] },
    { stations: ['00000000-0000-0000-0000-000000000000'] }, { weeks: 0 }, { weeks: 5 }, { weeks: NaN },
    { version: '0.2.0' }, { version: '0.1.9' }, { version: '0.2.1-beta' }, { version: 'latest' }, { image: Buffer.alloc(0) },
  ]) assert.throws(() => offers(order(bad)), undefined, JSON.stringify(bad));
  assert.equal(offers(order({ minimum: '0.2.9', version: '0.2.10' })).length, 3);
});

test('the daily job shows the offer of the week, never an older one and never after a stop', () => {
  const folder = publish(offers(order()));
  const show = at => {
    const file = current(folder, at);
    if (file) copyFileSync(join(folder, file), join(folder, 'service.json'));
    return file && JSON.parse(readFileSync(join(folder, 'service.json'))).sequence;
  };
  assert.equal(show(NOW - 1), undefined);
  assert.equal(show(NOW), 5);
  assert.equal(show(NOW + DAY), undefined);
  assert.equal(show(NOW + 12 * DAY), 7);
  assert.equal(show(NOW + 6 * DAY), undefined, 'a wrong clock cannot go back');
  assert.equal(highest(folder), 7);
  const stop = JSON.parse(stopAll({ after: highest(folder), now: NOW }));
  assert.ok(stop.stopped && stop.sequence === 8);
  clearWaiting(folder);
  assert.deepEqual(readdirSync(folder).sort(), ['service-x86_64.exe', 'service.json']);
  assert.equal(current(folder, NOW + 20 * DAY), undefined);
});

test('a stop is above the offers of the coming weeks', () => {
  const folder = publish(offers(order()));
  assert.equal(JSON.parse(stopAll({ after: highest(folder), now: NOW })).sequence, 8);
});

test('nothing is published with another key, another engine or a changed byte', () => {
  const folder = publish(offers(order()));
  assert.equal(check(folder, keys.ours), 3);
  assert.throws(() => check(folder, keys.other), /another key/);
  assert.throws(() => check(publish(offers(order()), 'other'), keys.ours), /another key/);
  writeFileSync(join(folder, 'service-x86_64.exe'), 'another engine');
  assert.throws(() => check(folder, keys.ours), /another image/);
  const file = join(folder, 'next-00000005.json');
  const signature = readFileSync(`${file}.sig`, 'utf8');
  assert.throws(() => verify(Buffer.concat([readFileSync(file), Buffer.from(' ')]), signature, keys.ours), /does not match/);
  assert.throws(() => check(mkdtempSync(join(work, 'empty-')), keys.ours), /nothing to publish/);
});

test('the program itself accepts these exact offers', () => {
  // The Rust test reads this folder; without it, it uses its own fixture.
  const folder = publish([...offers(order({ weeks: 1, now: Math.floor(Date.now() / 1000) }))]);
  const run = spawnSync('cargo', ['test', '--locked', '--offline', '--manifest-path', 'src-tauri/Cargo.toml', '--test', 'feed_contract'], {
    cwd, encoding: 'utf8', env: { ...process.env, GOURMELY_FEED_FIXTURE: folder, GOURMELY_FEED_KEY: keys.ours.trim(), GOURMELY_FEED_STATION: A },
  });
  assert.equal(run.status, 0, run.stdout + run.stderr);
  assert.match(run.stdout, /1 passed/);
});
