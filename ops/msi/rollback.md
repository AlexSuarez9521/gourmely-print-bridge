# Recover the installed service after a failed major upgrade

The installed MSI must already include `RestartPreviousService`. An incoming
package cannot retrofit that action into an earlier cached MSI.

1. Keep the service running. Before checking live processes, refuse a service
   upgrade if Windows reports [disabled rollback](https://learn.microsoft.com/en-us/windows/win32/msi/rollbackdisabled)
   or the invocation sets [DISABLEROLLBACK](https://learn.microsoft.com/en-us/windows/win32/msi/-disablerollback).
   Without rollback, Windows cannot run the outgoing recovery action.
   `BlockBusy` protects fresh and desktop installs.
   After checking service ownership, the new MSI runs its embedded read-only
   guard before `InstallValidate`. It requires the running SCM supervisor and
   one engine, both in session zero under the service SID. A viewer, another
   bridge, busy or unknown queues, or an eight-second timeout abort setup.
   Jobs that nobody has touched for an hour do not count as busy.
   [Process enumeration](https://learn.microsoft.com/en-us/windows/win32/api/wtsapi32/nf-wtsapi32-wtsenumerateprocessesw)
   across accounts requires an administrator. Only then does setup reach
   [RemoveExistingProducts](https://learn.microsoft.com/en-us/windows/win32/msi/removeexistingproducts-action)
   after `InstallInitialize`, before generating execution script.
2. The outgoing package queues a [rollback action](https://learn.microsoft.com/en-us/windows/win32/msi/rollback-custom-actions)
   before `StopServices`. It requires an installed product, full removal
   [by an upgrade](https://learn.microsoft.com/en-us/windows/win32/msi/upgradingproductcode),
   its own product marker, the service account and the expected image command.
   Ordinary uninstall and installation do not queue it.
3. Rollback unwinds removal in reverse order. After restoring the image and
   SCM registration, Windows Installer invokes the [embedded executable](https://learn.microsoft.com/en-us/windows/win32/msi/custom-action-type-2).
   It requests a start only for the stopped GourmelyPrint service. An existing
   start or running service does not trigger another start. No action accepts
   a caller-supplied command, executable path or service name.

The hosted probe first requests disabled rollback on one transaction only.
On the x64 host it requires the rollback diagnostic at LaunchConditions,
both original PIDs and a healthy response.
It then holds an inert extra bridge open and requires refusal
with both original PIDs unchanged. It then requires a late injected failure after successful removal,
the original product code, an autonomous start and trusted local health.
It checks fresh and paired stations, including a fresh paired heartbeat,
then compares live snapshots and retries the upgrade without the fault.
Portable tests simulate these checks. Only the hosted run exercises MSI and SCM.

Run this supervised package change only with the till closed and new work
blocked. The spooler check is a snapshot: it cannot reserve engine ingress or
see an internal request that has not reached the spooler. The separate automatic
engine updater drains ingress. Both MSI fixtures contain the same engine.
This test does not cover power loss or failure to restore the files or registration.
