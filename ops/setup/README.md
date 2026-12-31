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

## What it does

1. Refuses before any change: another version, two open sessions, a printer
   shared from another computer (the service has no user, so it cannot see it),
   a station that is not connected although the server answers, a busy Windows
   Installer, or less than 500 MB free.
2. Copies the original package that Windows keeps, extracts it and checks that
   it holds the very program that is running. Without that proof it stops.
3. Registers a task that finishes the job, forward or back, after a power cut or
   a lost remote session. The task disappears at the end. There is no timer that
   removes a healthy program.
4. Waits for a quiet minute, closes the old program and installs.
5. Asks the service through its private pipe: version, station and connection.
   It waits three minutes. Without internet a service that answers is accepted
   after 90 seconds; with internet it has to connect.
6. Healthy: removes the old logon entry and the old tasks, and keeps a copy.
   Not healthy: removes the service, installs the saved package, checks file,
   station and history, and opens it for the same user.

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
2. Remove the folder and the two tasks of the supervised trial. The installer
   does not touch them.
3. Copy the folder and run the remote command. About five minutes.
4. Exit 0: one paper in CAJA. Restart without signing in: another paper. Look at
   the station in GourmelyHub. That is the end of the visit.
5. Exit 10: 0.1.9 is printing again. Keep `setup.log` and stop.

## What is proved, and where

The Windows column is what the workflow checks. It counts only after a green
run of the commit that is going to be installed.

| | This Mac | Windows lab | Only a real shop |
|---|---|---|---|
| Power cut before and after every change (46 points) | yes, simulated | one real kill | |
| Over 0.1.9, over the published 0.1.7, clean | | yes | |
| Unhealthy program goes back by itself | simulated | yes | |
| Return on request | simulated | yes | |
| Normal user refused by the pipe | | yes | |
| Station connected with a code | simulated server | simulated server | real server |
| Desktop reopened in the cashier's session | | only if the machine has a desktop | yes |
| Restart without signing in, real paper | | | seen on 27 and 30 Dec with the lab package |

0.1.8 was never published. The installer accepts it but nobody has tried it.
