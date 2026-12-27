# Windows service handover rehearsal (0.2.0)

Lab executables only. Do not install this build. The workflow on
`feat/m649-service-020` uses a disposable Windows worker with no shop data,
a synthetic pairing and a single RAW queue routed to a loopback receiver.
It never publishes binaries. Run `node --test tests/service-lab.test.mjs`
for the portable checks. The Windows-only script refuses local execution.

* The SCM starts `print-bridge.exe --service` as the dedicated virtual
  account `NT SERVICE\GourmelyPrint`. Ordinary Windows release launches
  display service status only. The development desktop remains separate.
* The lab closes and parks the old executable before handover.
  The administrative `service-transfer` and `service-restore` operations
  accept no paths or account arguments. They require a managed installation,
  idle ledgers and the registered service identity. The previous principal
  is checkpointed under HKLM before permissions change. Never restart the
  desktop unless restoration and service removal have been verified.
* The receiver counts exact payloads before and after the handover, across
  service failure and after a simulated failed restart. A successful print
  reply retains the old queue-acceptance meaning. The measured return to
  0.1.9 is performed by this harness, not an installed automatic updater.

The rehearsal cannot establish physical paper, shared or user-only queue
access, a cold boot, an MSI upgrade, or recovery from an unattended update.
