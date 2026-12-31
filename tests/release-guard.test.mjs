import test from 'node:test';
import { strict as assert } from 'node:assert';
import { readdirSync, readFileSync } from 'node:fs';
import { needsApproval, testedCommit } from '../ops/feed/provenance.mjs';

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
  assert.match(text, /provenance\.mjs run\.json "\$GITHUB_REPOSITORY" environment\.json\)" = "\$COMMIT"/);
  assert.match(text, /sha256sum --check --strict SHA256SUMS/);
  assert.match(code(flows['service-msi.yml']), /name: definitive-candidate/);
});

test('the shops are only updated from main, and a new certificate needs one approval', () => {
  const text = code(flows['service-feed.yml']);
  assert.match(text, /paths: \["src-tauri\/certs\/fullchain\.pem"\]/);
  const [sign, publish] = ['sign', 'publish'].map(id => jobs(text).find(job => job.startsWith(`  ${id}:`)));
  const inspect = jobs(text).find(job => job.startsWith('  inspect:'));
  for (const job of [inspect, publish]) assert.match(job, /github\.ref == 'refs\/heads\/main'/);
  assert.match(sign, /needs\.inspect\.result == 'success'/);
  assert.match(text, /\n  lab:\s+if: github\.event_name == 'push'\s+uses: \.\/\.github\/workflows\/service-msi\.yml\n/);
  assert.doesNotMatch(publish, /environment:|secrets\./);
  // The engine must be there before the offer that names it.
  assert.match(publish, /for file in service-x86_64\.exe next-\*\.json next-\*\.sig service\.json\.sig service\.json;/);
  assert.match(publish, /offer\.mjs check feed/);
});

test('an engine only comes from a green rehearsal of this repository and its branch', () => {
  const repo = 'AlexSuarez9521/gourmely-print-bridge', sha = 'a'.repeat(40);
  const good = { path: '.github/workflows/service-msi.yml', event: 'push', head_branch: 'lab/m649-combined', head_sha: sha,
    status: 'completed', conclusion: 'success', repository: { full_name: repo }, head_repository: { full_name: repo } };
  assert.equal(testedCommit(good, repo), sha);
  for (const bad of [
    { path: '.github/workflows/release.yml' }, { path: '.github/workflows/service-msi.yml@main' }, { event: 'pull_request' }, { event: 'workflow_dispatch' },
    { head_branch: 'lab/other' }, { head_branch: 'main' }, { status: 'in_progress', conclusion: null }, { conclusion: 'failure' }, { conclusion: 'cancelled' },
    { head_repository: { full_name: 'someone/gourmely-print-bridge' } }, { head_repository: null }, { repository: { full_name: 'x/y' } }, { head_sha: 'main' },
  ]) assert.throws(() => testedCommit({ ...good, ...bad }, repo), undefined, JSON.stringify(bad));
});

test('nothing reaches the key while the environment does not ask a person', () => {
  const rule = { type: 'required_reviewers', reviewers: [{ type: 'User' }] };
  needsApproval({ protection_rules: [rule], deployment_branch_policy: { custom_branch_policies: true } });
  for (const bad of [{}, { protection_rules: [] }, { protection_rules: [{ type: 'branch_policy' }], deployment_branch_policy: {} },
    { protection_rules: [{ ...rule, reviewers: [] }], deployment_branch_policy: {} }, { protection_rules: [rule], deployment_branch_policy: null }]) {
    assert.throws(() => needsApproval(bad), /publishing\.md/);
  }
  for (const name of ['release.yml', 'service-feed.yml']) {
    const [inspect, sign] = ['inspect', 'sign'].map(id => jobs(flows[name]).find(job => job.startsWith(`  ${id}:`)));
    assert.match(inspect, /environments\/release" > environment\.json/, name);
    assert.match(inspect, /GITHUB_STEP_SUMMARY/, name);
    assert.doesNotMatch(inspect, /secrets\./, name);
    assert.match(sign, /\n    needs: inspect\n/, name);
    // What is signed is what the summary showed, from this same run.
    assert.doesNotMatch(sign, /run-id:/, name);
  }
});

test('the DNS token is gone before the code of others runs', () => {
  const steps = code(flows['cert-renew.yml']).split(/\n      - /).slice(1);
  const at = pattern => steps.findIndex(step => pattern.test(step));
  assert.match(code(flows['cert-renew.yml']), /\n    environment: certificate\n/);
  assert.ok(at(/dns-cloudflare-credentials/) < at(/Forget the Cloudflare token/));
  assert.ok(at(/Forget the Cloudflare token/) < at(/peter-evans/));
  for (const [name, text] of Object.entries(flows)) assert.doesNotMatch(code(text), /if \[ "\$\{\{ inputs/, name);
});
