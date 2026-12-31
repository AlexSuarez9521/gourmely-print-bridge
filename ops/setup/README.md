# Install GourmelyPrint 0.2 once

One installer for a new computer and for 0.1.7, 0.1.8 and 0.1.9. It keeps the
station, the printers, the history and the jobs that Windows already holds. When
the new program does not work it puts the previous one back by itself.

## Run it

| Where | How |
|---|---|
| In the shop | Double click **Instalar GourmelyPrint.cmd** and accept the Windows question |
| Remote session, already elevated | `powershell -NoProfile -ExecutionPolicy Bypass -File .\setup.ps1` |
| Go back later, only if somebody asks | `powershell -NoProfile -ExecutionPolicy Bypass -File "C:\Program Files\GourmelyPrint Setup\setup.ps1" -GoBack` |

Exit code: **0** installed, or it already was. **10** the previous version is
back and working. **1** nothing was changed, and the message says why; if the
task «GourmelyPrint Setup» still exists the computer is finishing by itself.

The person in the shop sees a full-screen notice, **NO APAGUEN ESTE
COMPUTADOR**. It closes 12 seconds after the end, when the installer stops
reporting for four minutes, after 20 minutes in any case, or with Esc.

## The rule

**At any moment, after any failure, one program prints, without anybody at the
keyboard, and nothing waits for ever.** On the way back the previous program
opens first; what can be checked or written down comes later and is only
reported in the log.

## What it does

1. Refuses before any change: another version, two open sessions, a printer
   shared from another computer (the service has no user, so it cannot see it),
   a station that is not connected although the server answers, a task left by
   the supervised trial, Windows Installer working for another program, or less
   than 500 MB free. A second double click changes nothing.
2. Copies the program that is running and the original package that Windows
   keeps, extracts the package and checks that it holds that very program.
3. Registers a task that runs at startup and every minute until there is an end,
   forward or back. There is no timer that removes a healthy program.
4. Waits for one minute without a ticket, in the queue and in the program's own
   record (ten minutes at most, then it changes nothing), closes the old program
   and installs.
5. Asks the service through its private pipe: version, station, connection and
   printers. A program that does not answer has 100 seconds; one that answers
   has three minutes. Without internet it is accepted after 90 seconds. Seeing
   none of the printers of the computer is a failure.
6. Healthy: removes the old logon entry and the old tasks, and keeps a copy.
   Not healthy: goes back.

| If this happens | Who prints |
|---|---|
| The power goes while Windows Installer works | When it returns, the task finishes the installation once. If that fails, the previous program |
| The power goes on the way back | The previous program, put back by hand in seconds. Windows Installer would first undo its interrupted work, which took from 35 seconds to 4 minutes in the lab. Once it prints, its own package puts it back on the list of installed programs |
| Another program is being installed, or left its own work half done | The same as without it. The installer only stops or deletes what names our folder; the rest stays and is written in `setup.log` |
| Something half done stays there because nothing proves whose it is | The next installer of any program may run it and bring the other version back. The task «GourmelyPrint Setup» then stays up to 30 days, runs when Windows Installer finishes with any program, at startup and every ten minutes, and puts back what printed |
| Windows Installer refuses or hangs on the way back | The previous program: the installer removes the service, puts the same file back and returns the station to its user by itself |
| The history or the station does not match | The program that is working; the difference is in `setup.log` |
| The disk is full, a file of the kit is missing, `state.json` is damaged | The previous program |
| `-GoBack` with the user signed out | The previous program at the next sign-in; the logon entry is written into that user's registry |
| Somebody restarts the print spooler | The same program. A ticket from the server waits up to 90 seconds, one from the browser 5 |

`setup.log` in `C:\Program Files\GourmelyPrint Setup` has one line per step.
Only administrators can read that folder. The service writes `engine.log` and
`supervisor.log` in `C:\ProgramData\GourmelyPrint`, 2 MiB each at most, without
codes, tokens or tickets.

## Connect a station, or change it

**Inicio → Conectar GourmelyPrint**, accept the Windows question, type the code
from GourmelyHub. On a new computer the installer opens it at the end. The code
goes to the service through `\\.\pipe\GourmelyPrint.Connect`, which Windows opens
only for administrators and the service. It is used once and never written.

## Pizza Brava, one visit

Only with the owner's permission for that computer and that hour, and with the
folder `GourmelyPrint` of the artifact `definitive-candidate` of a green run.

1. On this side: compare every file with `SHA256SUMS`, and the package with the
   hash that the lab printed. On the server: till closed, no open orders, no
   print jobs waiting.
2. The tasks `GourmelyPrint-Trial*` must be gone; the installer refuses if one is
   left. The old trial folders do nothing and can stay.
3. Copy the folder and run the remote command. About five minutes.
4. Exit 0: one paper in CAJA. Restart without signing in: another paper. Look at
   the station in GourmelyHub. That is the end of the visit.
5. Exit 10: 0.1.9 is printing again. Keep `setup.log` and stop.

## The same end by every road

Each cut in the lab is compared with a normal installation: service, what
Windows lists, permissions, logon entry, tasks, icons and undo scripts.

- **Going forward** the old logon entry, the old task and the old folder of the
  Start menu go away. The desktop icon stays and shows whether printing works
  (`--status`). A cut after «done» is tidied at the next run.
- **Going back** the two icons of 0.2.0 go away and those of 0.1.x return.

Accepted, because they change nothing in what prints or starts:

- After a return by hand, Windows runs the previous package once more to list it
  again. It took up to 39 seconds in the lab, with 0.1.9 already printing.
- `setup.log` can say `previous-open` twice: the second one is the check after
  that package.

## What is proved, and where

The Windows column is what the workflow checks. It counts only after a green
run of the commit that is going to be installed.

| | This Mac | Windows lab | Only a real shop |
|---|---|---|---|
| A cut at every step, and a second cut during the recovery | simulated, 2528 cuts, 896 of them next to another installer | 26 real ones, 9 of them going back, and once without Windows Installer (`ops/setup/cuts.ps1`) | pulling the plug |
| Every step failing for ever, or once | simulated | | |
| What Windows Installer does with an interrupted installation | both answers simulated | yes, killing it in the middle | |
| Over 0.1.9, over the published 0.1.7, clean | | yes | |
| Unhealthy program goes back by itself; return on request | simulated | yes | |
| Spooler stopped and started, ticket waiting | simulated | yes | |
| Logon entry of a signed-out user | | yes, with another user | |
| Normal user refused by the pipe; station connected with a code | simulated server | simulated server | real server |
| Previous program reopened in the cashier's session | | yes, if the machine has a desktop | yes |
| Restart without signing in, real paper | | | seen on 27 and 30 Dec with the lab package |

Killing processes is not a power cut: data that Windows had not written to the
disk is not lost in the lab. 0.1.8 was never published; nobody has tried it.
