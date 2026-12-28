# Windows updater rehearsal

The branch workflow `service-update-lab.yml` runs only on pushes to
`lab/m649-updater-020` in this repository. Run
`node --test tests/update-lab.test.mjs` for the portable guard and evidence
checks. The Windows script refuses local execution.

The disposable worker creates two temporary Tauri key pairs. Only the trusted
public key enters the lab build. The worker rebuilds 0.2.0 (SCM supervisor and
initial engine), 0.2.1 (healthy) and 0.2.2 (unresponsive) separately. It uses
a synthetic paired station, an empty virtual queue and the [signed feed
format](signed-feed.md) under `C:\ProgramData\GourmelyPrintLabFeed`.
The virtual service account has read access to the feed, not the signing keys.
No installer, feed or binary is uploaded.

The expected sequence is a signed stop, a foreign manifest, a foreign image
inside a trusted manifest, an excluded station and a successful update.
The lab then looks for the unresponsive second slot and measures the time
until the first slot returns with a new PID. It checks the same healthy PID
and the recorded failure floor over two 18-second intervals, including a
higher signed sequence reoffering the failed version. The SCM supervisor
must remain the same throughout. The log reports observed intervals, not
a guarantee against future retries.

The lab uses a 12-second idle period and a simulated 04:00. It does not
establish production timing, a missed-window cold boot, an expired
certificate on Windows, a real network feed, a live station, physical
printing or MSI compatibility. It never submits a print job.
