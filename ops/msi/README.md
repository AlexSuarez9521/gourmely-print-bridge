# Windows service MSI rehearsal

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
are `node --test tests/service-msi.test.mjs`.

`build.ps1 -Wix <tools-directory> -Exe <release-print-bridge.exe> -OutputDirectory <existing-directory>`
writes `service.msi`. Use only the Windows release binary. The product family
comes from `tauri inspect wix-upgrade-code`. The service runs with
`--service`; the Start menu shortcut passes no arguments and opens the viewer.
Setup refuses a running desktop. After SCM registration, setup runs
`service-transfer` before startup on upgrade. Only a fresh install gets
`service-provision`, which can create a missing directory. Its volume and
file ID are checkpointed before publication; a migration without the
original cashier checkpoint cannot silently uninstall. Removal stops the service, runs
`service-restore` and then removes the registration. Each transition queues
its inverse for MSI rollback. No station data belongs to the MSI file table.

Only the disposable hosted lab runs these packages. It checks a clean install,
crash recovery, refusal while 0.1.9 runs, upgrade with synthetic settings and
the time from service uninstall through healthy 0.1.9. It sends no jobs.
This is not a reboot, physical queue, fault-injected MSI rollback or unattended
update test. See [the separate ticket rehearsal](../service-lab.md).

References: [WiX major upgrades](https://docs.firegiant.com/wix3/howtos/updates/major_upgrade/),
[service registration and recovery](https://docs.firegiant.com/wix3/howtos/general/install_windows_service/),
[process detection](https://docs.firegiant.com/wix3/xsd/util/closeapplication/).
