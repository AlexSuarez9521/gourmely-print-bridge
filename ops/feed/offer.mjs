// What the computers in the shops read to update themselves. No key in here:
// this writes the exact bytes to sign and chooses which signed ones to show.
//
//   node ops/feed/offer.mjs offer <folder> <image> <version> <weeks>   (stations in STATIONS)
//   node ops/feed/offer.mjs stop <folder>
//   node ops/feed/offer.mjs check <folder>
//   node ops/feed/offer.mjs rotate <folder>
//
// <folder> holds the files of the release `service-feed`. A shop accepts an
// offer for seven days at most, so a stage that stays open for longer needs new
// signatures. They are all made on the day of the approval, one per week, and a
// daily job without any key puts the current one in place.
import { createHash } from 'node:crypto';
import { existsSync, readFileSync, readdirSync, rmSync, writeFileSync, copyFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { verify } from './minisign.mjs';

const DAY = 86400;
const need = (ok, why) => { if (!ok) throw new Error(why); };
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const stable = /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/;
const older = (a, b) => {
  const [x, y] = [a, b].map(v => v.split('.').map(Number));
  const at = [0, 1, 2].find(i => x[i] !== y[i]);
  return at !== undefined && x[at] < y[at];
};

export function offers({ after, now, weeks, stations, minimum, version, image, signature }) {
  need(Number.isInteger(weeks) && weeks >= 1 && weeks <= 4, 'between one and four weeks');
  need(stations.length > 0 && stations.every(s => uuid.test(s) && !/^[0-]+$/.test(s)), 'stations: canonical identifiers only');
  need(new Set(stations).size === stations.length, 'a station is repeated');
  need(stable.test(version) && stable.test(minimum) && older(minimum, version), 'the version must be newer than the minimum');
  need(image.length > 0 && image.length <= 128 * 1024 * 1024, 'unexpected image size');
  return Array.from({ length: weeks }, (_, week) => {
    // One day of overlap: a computer polls a few times a day.
    const issued = now + week * 6 * DAY;
    const text = JSON.stringify({
      schema: 1, sequence: after + 1 + week, issued_at: issued, expires_at: issued + 7 * DAY, stopped: false,
      stations: [...stations].sort(), minimum_version: minimum, version, arch: 'x86_64',
      size: image.length, sha256: createHash('sha256').update(image).digest('hex'), signature,
    });
    need(text.length <= 64 * 1024, 'too many stations in one offer');
    return text;
  });
}

export const stopAll = ({ after, now }) =>
  JSON.stringify({ schema: 1, sequence: after + 1, issued_at: now, expires_at: now + 7 * DAY, stopped: true });

const waiting = /^next-(\d{8})\.json$/;
const name = sequence => `next-${String(sequence).padStart(8, '0')}.json`;
const parse = (folder, file) => JSON.parse(readFileSync(join(folder, file), 'utf8'));

// Also counts the ones still waiting: a stop must be above all of them.
export function highest(folder) {
  const files = readdirSync(folder).filter(f => f === 'service.json' || waiting.test(f));
  return Math.max(0, ...files.map(f => parse(folder, f).sequence));
}

// The newest signed offer whose week has started. Never goes backwards.
export function current(folder, now) {
  const shown = existsSync(join(folder, 'service.json')) ? parse(folder, 'service.json').sequence : 0;
  return readdirSync(folder).filter(f => waiting.test(f) && existsSync(join(folder, `${f}.sig`)))
    .map(file => ({ file, ...parse(folder, file) }))
    .filter(o => o.sequence > shown && o.issued_at <= now && o.expires_at > now)
    .sort((a, b) => b.sequence - a.sequence)[0]?.file;
}

export function clearWaiting(folder) {
  for (const f of readdirSync(folder)) if (/^next-\d{8}\.json(\.sig)?$/.test(f)) rmSync(join(folder, f));
}

const publicKey = () => JSON.parse(readFileSync(new URL('../../src-tauri/tauri.conf.json', import.meta.url), 'utf8')).plugins.updater.pubkey;

export function check(folder, key = publicKey()) {
  const text = file => readFileSync(join(folder, file));
  const manifests = readdirSync(folder).filter(f => f === 'service.json' || waiting.test(f));
  need(manifests.length > 0, 'nothing to publish');
  for (const file of manifests) {
    verify(text(file), text(`${file}.sig`).toString(), key);
    const offer = parse(folder, file);
    if (offer.stopped) continue;
    const image = text('service-x86_64.exe');
    need(createHash('sha256').update(image).digest('hex') === offer.sha256 && image.length === offer.size, `${file}: another image`);
    verify(image, offer.signature, key);
  }
  return manifests.length;
}

function main([action, folder, ...rest]) {
  const now = Math.floor(Date.now() / 1000);
  const after = highest(folder);
  if (action === 'offer') {
    const [image, version, weeks] = rest;
    const texts = offers({
      after, now, weeks: Number(weeks), version, minimum: '0.2.0',
      stations: (process.env.STATIONS ?? '').split(/[\s,]+/).filter(Boolean),
      image: readFileSync(image), signature: readFileSync(`${image}.sig`, 'utf8').trim(),
    });
    clearWaiting(folder);
    copyFileSync(image, join(folder, 'service-x86_64.exe'));
    texts.forEach((text, i) => writeFileSync(join(folder, name(after + 1 + i)), text));
    console.log(`${version} for ${JSON.parse(texts[0]).stations.length} station(s), ${texts.length} week(s), from sequence ${after + 1}`);
  } else if (action === 'stop') {
    clearWaiting(folder);
    writeFileSync(join(folder, name(after + 1)), stopAll({ after, now }));
    console.log(`stop for everybody, sequence ${after + 1}`);
  } else if (action === 'check') {
    console.log(`${check(folder)} signed file(s) verified with the key inside the program`);
  } else if (action === 'rotate') {
    const file = current(folder, now);
    if (file) {
      copyFileSync(join(folder, file), join(folder, 'service.json'));
      copyFileSync(join(folder, `${file}.sig`), join(folder, 'service.json.sig'));
    }
    console.log(file ? `now showing ${file}` : 'nothing to change');
  } else throw new Error('offer, stop, check or rotate');
}

if (process.argv[1] === fileURLToPath(import.meta.url)) main(process.argv.slice(2));
