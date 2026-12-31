import test from 'node:test';
import { strict as assert } from 'node:assert';
import { readdirSync, readFileSync } from 'node:fs';

const dir = new URL('../.github/workflows/', import.meta.url);
const flows = Object.fromEntries(readdirSync(dir).filter(f => f.endsWith('.yml'))
  .map(f => [f, readFileSync(new URL(f, dir), 'utf8').replaceAll('\r\n', '\n')]));
// Comments explain the past; only what runs counts.
const code = text => text.replace(/^\s*#.*$/gm, '').replace(/\s# .*$/gm, '');
const jobs = text => code(text).split(/\njobs:\n/)[1].split(/\n(?=  [\w-]+:\n)/);

test('no tag, no action and no command can publish what 0.1.x reads as an update', () => {
  for (const [name, text] of Object.entries(flows)) {
    const live = code(text);
    assert.doesNotMatch(live, /^\s+tags:/m, `${name}: a tag must not start anything`);
    assert.doesNotMatch(live, /latest\.json|action-gh-release|GourmelyPrint-Bridge-setup\.msi(?!' -OutFile)|releases\/latest/, name);
    assert.doesNotMatch(live, /--latest(?!=false)|make_latest|--draft=false/, name);
    for (const line of live.match(/gh release (create|upload|edit|delete)[^\n]*/g) ?? []) {
      assert.match(line, /^gh release (create|upload|delete-asset) service-feed /, `${name}: ${line}`);
    }
    for (const line of live.match(/gh release create[^\n]*/g) ?? []) assert.match(line, /--prerelease --latest=false/, name);
  }
});

test('only the service package is built; the desktop package stays in the lab as the old version', () => {
  for (const [name, text] of Object.entries(flows)) {
    const live = code(text);
    if (!/tauri (-- )?build|--bundles/.test(live)) continue;
    assert.ok(['service-msi.yml', 'windows-lab.yml'].includes(name), `${name} builds a desktop package`);
    assert.doesNotMatch(live, /secrets\.|contents: write/, name);
  }
});

test('the key is only named in a job that waits for a person', () => {
  let guarded = 0;
  for (const [name, text] of Object.entries(flows)) {
    for (const job of jobs(text)) {
      if (!/TAURI_SIGNING_PRIVATE_KEY/.test(job)) continue;
      guarded++;
      assert.match(job, /\n    environment: release\n/, name);
      assert.doesNotMatch(job, /contents: write|cargo |npm run|npm ci(?! --ignore-scripts)|echo[^\n]*SIGNING/, `${name}: the key next to a build`);
    }
  }
  assert.equal(guarded, 2);
  // Nothing outside the two known workflows, not even in a comment.
  assert.deepEqual(Object.keys(flows).filter(f => /secrets\.TAURI/.test(flows[f])).sort(), ['release.yml', 'service-feed.yml']);
});

test('what is signed is what the lab proved, byte for byte', () => {
  const text = code(flows['release.yml']);
  assert.match(text, /^on:\n  workflow_dispatch:\n/m);
  assert.doesNotMatch(text, /write|push:|schedule/);
  assert.match(text, /\.path == "\.github\/workflows\/service-msi\.yml" and \.conclusion == "success"\s+and \.head_sha == \$c/);
  assert.match(text, /sha256sum --check --strict SHA256SUMS/);
  assert.match(code(flows['service-msi.yml']), /name: definitive-candidate/);
});

test('the shops are only updated from main, and a new certificate needs one approval', () => {
  const text = code(flows['service-feed.yml']);
  assert.match(text, /paths: \["src-tauri\/certs\/fullchain\.pem"\]/);
  const [sign, publish] = ['sign', 'publish'].map(id => jobs(text).find(job => job.startsWith(`  ${id}:`)));
  for (const job of [sign, publish]) assert.match(job, /github\.ref == 'refs\/heads\/main'/);
  assert.doesNotMatch(publish, /environment:|secrets\./);
  // The engine must be there before the offer that names it.
  assert.match(publish, /for file in service-x86_64\.exe next-\*\.json next-\*\.sig service\.json\.sig service\.json;/);
  assert.match(publish, /offer\.mjs check feed/);
});
