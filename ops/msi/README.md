# Windows service MSI rehearsal

The workflow checks the real service template before either Rust build. It
uses Tauri's bundle-only command with a throwaway stub in a separate target.
Only one candle.exe may exist under %LOCALAPPDATA%/tauri, with its linker
and extension. Both tools must have FileVersion 3.14.8722.0 (the banner differs). The stub MSI stays in that
scratch directory and is never installed. A separate build produces the two
real packages, then runs the handover tests. Only after a successful return does CI upload the tested service.msi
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
