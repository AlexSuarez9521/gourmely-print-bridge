# Windows updater rehearsal

A push to `lab/m649-combined` runs the installer and trial kit together
with the updater. The [local workflow call](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax#jobsjob_iduses)
uses the same commit on a fresh Windows VM. The updater no longer has
an independent push trigger. Run
`node --test tests/update-lab.test.mjs` for the portable guard and evidence
checks. The Windows script refuses local execution.

The disposable worker creates two temporary Tauri key pairs. Only the trusted
public key enters the lab build. The worker rebuilds 0.2.0 (SCM supervisor and
initial engine), 0.2.1 (healthy), 0.2.2 (unresponsive) and 0.2.3 (healthy) separately. It uses
a synthetic paired station, disposable loopback queues and the [signed feed
format](signed-feed.md) under `C:\ProgramData\GourmelyPrintLabFeed`.
The virtual service account has read access to the feed, not the signing keys.
This job uploads nothing. Only the installer job may retain its lab MSI
and checksum, after every job has passed. The fault-injected engine and
temporary signing keys never belong in that package.

The expected sequence is a signed stop, a foreign manifest, a foreign image
inside a trusted manifest, an excluded station and a successful update.
For the same station the lab publishes the next image under a signed pause.
It verifies the persisted sequence and digest and the unchanged running
engine, then resumes by signing the same version with a higher sequence.
The lab looks for the unresponsive second slot and measures the time
until the first slot returns with a new PID. It checks the same healthy PID
and the recorded failure floor over two 18-second intervals, including a
higher signed sequence reoffering the failed version. The SCM supervisor
must remain the same throughout. It then offers the old signed manifest
and signature byte for byte. The higher floor and engine must not change. The log reports observed intervals, not
a guarantee against future retries.

Before the first successful switch, hold one unrelated document on
a paused virtual queue. Require no deferral, no output and the original
job intact. After recovery and replay refusal, the verified engine accepts
a numbered synthetic WSS ticket on a second paused queue. Sequence 9
must leave the original PID and trial floor in place with event 6520,
then log 6521 before the healthy 0.2.3 worker starts. Both IDs and
submission times must survive. No queue resumes; the VM is disposable.
The lab compresses the hour to 30 seconds and minimum observation to
three seconds. Rust tests exercise production intervals using synthetic
times. Neither is proof of a real printer or a physical ticket.

If the 90-second wait expires, the run still fails. Its final sample reports
the supervisor, listener, expected engine health, update record, positive
heartbeat and matching signed sequence plus digest separately. A sample
is not evidence of continuous availability or a fresh heartbeat.
`unknown` means that particular observation failed.

Before building the three engines, the Windows test compares the short
migration pin and the service's runtime directory pin on the same volume.
The old result is diagnostic only. The runtime pin must deny renaming the
root while permitting first and subsequent heartbeat publication, feed
persistence and staging an inert slot. After it closes, the rename must
succeed. This is a filesystem check under the runner account, not proof
of success under the service account. The signed exercise still follows.

Only the Windows `service-lab` build reports fixed stage IDs 6490–6516
to the local Application log (source `GourmelyUpdaterLab`). It passes
a numeric category for a Windows error when available, zero otherwise.
Each refusal requires a heartbeat newer than the post-publication sample
and an Application event from GourmelyUpdaterLab with a newer record ID.
The required event is 6514 for replay, 6515 for a foreign manifest signature
and 6516 for a foreign image signature. An unavailable log fails the check.
Stages 6510–6513 separate temporary creation, writing, flushing and
replacement. Windows [error 32](https://learn.microsoft.com/en-us/windows/win32/debug/system-error-codes--0-499-)
means a sharing violation, not which handle conflicted.
The [event source](https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-registereventsourcew)
is not installed. The runner reads distinct codes since startup, newest
first, and never prints event messages or station data. Stages can
include earlier intentional rejections. A missing event is not proof of
success. No event or sample substitutes for the signed record or changes
an update decision.

The lab uses a 12-second idle period and a simulated 04:00. It does not
establish production timing, a missed-window cold boot, an expired
certificate on Windows, a real network feed, a live station, physical
printing or MSI compatibility. It never submits a print job.
