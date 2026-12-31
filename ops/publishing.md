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

Only the owner, or somebody with his permission. In this order.

### 1. A new signing key, before the first definitive 0.2.0

An installed 0.2.x trusts only the public half inside it, and changing it later
takes another installer. The current key (`e4ac95a8282c0670`) has been readable
by any branch of this repository, and no shop has 0.2.0 yet, so this is the free
moment. On the owner's own computer, not in a shared session and not by an agent:

1. In a copy of this repository: `npm ci --ignore-scripts`
2. `npx tauri signer generate -w "$HOME/gourmelyprint-0.2.key"`
   It asks for a password twice. Use a long one from the password manager. It
   writes `gourmelyprint-0.2.key` (private) and `gourmelyprint-0.2.key.pub`.
3. Save the private file **and** its password in the password manager, and one
   more copy outside this computer. Without them no shop can be updated again.
4. Send only the content of the `.pub` file. It goes in
   `src-tauri/tauri.conf.json`, `plugins.updater.pubkey`, in a commit of its own.
5. Check that both halves belong together, from the copy with that commit:
   `echo test > /tmp/t && npx tauri signer sign -f "$HOME/gourmelyprint-0.2.key" /tmp/t && node ops/feed/verify.mjs /tmp/t`
   It must answer `verified`.
6. Push to `lab/m649-combined`. **Only the candidate of that run may be
   installed**: an earlier one carries the old key.
7. Delete the private file from the computer after step 2 below. Keep the old
   key too: 0.1.x still trusts it, although nothing is published for 0.1.x.

### 2. The protected environment

Until it exists the two workflows refuse to continue. GitHub creates a missing
environment **without** protection when a job names it, so create it first.

1. **Settings → Environments → New environment**, name `release`, **Configure
   environment**.
2. **Required reviewers**: tick it, add the owner's account, **Save protection
   rules**. Leave «Prevent self-review» off while one person does both.
3. Untick **Allow administrators to bypass configured protection rules**.
4. **Deployment branches and tags → Selected branches and tags → Add deployment
   branch or tag rule**: `main`. Add `lab/m649-combined` only to sign before the
   merge, and remove it afterwards.
5. **Environment secrets → Add environment secret**, twice, with the **new** key:
   `TAURI_SIGNING_PRIVATE_KEY` (the whole content of the private file) and
   `TAURI_SIGNING_PRIVATE_KEY_PASSWORD`.
6. **Environment variables → Add environment variable**: `FEED_STATIONS`, the
   station identifiers separated by spaces.
7. **Settings → Secrets and variables → Actions**: delete the two repository
   secrets with the same names.
8. **Settings → Branches → Add branch ruleset** for `main`: require a pull
   request, block force pushes. A new certificate reaches the shops from there.

### 3. The Cloudflare token

Cloudflare cannot limit a token to one record: the smallest scope that can
answer the challenge is **DNS: Edit on the whole zone** `busticco.com`, and that
also allows changing where the API of every shop points. The [request for smaller
scopes](https://community.cloudflare.com/t/restrict-scope-api-tokens-to-a-subdomain/156702)
has been open since 2020. So the token is limited by zone, by time and by who
can read it:

1. Cloudflare, profile icon → **Settings → API credentials → API tokens →
   Create token → Start from scratch**.
2. Policy **Zone**, scope: only the zone `busticco.com`. Permissions: **DNS:
   Edit** and **Zone: Read**, nothing else.
3. **Token expiration: 1 year**, with a reminder. No IP filter: GitHub's machines
   change address.
4. GitHub, **Settings → Environments → New environment**, name `certificate`.
   No reviewers, because it runs alone every Monday. **Deployment branches:
   selected, only `main`**. Add the secret `CLOUDFLARE_DNS_API_TOKEN` there.
5. Delete the repository secret with that name, and then the old token in
   Cloudflare (**API tokens → … → Delete**).
6. Actions → **Cert Renewal → Run workflow** with `dry_run` = `true`. Green means
   that the new token works; no certificate is issued.

Better later: put a second, empty domain in Cloudflare, point
`_acme-challenge.localhost.gourmelyhub.busticco.com` to it with a CNAME, and give
the token only that domain. [Let's Encrypt
allows it](https://letsencrypt.org/docs/challenge-types/). It needs another
program than certbot's Cloudflare plugin, which writes in the original zone.

## Update

1. Push to `lab/m649-combined` and wait for the green run.
2. For the installer itself, **Sign a proved candidate** with that number and
   its commit; updates do not need it. The
   summary shows version and hashes; compare them and approve. Until the merge
   to `main`: `gh workflow run release.yml --ref lab/m649-combined -f run_id=… -f commit=…`
3. **Update the shops → offer**, with the number of the **rehearsal** run and
   **one station**. The summary shows commit, version, engine hash, stations and
   run. Compare them and approve. It only accepts a green run of
   `lab/m649-combined` in this repository, and only runs from `main`.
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
that expires on 21 March). Merge it and approve the run that starts. The whole
Windows rehearsal runs with the new certificate, and then the same offer goes to
`FEED_STATIONS`. The workflows have to be in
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
