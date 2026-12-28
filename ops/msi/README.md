# Windows service MSI rehearsal

**Disposable Windows lab only.** This combined build on `lab/m649-combined`
is distinct from the earlier trial kit. Do not substitute its binary or
scripts for a supervised trial. The artifact is for lab verification only.
The immutable MSI supervisor runs as `NT SERVICE\GourmelyPrint` in session 0.
Its direct child, the same image with `--engine`, owns port 8181. The channel
checks both processes, the listener and the established peer before sending
any credential. It rejects downloaded slots, other owners or extra processes.
This check is local to this baseline rehearsal, not a restriction on normal
engine updates.

The lab kills the child first and expects the parent to replace it. It then
kills the parent and checks that the job removed the replacement before
checking SCM recovery. The supervisor allows one baseline replacement in
60 seconds. Repeated failure stops the service instead of retrying forever.
The engine's health response does not prove the supervisor can update.
For each paired service start, the lab checks for a fresh local heartbeat
before stopping anything. It waits up to 12 seconds for the asynchronous
poll while checking both processes. A missing or stale record is reported
separately from an invalid or unreadable record. This is a local write
before any network request, not evidence of a successful download.
With network egress blocked, stopped upgrade snapshots still compare
directory identity, permissions and stable state; only the heartbeat
timestamp may change. The lab parks both paired directories
before testing a fresh install. Signed downloads and fallback require the
[separate update rehearsal](../update-lab.md).

Before the Windows recovery steps, a Rust test validates the bundled pair
with its clock past expiry. It passes the resulting error to the local TLS
startup path and sends one synthetic job through the relay. A second
runtime reopens the same ledger and receives the same job. Both deliveries
must be acknowledged, but the in-memory print destination must receive
exactly one ticket. This test uses no printer or external station. It does
not change the system clock, reboot Windows, or test live relay connectivity.

The workflow checks the real service template before either Rust build. It
uses Tauri's bundle-only command with a throwaway stub in a separate target.
Only one candle.exe may exist under %LOCALAPPDATA%/tauri, with its linker
and extension. Both tools must have FileVersion 3.14.8722.0 (the banner differs). The short hosted job installs the inert 0.1.9 fixture, keeps its process
open and attempts the inert service MSI. It proves the installer guard only.
The full job builds both real packages even if that probe failed. It checks
the real paired desktop before and after the refusal, including PID, ACL,
settings, executable, service absence and local health. Exit 1603 alone
never passes: the first failed action must be BlockBusy with result 3.
A safe but unexplained refusal allows the remaining tests to report, not
a pass. Logs stay on the disposable runner. The summary reports encoding,
exclusive read attempts, known action names, error numbers and property
presence, not free text. Only after both jobs pass does CI upload service.msi
and SHA256SUMS, without keys, tickets, logs or station files. It does not
sign or publish a release. The portable contract tests
are `node --test tests/service-msi.test.mjs tests/trial-channel.test.mjs`.

`build.ps1 -Wix <tools-directory> -Exe <release-print-bridge.exe> -OutputDirectory <existing-directory>`
writes `service.msi`. Use only the Windows release binary. The product family
comes from `tauri inspect wix-upgrade-code`. The service runs with
`--service`; the Start menu shortcut passes no arguments and opens the viewer.
Setup refuses a running desktop. After SCM registration, setup runs
`service-transfer` before startup when moving from the legacy desktop. Only a fresh install gets
`service-provision`, which can create a missing directory. Its volume and
file ID are checkpointed before publication; a migration without the
original cashier checkpoint cannot silently uninstall. Removal stops the service, runs
`service-restore` and then removes the registration. Each transition queues
its inverse for MSI rollback. No station data belongs to the MSI file table.

Only the disposable hosted lab runs these packages. It checks a clean install,
crash recovery, refusal while 0.1.9 runs, upgrade with synthetic settings and
the time from service uninstall through healthy 0.1.9. The separate
trial-kit rehearsal within the same job submits a synthetic till ticket to
a disposable loopback receiver. It cannot prove a real reboot, physical
output, cashier login or an unattended updater. See also [the executable
handover rehearsal](../service-lab.md).

## Service upgrades (lab only)

The outgoing 0.2.0 MSI must already contain the upgrade-aware uninstall
conditions. Previous lab builds are not upgrade bases. Setup records its
product code under HKLM, outside the cashier identity checkpoint. A related
desktop alone never authorizes taking over a service. If a service exists,
the product code, service account and executable command must all match.
The preflight evaluates the linked condition with Windows Installer
[without changing machine state](https://learn.microsoft.com/en-us/windows/win32/msi/installer-openpackage)
and checks the action order before compiling the applications.

For both a migrated station and a fresh installation, the lab stops the
idle service, attempts a major upgrade with a [deferred failure](https://docs.firegiant.com/wix3/customactions/wixfailwhendeferred/),
checks rollback and tries again without the fault. The lab explicitly starts
the restored service if Windows left it stopped. This is not an updater test.
The private `next.msi` changes **only the package number** to 0.2.1 and
contains the test action. The embedded image and health version remain
0.2.0. Only the original 0.2.0 MSI is eligible for the lab artifact.
Ordinary uninstall still restores the original owner; removal [as part of
an upgrade](https://learn.microsoft.com/en-us/windows/win32/msi/upgradingproductcode)
must not do so.

References: [WiX major upgrades](https://docs.firegiant.com/wix3/howtos/updates/major_upgrade/),
[service registration and recovery](https://docs.firegiant.com/wix3/howtos/general/install_windows_service/),
[process detection](https://docs.firegiant.com/wix3/xsd/util/closeapplication/).
