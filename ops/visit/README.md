# The visit to a shop

`visita.sh <step>` installs the approved package from this side of a remote
session, one step at a time. Each step prints what to tell the owner, what it
saw, and whether to go on. Asking for a step again never repeats it there.

- The folder of a visit adds what is not in this repository: `tienda.env`
  (computer, person, folder, program of today, package), a folder and a list
  `kit-<commit>` for each approved package, `servidor.sql` and `servidor-manana.sql`.
- `remoto/cartel.ps1` is the notice on the screen of the person who is signed in.
  It checks by its own colours, every second, that it is really on top.
- `remoto/visita.ps1` runs on the computer of the shop, in PowerShell 5.1. Long
  work runs in a one-time task of SYSTEM, away from the connection.

`.github/workflows/visit-lab.yml` rehearses these very files on Windows when
`lab/m649-visit` is pushed. It downloads the package of the approved run,
compares it with `candidate-<commit>.sha256` and builds nothing. `visita.sh`
accepts those packages and no other, and looks at the files of the shop again
just before installing.

Do not push the same
commit to `lab/m649-combined`: that one builds another package.

`lab-camera.ps1` looks at the screen twice a second and keeps a picture of every
change; `lab-look.ps1` decides. The job is red if the notice was not there from
before the first change until «LISTO», over a browser in full screen.

The rehearsal runs apart from the steps of GitHub, for 13 minutes at most. About
once a minute a step sends the evidence away (`visit-<road>-<turn>-NN`), with
`machine.txt`: memory, processes, network and the runner every five seconds. If
the machine dies, the last copy says where. A machine whose antivirus does not
turn on in four minutes is not an answer, and another one takes over.

| In the lab | In a shop |
|---|---|
| SSH to the same machine, as another administrator, without a desktop | SSH over the private network |
| `lab-server.mjs`, a server that the station really joins | GourmelyHub |
| A paused queue; `lab-printer.ps1` takes the jobs out | Paper |
| One screen | One or more; the notice counts them |
| Desktop, service, spooler and SSH stopped and started | The computer switched off and on |
