# Windows service update feed

The service accepts a UTF-8 JSON object (64 KiB maximum) plus a detached
[Tauri signature](https://v2.tauri.app/plugin/updater/#signing-updates).
Sign the image first. Put the text of its `.sig` file in `signature`, then
sign the exact manifest bytes. Reformatting the JSON breaks the signature.
The release key stays in CI. The verifier uses the public key embedded in
the bridge. Each signature is base64 text, at most 4096 bytes.

Example offer (synthetic station, placeholder hash and signature):

```json
{
  "schema": 1,
  "sequence": 7,
  "issued_at": 1800000000,
  "expires_at": 1800003600,
  "stopped": false,
  "stations": ["2af76e37-6db6-44ac-9f1e-08a098ac9cf5"],
  "minimum_version": "0.2.0",
  "version": "0.2.1",
  "arch": "x86_64",
  "size": 12345678,
  "sha256": "<64 lowercase hex digits>",
  "signature": "<image.sig>"
}
```

Only listed stations can update. Use canonical lowercase UUIDs. The installed
version must be at least `minimum_version` and lower than `version`. Use stable
`major.minor.patch` versions. The signer attests the build architecture
(`x86_64`, `aarch64` or `x86`), version, exact byte count (1 to 128 MiB)
and SHA-256 of the same signed image. The verifier checks the signed metadata
and bytes; it does not infer a version from a filename or inspect PE resources.
The feed cannot supply URLs, paths, extra fields or command arguments.

To stop all stations, sign a new object with a higher sequence:

```json
{"schema":1,"sequence":8,"issued_at":1800000010,"expires_at":1800003610,"stopped":true}
```

Use Unix seconds, with expiry after issue and at most seven days later.
An offer expires at `expires_at`. Issue time may lead the local clock by
at most five minutes. Increment the positive sequence for every change,
including a stage expansion, renewal, stop or restart.

## Runtime contract

Persist the highest verified sequence and manifest SHA-256 together in
protected storage, even when stopped or outside the rollout. Only identical
bytes may repeat a sequence. A station cannot know about a stop it has
not received. Recheck a fresh feed before switching; if it cannot be read
or verified, continue printing on the current version. Keep the failed
version record separately so a new sequence cannot cause a retry loop.
Offline recovery must use a protected local record of the previous image.

## Update hours

The normal window runs from 03:00 up to 12:00 local time. After a missed
window the service has two more chances on that business day:

- Opening: the first 30 minutes after Windows boots or wakes, ending by
  17:30. As in the morning, the service and worker must have been running
  for ten minutes and the last print must be at least ten minutes old.
- Closing: from 22:30 up to 00:30 the next day. The worker must have been
  idle for 30 minutes. A 17:00 boot can therefore update at 17:10, or
  at 22:45 if the last print finished at 22:15. Polls are not exact timers.

The supervisor samples at startup and before each heartbeat, so the same
process can detect a full overnight sleep before replacing the last poll time. Windows
[uptime](https://learn.microsoft.com/en-us/windows/win32/api/sysinfoapi/nf-sysinfoapi-gettickcount64)
must place the boot after noon. If a hybrid startup retains older uptime,
Windows must independently report [a sleep and wake](https://learn.microsoft.com/en-us/windows/win32/api/powerbase/nf-powerbase-callntpowerinformation)
covering the entire 03:00 to noon window. The service compares both
with [interrupt time](https://learn.microsoft.com/en-us/windows/win32/api/realtimeapiset/nf-realtimeapiset-queryinterrupttime)
at startup. The previous protected heartbeat must be at most seven days
old, more than five minutes before 03:00 and, for a wake, no later than
the start of sleep. This establishes a missed service window, not continuous power
loss. A service restart alone, a first install without history, or a
resume without this evidence cannot open the extra windows.
A restart after staging keeps the previous engine and the failed-version
floor. No update needs to finish for printing to resume.

The production client checks the final HTTPS responses for the manifest
and signature. Each must carry one [Date](https://www.rfc-editor.org/rfc/rfc9110.html#section-6.6.1)
within two minutes of UTC. A stale cached response can defer the update.
Date never replaces the signature or its validity checks. UTC and uptime
must track monotonic elapsed time within two seconds. A local offset change
must match [Windows rules](https://learn.microsoft.com/en-us/windows/win32/api/timezoneapi/nf-timezoneapi-systemtimetotzspecificlocaltimeex)
at both instants. A verified change or overnight wake starts a fresh idle
wait. An unverified correction may require a service restart. The configured local time zone must be correct.
The accelerated file-backed lab build does not verify production timing.

## Held jobs during automatic engine updates

Neither the local nor the relay path may have pending work. That rule has
no timeout. A job already handed to Windows is different: the spooler
can keep it even when the engine is replaced.

* Before calling the spooler, the service marks the exact destination in
  the protected update directory. A zero-byte file holds only a timestamp;
  its name includes a digest of the queue name, not ticket or user data.
  A failed write blocks automatic handover for that worker, not printing.
* Look back seven days to cover a weekly shift. Enumerate installed names
  with [level 4](https://learn.microsoft.com/en-us/windows/win32/printdocs/printer-info-4)
  and query jobs only on marked, recent destinations. This can delay a
  switch for a different application's job on a shared queue. A renamed
  or removed printer is not the same destination. Old markers may remain
  on disk. This policy does not relax the MSI interlock.
* A pending job defers the switch for one hour from its Windows
  [submission time](https://learn.microsoft.com/en-us/windows/win32/printdocs/job-info-1).
  That is twice the longest quiet period, enough for two closing pauses
  without making a forgotten job a permanent veto. Require another
  observation at least a minute later even if already old. Count down
  monotonically after first sight; a missing or future submission gets
  the full hour. A new ID, submission, queue or page count is a new
  observation. Resuming a job or entering a new active phase starts
  a full hour even before the first completed page. If that phase
  stays frozen it still expires. Every job must clear this check.
* In **Windows Logs → Application**, filter source **GourmelyPrint**:
  **6520** means delayed; **6521** means jobs remain but no longer block
  an otherwise safe update. Check the paper and spooler before any manual
  reprint. Neither event confirms delivery. The text is in the event data
  even without a [registered message DLL](https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-registereventsourcew).
  Failure to report the overdue state is not permission to switch.

The supervisor rechecks the queues after staging with new work held
(two-second limit), as well as station, expiry, offer freshness and local
time. Unknown queue results do not authorize switching. An unresponsive
driver on a recently used queue can still prevent updates, not printing.
The updater never cancels, resends or removes a document.

## Local proof

With the repository dev dependencies and Rust dependencies already installed,
run `cargo test --locked --offline --manifest-path src-tauri/Cargo.toml --test update_policy`.
The test uses two disposable Tauri key pairs, synthetic image bytes and local
clock inputs. It does not install anything or exercise a Windows service.

## Windows service transport

The service reads from this fixed GitHub release asset directory:

```text
https://github.com/AlexSuarez9521/gourmely-print-bridge/releases/download/service-feed/
```

* `service.json` and `service.json.sig` are the signed offer or stop.
* `service-x86_64.exe`, `service-aarch64.exe` or `service-x86.exe` holds the
  image for the running bridge architecture. Set the manifest’s `arch`
  accordingly. The detached image signature goes inside the signed offer.

For a release, make the image available before the matching manifest and
signature. If the pair changes during a check, verification fails and the
service waits for the next poll. A stop needs only the new signed pair.

Requests bypass caches with a random query value and `Cache-Control:
no-cache, no-store`. The client allows one HTTPS redirect to
`release-assets.githubusercontent.com` on port 443. It rejects other
redirects and HTTP status codes other than 200. Time limits per asset
are 5 seconds to connect, 10 seconds per read and 90 seconds overall.
The size limits apply even without a Content-Length header.

Run `cargo test --locked --offline --manifest-path src-tauri/Cargo.toml --test update_feed`
for the loopback transport tests. They do not contact GitHub or establish
that a release has been published.

## Service handover

The MSI registers `--service` with Windows. Do not run `--engine` manually.
It is the service's private worker mode: session zero, the virtual service
account and the supervisor's inherited pipes are required. The supervisor
does not accept commands over HTTP. It polls every five minutes after the
previous check finishes. Network or spooler waits happen off the control
thread. A station with no verified update directory or no usable feed
continues printing; it cannot install an offer.

Both print paths stop taking new jobs only after the quiet and queue
checks pass. The worker holds a reservation through printing. The service
records the proposed version before retiring the current worker and never
starts the replacement until the previous process has exited. It checks
the replacement's version and control responses, including a second probe
after activation. It checks again every five seconds. A lost control
response retires the worker before fallback. This checks the process,
not paper delivery, relay connectivity, or the availability of a printer.

The protected update directory holds two signed engine slots and the
selection record. Recovery verifies the previous slot without network
access. The original MSI engine is the final fallback. This mechanism
updates the print engine, not the fixed supervisor, service registration
or its trusted key. A change to those still needs a separately authorized
installer plan.
