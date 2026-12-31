// Where does this engine come from? Read by a person before the approval.
//   node ops/feed/provenance.mjs <run.json> <owner/repo> <environment.json>
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const need = (ok, why) => { if (!ok) throw new Error(why); };

// Only the whole Windows rehearsal, green, started by a push to its own branch
// of this repository. Returns the commit that was tested.
export function testedCommit(run, repository) {
  need(run.path === '.github/workflows/service-msi.yml', 'not a run of the Windows rehearsal');
  need(run.repository?.full_name === repository && run.head_repository?.full_name === repository, 'a run of another repository');
  need(run.event === 'push' && run.head_branch === 'lab/m649-combined', 'a run of another branch');
  need(run.status === 'completed' && run.conclusion === 'success', 'the rehearsal is not green');
  need(/^[0-9a-f]{40}$/.test(run.head_sha), 'no commit');
  return run.head_sha;
}

// GitHub creates a missing environment without any protection when a job names
// it. This runs before that job.
export function needsApproval(environment) {
  const rule = environment?.protection_rules?.find(r => r.type === 'required_reviewers');
  need(rule?.reviewers?.length > 0, 'the environment «release» does not exist or does not ask anybody: see ops/publishing.md');
  need(environment.deployment_branch_policy, 'the environment «release» accepts any branch: see ops/publishing.md');
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const [run, repository, environment] = process.argv.slice(2);
  needsApproval(JSON.parse(readFileSync(environment, 'utf8')));
  console.log(testedCommit(JSON.parse(readFileSync(run, 'utf8')), repository));
}
