# Disposable Windows lab

This branch is not releasable. A push to `lab/windows` on the upstream repository starts the workflow. Only the owner or authorized lead may publish it. Check `git diff --name-only release/v0.1.8 lab/windows` before launch. Only this document, the lab workflow, script and test may differ; corrections can be cherry-picked, so do not use ancestry as proof. Run normal CI separately on the exact release branch. No tag, release, signing credentials, production account or real printer is needed.

The job builds a temporary MSI without updater signatures. It compares the published 0.1.7 asset with the digest in that release's API response (transport integrity, not independent publisher authentication). It needs an unused worker, the Generic / Text Only driver, a functioning Spooler and the original installed executable path. It installs 0.1.7, upgrades in place and removes only its test candidate before reinstalling 0.1.7. A five-minute rollback is a failure. The test ends the disposable processes; it does not rehearse operator interaction or a graceful tray exit.

At each startup it checks real TLS on loopback, version, paired flag, local ledger, config bytes and access controls. The randomly generated pairing points at a closed loopback port, not a functioning relay. No interactive Windows session may be available: a security warning makes the run fail even when the other checks passed. Never bypass that warning. Do not substitute a debug build, injected SID, expired certificate or disabled trust checks.

A paused RAW queue feeds a loopback TCP listener. The same document must survive a service restart in the same bridge process. The receiver must see the marker exactly once, with no new output in a five-second window after a replay using the same intent. This is not evidence about physical output or later driver retries.

Artifacts expire after seven days. `windows-rehearsal` contains only `summary.json`, including failures when the summary exists. Only after the entire rehearsal and summary upload succeed, `windows-tested-msi` retains exactly `GourmelyPrint-Bridge-0.1.8.msi`. The runner moves the sole build to that fixed path **before** installing it, denies writes during rehearsal, and compares its name, byte count and SHA-256 after rollback. There is no second build, release, tag or updater publication. As with any artifact on a public repository, do not treat the package as private.

Use both artifacts from the same successful run and attempt. Check `revision` against the intended lab head, the recorded rollback time, and `candidateName`, `candidateSizeBytes` and `candidateSha256` against the extracted MSI, not the ZIP. Check the separately published previous installer against `rollbackSha256` and its release digest. This does not authenticate the publisher. Do not upload logs, configuration, standalone keys, certificates or print data. Missing results mean no proof.

The runner depends on its network connection. No real cut, forced disconnect or reboot runs here: those need a separate isolated VM, independent console and observer. Pinning the HTTPS transport tests the connection without DNS but **not** browser name resolution while offline.

Local contracts: `node --test tests/windows-lab.test.mjs` (PowerShell 7 required). Do not run the action script on a workstation.
