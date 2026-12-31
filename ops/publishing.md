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

| | State on 31 December 2026 |
|---|---|
| New signing key, `DEA28817609B5517` | **done**; the program trusts only this one |
| Environment `release`: the owner approves, only `main`, administrators cannot bypass | **done** |
| Both secrets of the new key inside `release` | **done** |
| The owner's second copy of the key, outside his computer | left |
| Variable `FEED_STATIONS` in `release` | left, before the first update |
| Rule for the branch `main` | left |
| Cloudflare token in its own environment | left |
| These workflows merged into `main` | left, before the first update and before 8 February 2027 |

### 1. The signing key

An installed 0.2.x trusts only the public half inside it, and changing it later
takes another installer in every shop. The key of 0.1.x
(`E4AC95A8282C0670`) could be read by any branch, so 0.2 has its own. **Only a
candidate built after that change may be installed.** `tests/signing-key.test.mjs`
fails if the key changes or if another one appears.

Left for the owner: a second copy of the encrypted private file **and** of its
password, outside this computer. If both are lost no shop can be updated again.
Nobody else needs them, and no agent may look for them, read them or print them.

The old repository secrets with the same names stay: installed 0.1.x trust that
key. The jobs that sign run inside `release`, whose secrets win over those of
the repository, and `ops/feed` checks every signature with the program's own key
before anything is published. A mistake there stops the run.

### 2. The protected environment

`release` only accepts `main`, so **nothing can be signed before the merge**.
Installing a candidate does not need a signature: compare its hashes with the
ones of the green run.

Both workflows read the environment first and stop if it asks nobody. Left:

1. **Settings → Environments → release → Environment variables → Add environment
   variable**: `FEED_STATIONS`, the station identifiers separated by spaces.
2. **Settings → Rules → Rulesets → New ruleset → New branch ruleset**. Name
   `main`, **Enforcement status: Active**, **Target branches → Add target →
   Include default branch**. Tick **Restrict deletions**, **Require a pull
   request before merging** and **Block force pushes**. Create it. A certificate
   merged there is offered to the shops, after the approval.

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
   summary shows version and hashes; compare them and approve.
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
