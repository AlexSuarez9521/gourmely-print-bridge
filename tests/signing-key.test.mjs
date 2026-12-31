import test from 'node:test';
import { strict as assert } from 'node:assert';
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { keyId, verify } from '../ops/feed/minisign.mjs';

const cwd = new URL('../', import.meta.url);
const read = path => readFileSync(new URL(path, cwd), 'utf8');
const { pubkey } = JSON.parse(read('src-tauri/tauri.conf.json')).plugins.updater;

// An installed 0.2.x trusts this key and no other, for ever. Changing it means
// a visit to every shop, so it does not change by accident.
test('0.2 trusts the signing key made for it on 31 December 2026', () => {
  assert.equal(keyId(pubkey), 'DEA28817609B5517');
});

// The key of 0.1.x could be read from any branch. A real file signed with it,
// the published 0.1.7, must be refused by this program.
test('what the key of 0.1 signed is refused', () => {
  const signature = 'dW50cnVzdGVkIGNvbW1lbnQ6IHNpZ25hdHVyZSBmcm9tIHRhdXJpIHNlY3JldCBrZXkKUlVSd0Jpd29xSldzNUVYcDB4TGszVmcydWdpNWo2QTZsU0tCQ09tZjU0ZE5WaitqYTZCdytocVgzUGFYVUliT1ZacmhGYktjUWhqemI5NHQwZUhadU9vMVZxS3hHbjhIMmcwPQp0cnVzdGVkIGNvbW1lbnQ6IHRpbWVzdGFtcDoxNzkyMzI4MDc1CWZpbGU6R291cm1lbHlQcmludCBCcmlkZ2VfMC4xLjdfeDY0X2VzLUVTLm1zaQp6aUEvaDIvSkhTY1UzMFJWQVh1a1BsYktEUDExeldjWi9kYmhRUUZTUTdpbmYrdWJsTzl0RngvQU5IaU5HblB1TWNIQmt0czJWMVlxRUhOdmZVT2hDQT09Cg==';
  assert.throws(() => verify(Buffer.from('any file'), signature, pubkey), /signed with another key/);
});

test('every place that trusts a key reads that one, and only rehearsals bring their own', () => {
  const files = execFileSync('git', ['ls-files'], { cwd, encoding: 'utf8' }).split('\n')
    .filter(f => /\.(rs|ts|mjs|ps1|yml|json|html|py)$/.test(f) && f !== 'package-lock.json');
  // Any embedded key starts like this once it is in base64.
  const embedded = files.filter(f => /dW50cnVzdGVkIGNvbW1lbnQ6IG1pbmlzaWduIHB1YmxpYyBrZXk/.test(read(f)));
  assert.deepEqual(embedded.filter(f => f !== 'tests/signing-key.test.mjs'), ['src-tauri/tauri.conf.json']);
  // The service takes it from there; the other branch only exists in the lab build.
  const poll = read('src-tauri/src/service_poll.rs');
  assert.match(poll, /#\[cfg\(not\(feature = "service-lab"\)\)\]\s+\{\s+let config[^}]+include_str!\("\.\.\/tauri\.conf\.json"\)[^}]+\/plugins\/updater\/pubkey/);
  for (const file of ['ops/feed/offer.mjs', 'ops/feed/verify.mjs']) assert.match(read(file), /tauri\.conf\.json/);
  assert.doesNotMatch(read('.github/workflows/service-msi.yml'), /service-lab[^.]|GOURMELY_LAB_PUBLIC_KEY/);
});
