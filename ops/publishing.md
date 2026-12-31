# Sign and update installed shops

Nothing here installs or publishes by itself. Two workflows, both stopped until
a person approves the environment `release`.

| Workflow | What it does | Who starts it |
|---|---|---|
| **Sign a proved candidate** (`release.yml`) | Takes the artifact of a green lab run, checks it, signs those same bytes, keeps them for 90 days. Publishes nothing. | a person |
| **Update the shops** (`service-feed.yml`) | Offers a signed engine to a list of stations, or stops everybody. | a person, or the merge of a new certificate |

A tag does nothing. `latest.json` and the latest release stay as they are: they
belong to 0.1.7, and `tests/release-guard.test.mjs` fails if anybody writes them
again. The feed is a prerelease because GitHub never shows one as «latest».

## Prepare GitHub once

The owner, or somebody with his permission. Today the key is a secret of the
whole repository, so a workflow in any branch can use it.

1. **Settings → Environments → New environment**, name `release`, **Configure
   environment**.
2. **Required reviewers**: tick it, add the owner's account, **Save protection
   rules**. Leave «Prevent self-review» off while one person does both.
3. Untick **Allow administrators to bypass configured protection rules**.
4. **Deployment branches and tags → Selected branches and tags → Add deployment
   branch or tag rule**: `main`. Add `lab/m649-combined` only to sign the first
   candidate before the merge, and remove it afterwards.
5. **Environment secrets → Add environment secret**, twice:
   `TAURI_SIGNING_PRIVATE_KEY` and `TAURI_SIGNING_PRIVATE_KEY_PASSWORD`. The
   owner pastes them from his own copy. GitHub does not show a saved secret.
6. **Environment variables → Add environment variable**: `FEED_STATIONS`, the
   station identifiers separated by spaces.
7. Run **Sign a proved candidate** once. Only when it is green: **Settings →
   Secrets and variables → Actions**, delete the two repository secrets with the
   same names.

**Before the definitive installation, confirm that the owner has a copy of that
key.** An installed 0.2.x trusts only the public half inside it (key
`e4ac95a8282c0670`). If the private half is lost, or if he prefers a new one
because the old one was visible to every branch, change it *before* the visit;
afterwards it takes another installer.

## Update

1. Push to `lab/m649-combined` and wait for the green run.
2. **Sign a proved candidate** with the number of that run and its commit. The
   summary shows version and hashes; compare them and approve. Until the merge
   to `main`: `gh workflow run release.yml --ref lab/m649-combined -f run_id=… -f commit=…`
3. **Update the shops → offer**, with the number of the signing run and **one
   station**. Approve. This one only runs from `main`.
4. Look at that station the next day: version, connection, papers. Then offer
   the same run to more stations. Every offer replaces the previous list.

One approval signs up to four weeks, one offer per week. A daily job without any
key puts the current one in place. When the last one expires nothing happens in
the shops: they keep their version.

**Stop everybody:** action `stop`, one approval. Computers read it within about
five minutes while they are on. It prevents new installations; it does not
remove an engine that is already working.

**Who did it:** the run keeps the person, the approval, the list and the exact
signed files for 90 days. The release keeps the current ones.

## A new certificate

`cert-renew.yml` opens a PR when 45 days are left (8 February 2027 for the one
that expires on 21 March). Merge it and approve the run that starts. The engine
is built, tested and offered to `FEED_STATIONS`. The workflows have to be in
`main` before that day.

## If something fails

| What | What the shop notices |
|---|---|
| GitHub down, feed deleted, no internet to GitHub | nothing; it prints and asks again in five minutes |
| A wrong or foreign signature, an older offer | nothing; the offer is refused |
| The new engine does not start or answer | it returns to the previous engine in less than a minute, and never tries that version again |
| It fails within its first 30 minutes | the same |
| It fails once after working longer | it restarts the same engine; the second failure goes back |
| Every engine fails | tries again for ever, waiting up to five minutes |

An update waits for its hours (03:00 to 12:00, or the missed-morning rules), ten
quiet minutes, no reservation and no recent job in our queues. See
[signed-feed.md](signed-feed.md). A shop updates the engine this way, not the
supervisor or the installer: see [decisions-0.2.md](decisions-0.2.md).

## What is still not proved

The lab uses a file instead of GitHub, and its own keys. The first real offer,
to one station, is the proof of the network part. Nothing has been signed with
the real key and `service-feed` does not exist yet.
