# Windows job notification controls

Only the GitHub-hosted Windows VM on the lab branch runs this experiment. It creates six private, uniquely named Generic / Text Only queues pointing to receivers on 127.0.0.1. The last case restarts the VM's print spooler. Do not use this on a workstation. No binary or kit is distributed.

Each result row identifies one synthetic job by its Windows ID. `written` counts bytes accepted by WritePrinter. `received` counts the matching prefix read by the receiver during the observation window, not bytes buffered by the OS. `raw` lists JOB_NOTIFY_FIELD_STATUS values for that ID in subscription order, including duplicates. The observation continues for 2.5 seconds after the intervention or transfer. The restart breaks continuity even when the old subscription returns no error.

| Case | Required evidence |
| --- | --- |
| cancel-paused | Held job, deletion accepted, no transfer, queue empty. |
| cancel-transfer | Job still printing when deletion was requested, partial stream, deletion accepted, queue empty. |
| drop-transfer | A live transfer was interrupted by resetting the receiver after the first chunk. |
| pause-resume | Verified pause and resume, full payload received, queue empty. |
| discard | Full transfer, empty queue and **injected** discarded flag. A native discard is logged separately. |
| restart | Held job observed before restart and a new spooler process observed afterward. |

`exercised=False` means the experiment did not establish its preconditions. A green run establishes coverage, not the hypothesis. Inspect `cancel_with_printed` and `printed_bit` even on failed rows. The test does not feed its own deletion command into the hypothesis: it asks what a subscriber could infer from the notifications alone.

For example, 148 (0x94) includes PRINTED, PRINTING and DELETING in the same update. `hypothesis` requires the PRINTED bit without an earlier deleting/deleted notice or an observed error, paper outage or offline status. `uninterrupted_signal` also rejects pause, blockage, operator intervention, loss, injection and restart. Neither flag proves that paper emerged. A missing bit in a finite stream cannot prove it never occurred.

Microsoft documents [job status and TrueEndOfJob](https://learn.microsoft.com/en-us/windows/win32/printdocs/job-info-1), [deletion with JOB_CONTROL_DELETE](https://learn.microsoft.com/en-us/windows/win32/printdocs/setjob) and [notification loss](https://learn.microsoft.com/en-us/windows/win32/printdocs/printer-notify-info). A discarded stream is retired, not refreshed: a current snapshot cannot restore the lost sequence. Cleanup runs after all six result rows. An unsuccessful removal fails the workflow independently of the observations.
