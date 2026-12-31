# Runs on the shop computer (Windows PowerShell 5.1), copied by `visita.sh copiar`.
# Answers KEY=VALUE in ASCII and ends with FIN=1. No secret is ever written.
[CmdletBinding()]param([string]$Haz, [string]$Nombre = '', [string]$Desde = '', [string]$Titulo = '', [string]$Huella = '', [switch]$Otra, [switch]$SinAviso)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Base = $PSScriptRoot
$Kit = "$Base\kit"
$Runs = "$Base\corridas"
$Night = "$Base\noche"
$Setup = 'C:\Program Files\GourmelyPrint Setup'
$ProgramDir = 'C:\Program Files\GourmelyPrint Bridge'
$Sign = 'C:\Program Files\GourmelyPrint Visita'
$StationFile = 'C:\ProgramData\GourmelyPrint\config.json'
$PS = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
$Scanner = 'C:\Program Files\Windows Defender\MpCmdRun.exe'
if (!(Test-Path $Runs)) { New-Item -ItemType Directory $Runs | Out-Null }
function B64([string]$Text) { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Text)) }
function Quiet([scriptblock]$Do) { try { & $Do } catch { } }
function TaskName([string]$Name) { "VisitaAlex-$Name" }
function Get-Run([string]$Name) { Quiet { Get-ScheduledTask -TaskName (TaskName $Name) -TaskPath '\' -ErrorAction Stop } }

# ---- long work, away from the connection --------------------------------------
# Windows ends everything that a remote session started when the session is lost.
# A task of this computer is not part of the session, so the work goes on.
function Start-Run([string]$Name) {
    $began = "$Runs\$Name.inicio"; $ended = "$Runs\$Name.salida"
    $task = Get-Run $Name
    if ($task -and $task.State -eq 'Running' -and !(Test-Path $ended)) { 'YA=corre'; return }
    if (!$Otra -and (Test-Path $ended)) { 'YA=termino'; return }
    # The work before this one can still be taking its notice away.
    for ($i = 0; $i -lt 45; $i++) {
        $busy = @(Get-ScheduledTask | Where-Object { $_.TaskName -like 'VisitaAlex-*' -and $_.TaskName -ne (TaskName 'cartel') -and $_.State -eq 'Running' })
        if (!$busy.Count) { break }
        Start-Sleep -Seconds 1
    }
    if ($busy.Count) { throw "still working: $($busy[0].TaskName)" }
    if ($Otra) {
        $stamp = Get-Date -Format 'HHmmss'
        foreach ($file in $began, $ended, "$Runs\$Name.texto", "$Runs\$Name.cartel", "$Runs\$Name.sinaviso") { if (Test-Path $file) { Rename-Item $file "$(Split-Path $file -Leaf).$stamp" } }
    }
    if (Test-Path $began) { 'YA=empezo'; return }
    $action = New-ScheduledTaskAction -Execute $PS -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Base\visita.ps1 -Haz trabajo -Nombre $Name"
    $who = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
    $how = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Priority 4 -ExecutionTimeLimit (New-TimeSpan -Minutes 40)
    Register-ScheduledTask -TaskName (TaskName $Name) -TaskPath '\' -Action $action -Principal $who -Settings $how -Force | Out-Null
    if ($SinAviso) { [IO.File]::WriteAllText("$Runs\$Name.sinaviso", '') }
    [IO.File]::WriteAllText($began, [string][datetime]::UtcNow.Ticks)
    Start-ScheduledTask -TaskName (TaskName $Name) -TaskPath '\'
    'YA=no'
}
# ---- the notice on the screen of the person -----------------------------------
# Put up here, by the work itself, so that it does not depend on the connection.
# The installer has its own, but that one opens at the same time as the first
# change, and nobody had looked whether it was really on the screen.
function Set-Sign([string]$Word) { [IO.File]::WriteAllText("$Sign\estado.txt", "$Word|$PID") }
function Get-SignRows([string]$Path) { if (Test-Path $Path) { @(@((Read-Shared $Path) -split "`r?`n") | Where-Object { $_ }) } else { @() } }
function Test-SignRow([string]$Row) { $n = @(($Row -split '\|')[2] -split '/'); $n.Count -eq 2 -and $n[0] -eq $n[1] -and [int]$n[0] -gt 0 }
function Show-Sign([string]$Word, [int]$Seconds) {
    $shell = @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'")
    if (!$shell.Count) { return 'nobody is signed in' }
    Remove-Sign
    New-Item -ItemType Directory "$Sign\visto" | Out-Null
    Copy-Item "$Base\cartel.ps1" "$Sign\cartel.ps1"
    # The person may only write in this one file, not put others in the folder.
    [IO.File]::WriteAllText("$Sign\visto\visto.txt", '')
    & 'C:\Windows\System32\icacls.exe' "$Sign\visto\visto.txt" /grant '*S-1-5-32-545:(R,W)' | Out-Null
    Set-Sign $Word
    $action = New-ScheduledTaskAction -Execute $PS -Argument "-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$Sign\cartel.ps1`""
    $who = New-ScheduledTaskPrincipal -UserId ([string](Invoke-CimMethod -InputObject $shell[0] -MethodName GetOwnerSid).Sid) -LogonType Interactive -RunLevel Limited
    $how = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Priority 4 -ExecutionTimeLimit (New-TimeSpan -Minutes 35)
    Register-ScheduledTask -TaskName (TaskName 'cartel') -TaskPath '\' -Action $action -Principal $who -Settings $how -Force | Out-Null
    Start-ScheduledTask -TaskName (TaskName 'cartel') -TaskPath '\'
    for ($i = 0; $i -lt $Seconds * 2; $i++) {
        $rows = @(Get-SignRows "$Sign\visto\visto.txt")
        # Two looks in a row: open, painted and above the rest.
        if ($rows.Count -ge 2 -and (Test-SignRow $rows[-1]) -and (Test-SignRow $rows[-2])) { return 'visible' }
        Start-Sleep -Milliseconds 500
    }
    "not seen on the screen in $Seconds seconds: $(if ($rows.Count) { $rows[-1] } else { 'it did not open' })"
}
# The last word stays ten seconds after somebody could read it, and then it goes away.
function Close-Sign([string]$Word, [string]$Name) {
    if (!(Test-Path "$Sign\estado.txt")) { return }
    Set-Sign $Word
    $ever = @(Get-SignRows "$Sign\visto\visto.txt" | Where-Object { Test-SignRow $_ }).Count
    for ($i = 0; $i -lt 50 -and $ever; $i++) { if (@(Get-SignRows "$Sign\visto\visto.txt" | Where-Object { $_ -like "*|$Word|*" -and (Test-SignRow $_) } | Select-Object -Unique).Count -ge 10) { break }; Start-Sleep -Milliseconds 500 }
    Set-Sign 'fin'
    for ($i = 0; $i -lt 10; $i++) { if ((Get-Run 'cartel').State -ne 'Running') { break }; Start-Sleep -Milliseconds 500 }
    if (Test-Path "$Sign\visto\visto.txt") { Copy-Item "$Sign\visto\visto.txt" "$Runs\$Name.cartel" -Force }
    Remove-Sign
}
function Remove-Sign {
    if (Get-Run 'cartel') { Quiet { Stop-ScheduledTask -TaskName (TaskName 'cartel') -TaskPath '\' }; Quiet { Unregister-ScheduledTask -TaskName (TaskName 'cartel') -TaskPath '\' -Confirm:$false } }
    if (Test-Path $Sign) { Quiet { Remove-Item -LiteralPath $Sign -Recurse -Force } }
}
function Get-Phase { Quiet { (Read-Shared "$Setup\state.json" | ConvertFrom-Json).Phase } }
function Invoke-Run([string]$Name) {
    $code = 99; $text = ''
    # In PowerShell 5.1 a line of a program on the error channel would stop us.
    $ErrorActionPreference = 'Continue'
    try {
        switch (($Name -split '-')[0]) {
            'antivirus' {
                $text = (& $Scanner -Scan -ScanType 3 -File $Kit -DisableRemediation 2>&1 | Out-String); $code = $LASTEXITCODE
                if ($code -eq 0) {
                    # The questions of the installer, without installing anything.
                    $text += (& $PS -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$Base\visita.ps1" -Haz previo 2>&1 | Out-String)
                    if ($LASTEXITCODE -ne 0 -or $text -notmatch 'PREVIO=bien') { $code = 30 }
                }
            }
            'instalar' {
                $shown = Quiet { Show-Sign 'instalando' 60 }
                $text = "AVISO: $shown`r`n"
                # Nothing changed yet. Without a notice somebody could switch it off.
                if ($shown -ne 'visible' -and !(Test-Path "$Runs\$Name.sinaviso")) { $code = 40; break }
                $text += (& $PS -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$Kit\setup.ps1" 2>&1 | Out-String); $code = $LASTEXITCODE }
            # The way back does not depend on the notice, and waits little for it.
            'volver' { $text = "AVISO: $(Quiet { Show-Sign 'volviendo' 15 })`r`n"; $text += (& $PS -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$Setup\setup.ps1" -GoBack 2>&1 | Out-String); $code = $LASTEXITCODE }
            'ultimo' {
                $text = "AVISO: $(Quiet { Show-Sign 'volviendo' 15 })`r`n"
                $text += (& $PS -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$Base\visita.ps1" -Haz manual 2>&1 | Out-String); $code = $LASTEXITCODE
            }
            default { $text = 'unknown work' }
        }
    } catch { $text += $_.Exception.Message }
    [IO.File]::WriteAllText("$Runs\$Name.texto", $text)
    [IO.File]::WriteAllText("$Runs\$Name.nuevo", [string]$code)
    Move-Item "$Runs\$Name.nuevo" "$Runs\$Name.salida" -Force
    # The answer is already written. If the installer's own task still works, the
    # notice stays with it.
    for ($i = 0; $i -lt 200 -and $code -eq 1 -and (Quiet { Get-ScheduledTask -TaskName 'GourmelyPrint Setup' -TaskPath '\' -ErrorAction Stop }) -and (Get-Phase) -notin 'done', 'returned'; $i++) { Start-Sleep -Seconds 3 }
    $end = switch (Get-Phase) { 'done' { 'listo' } 'returned' { 'regreso' } default { 'sin-cambios' } }
    if ($code -eq 40) { $end = 'sin-cambios' }
    if ($Name -like 'ultimo-*' -and $code -eq 0) { $end = 'regreso' }
    try { Close-Sign $end $Name } catch { Quiet { Remove-Sign } }
    Quiet { Unregister-ScheduledTask -TaskName (TaskName $Name) -TaskPath '\' -Confirm:$false }
}
# Looking must never get in the way of the installer, which replaces this file.
function Read-Shared([string]$Path) {
    $file = [IO.File]::Open($Path, 'Open', 'Read', [IO.FileShare]'ReadWrite, Delete')
    try { (New-Object IO.StreamReader $file).ReadToEnd() } finally { $file.Dispose() }
}
function Show-Run([string]$Name) {
    $began = "$Runs\$Name.inicio"; $ended = "$Runs\$Name.salida"
    if (!(Test-Path $began)) { 'CORRE=nunca'; return }
    $start = New-Object datetime ([long][IO.File]::ReadAllText($began)), 'Utc'
    $code = if (Test-Path $ended) { [IO.File]::ReadAllText($ended).Trim() } else { '' }
    $task = Get-Run $Name
    $age = [int]([datetime]::UtcNow - $start).TotalSeconds
    # No answer and nobody working: the computer was switched off in the middle.
    "CORRE=$(if ($code) { 'termino' } elseif (($task -and $task.State -eq 'Running') -or $age -lt 30) { 'si' } else { 'cortado' })"
    "SALIDA=$code"
    "SEGUNDOS=$age"
    $state = "$Setup\state.json"
    $phase = ''
    if ((Test-Path $state) -and [IO.File]::GetLastWriteTimeUtc($state) -ge $start) { $phase = Quiet { (Read-Shared $state | ConvertFrom-Json).Phase } }
    "FASE=$phase"
    "TAREA_SETUP=$(@(Get-ScheduledTask | Where-Object { $_.TaskName -eq 'GourmelyPrint Setup' }).Count)"
    $rows = @(Get-SignRows "$Runs\$Name.cartel"); if (!$rows.Count) { $rows = @(Get-SignRows "$Sign\visto\visto.txt") }
    "AVISO_CERRADO=$(if ($code -and !(Test-Path "$Sign\estado.txt")) { 'si' } else { 'no' })"
    $good = @($rows | Where-Object { Test-SignRow $_ })
    if ($good.Count) {
        # Holes count from the first time it was seen.
        $from = [array]::IndexOf($rows, $good[0])
        $holes = @($rows[$from..($rows.Count - 1)] | Where-Object { !(Test-SignRow $_) }).Count
        "AVISO=$(($good[0] -split '\|')[0]) a $(($good[-1] -split '\|')[0])"
        "AVISO_PANTALLAS=$(($good[-1] -split '\|')[2])"
        "AVISO_HUECOS=$holes"
        "AVISO_FINAL=$(@($good | Where-Object { ($_ -split '\|')[1] -notin 'instalando', 'volviendo' } | Select-Object -Unique).Count)"
    }
    if ($code -and (Test-Path "$Runs\$Name.texto")) { "TEXTO=$(B64 ([IO.File]::ReadAllText("$Runs\$Name.texto")))" }
    if (Test-Path "$Setup\setup.log") { "BITACORA=$(B64 ((@(Get-Content "$Setup\setup.log" -Encoding UTF8) | Select-Object -Last 25) -join "`n"))" }
}
# Everything with which the installer can say no, before the owner sees anything.
function Test-Before {
    Set-StrictMode -Version 2.0
    . "$Kit\machine.ps1"
    Assert-Kit $Kit
    Assert-Commands
    $before = Get-Before
    # For the last resort: today's program and whose it is, outside the folder of
    # the installer, which an antivirus could take away with the rest.
    New-Item -ItemType Directory -Force $Night | Out-Null
    if ($before.Kind -eq 'legacy') {
        [IO.File]::Copy("$ProgramDir\print-bridge.exe", "$Night\anterior.exe", $true)
        if ((Get-FileHash -LiteralPath "$Night\anterior.exe" -Algorithm SHA256).Hash -ne $before.Hash) { throw 'today''s program was not copied' }
        [IO.File]::WriteAllText("$Night\antes.json", ($before | ConvertTo-Json -Compress))
    }
    "PREVIO=bien $($before.Kind) $($before.Version) vinculada=$($before.Paired) abierta=$($before.Running) escucha=$($before.Listening) impresoras=$($before.Printers)"
}

# The last resort, by hand: with the functions of the approved package that is in
# this folder, without its installed copy and without Windows Installer. It does
# not look nice on Windows' list of programs; it prints.
function Restore-ByHand {
    Set-StrictMode -Version 2.0
    . "$Kit\machine.ps1"
    . "$Kit\flow.ps1"
    # Whatever is still trying to do the same would get in the way.
    foreach ($name in $ResumeTask, $NoticeTask, $OpenTask) { Try-Step 'last-task' { Remove-Task $name } }
    foreach ($row in @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like '*GourmelyPrint Setup\setup.ps1*' })) { Stop-Process -Id $row.ProcessId -Force -ErrorAction SilentlyContinue }
    $SetupRoot = $Night
    $before = [IO.File]::ReadAllText("$Night\antes.json") | ConvertFrom-Json
    Repair-OldProgram (New-SetupState '0.2.0' $before)
    if ((Get-ProgramHash) -ne $before.Hash) { throw 'the previous program is not in its place' }
    # It opens by itself at the next sign-in, and now.
    $sid = Get-StationOwner $before
    Try-Step 'last-start' { Set-UserRun $sid 'GourmelyPrint Bridge' "`"$ProgramExe`"" }
    Restore-OldProgram $before
    if (!@(Get-DesktopRows).Count) { throw 'the previous program is not open; that person has to sign in' }
    'ULTIMO=bien'
}

# ---- how the shop is ----------------------------------------------------------
function Get-Health {
    Quiet { & 'C:\Windows\System32\curl.exe' -s -m 5 --resolve 'localhost.gourmelyhub.busticco.com:8181:127.0.0.1' 'https://localhost.gourmelyhub.busticco.com:8181/health' | ConvertFrom-Json }
}
function Show-State {
    "AHORA=$(Get-Date -Format 'yyyyMMddHHmmss')"
    "ESCRITORIOS=$(@(Get-Process explorer -ErrorAction SilentlyContinue).Count)"
    $service = Get-CimInstance Win32_Service -Filter "Name='GourmelyPrint'"
    "SERVICIO=$(if ($service) { $service.State })"
    "ARRANQUE_SERVICIO=$(if ($service) { $service.StartMode })"
    "EXE=$(Quiet { (Get-FileHash -LiteralPath "$ProgramDir\print-bridge.exe" -Algorithm SHA256).Hash })"
    $health = Get-Health
    "VERSION=$(if ($health) { $health.version })"
    "CONECTADO=$(if ($health) { $health.relay.connected })"
    "FALLIDOS=$(if ($health) { $health.relay.jobs_failed })"
    "IMPRESORAS=$(if ($health) { $health.printer_count })"
    $rows = @(Get-CimInstance Win32_Process -Filter "Name='print-bridge.exe' OR Name='engine-a.exe' OR Name='engine-b.exe'")
    $new = @($rows | Where-Object { $_.CommandLine -match '--(service|engine)\b' })
    "NUEVOS=$($new.Count)"
    "NUEVOS_FUERA=$(@($new | Where-Object { $_.SessionId -ne 0 }).Count)"
    "VIEJOS=$(@($rows | Where-Object { $_.CommandLine -notmatch '--(service|engine|status|connect)\b' }).Count)"
    "VENTANAS=$(@(Get-Process print-bridge -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowTitle }).Count)"
    $listed = @(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall' | Where-Object { $_.GetValue('DisplayName') -eq 'GourmelyPrint Bridge' } | ForEach-Object { $_.GetValue('DisplayVersion') })
    "LISTADOS=$($listed -join ',')"
    $entries = 0
    foreach ($path in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run') + @(Get-ChildItem 'Registry::HKEY_USERS' -ErrorAction SilentlyContinue | ForEach-Object { "Registry::$($_.Name)\Software\Microsoft\Windows\CurrentVersion\Run" })) {
        $key = Quiet { Get-Item -LiteralPath $path -ErrorAction Stop }
        if ($key) { foreach ($name in $key.GetValueNames()) { if ([string]$key.GetValue($name) -like '*\GourmelyPrint Bridge\print-bridge.exe*') { $entries++ } } }
    }
    "ENTRADAS=$entries"
    "TAREAS=$(@(Get-ScheduledTask | Where-Object { $_.TaskName -like 'GourmelyPrint*' } | ForEach-Object { $_.TaskName }) -join ',')"
    foreach ($pair in @('CAJA', 'COLA_CAJA'), @('cocina', 'COLA_COCINA'), @('tirilla 58', 'COLA_TIRILLA')) {
        "$($pair[1])=$(@(Get-PrintJob -PrinterName $pair[0] -ErrorAction SilentlyContinue).Count)"
    }
    if ($Desde) {
        $since = [datetime]::ParseExact($Desde, 'yyyyMMddHHmmss', [Globalization.CultureInfo]::InvariantCulture)
        # A usual Windows 10 shutdown is a deep sleep: the date of the last boot
        # does not change, but Windows writes how it woke up (0 full, 1 fast).
        $boot = Quiet { Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Boot'; Id = 27; StartTime = $since } -MaxEvents 1 -ErrorAction Stop }
        $full = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime -gt $since
        "ENCENDIO=$(if ($boot) { "si $($boot.TimeCreated.ToString('HH:mm:ss'))" } elseif ($full) { 'si' } else { 'no' })"
        "ENCENDIDO_TIPO=$(if ($full) { 'completo' } elseif ($boot) { 'rapido' })"
    }
}

# ---- one paper, only in CAJA ----------------------------------------------------
# The program prints one identity once. Asking again with the same name and the
# same bytes returns the first answer and no second paper.
function Send-Paper {
    if ($Nombre -notmatch '^[a-z0-9-]{4,60}$' -or $Titulo -notmatch '^[A-Z0-9-]{1,24}$') { throw 'bad paper name' }
    $file = "$Runs\$Nombre.papel"
    if (!(Test-Path $file)) {
        $e = [char]27; $g = [char]29
        $text = "$e@$($e)a$([char]1)$g!$([char]17)PRUEBA`nNO PREPARAR`n$g!$([char]0)`n$($Titulo -replace '-', ' ')`n--------------------------------`nImpresora de la caja`nHora $(Get-Date -Format 'HH:mm:ss')`nAtt: Alex`n--------------------------------`nFIN DE LA PRUEBA" + ("`n" * 10)
        [IO.File]::WriteAllText($file, [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($text)))
    }
    $ask = @{ op = 'print'; id = 'visita'; printIntentId = "visita-$Nombre"; printer = 'CAJA'; data = [IO.File]::ReadAllText($file) } | ConvertTo-Json -Compress
    $secret = ([IO.File]::ReadAllText($StationFile) | ConvertFrom-Json).localSecret
    $answer = Send-Ask $ask $secret | ConvertFrom-Json
    "PAPEL_OK=$($answer.ok)"
    if (!$answer.ok) { "PAPEL_DICE=$($answer.error)" }
    for ($i = 0; $i -lt 20; $i++) { $left = @(Get-PrintJob -PrinterName 'CAJA').Count; if (!$left) { break }; Start-Sleep -Seconds 1 }
    "COLA_CAJA=$left"
}
function Send-Ask([string]$Ask, [string]$Secret) {
    $limit = (New-Object Threading.CancellationTokenSource 15000).Token
    $socket = New-Object Net.WebSockets.ClientWebSocket
    $socket.Options.SetRequestHeader('x-gourmelyprint-token', $Secret)
    [void]$socket.ConnectAsync([Uri]'wss://localhost.gourmelyhub.busticco.com:8181/print', $limit).Wait()
    $bytes = [Text.Encoding]::UTF8.GetBytes($Ask)
    [void]$socket.SendAsync((New-Object 'ArraySegment[byte]' (, $bytes)), 'Text', $true, $limit).Wait()
    $room = New-Object byte[] 8192
    $got = $socket.ReceiveAsync((New-Object 'ArraySegment[byte]' (, $room)), $limit); [void]$got.Wait()
    [Text.Encoding]::UTF8.GetString($room, 0, $got.Result.Count)
    $socket.Dispose()
}

# ---- what our own trials left -----------------------------------------------------
# Exact names. Anything else of this computer is not ours to delete.
$Ours = 'C:\Program Files\GourmelyPrint Trial', 'C:\Program Files\GourmelyPrint Trial 2026-12-27', 'C:\Program Files\GourmelyPrint Trial 2026-12-30 2250',
    "$(Split-Path $Base)\lab018\kit-816", 'C:\Users\Public\pantalla.ps1', 'C:\Users\Public\aviso-fin.txt',
    # Only if the power went in the middle: the work itself takes these away.
    'C:\Program Files\GourmelyPrint Visita'
function Get-Leftovers {
    foreach ($path in $Ours) { if (Test-Path -LiteralPath $path) { "carpeta|$path" } }
    foreach ($task in @(Get-ScheduledTask | Where-Object { $_.TaskPath -eq '\' -and ($_.TaskName -like 'GourmelyPrint-Trial*' -or $_.TaskName -eq 'AvisoPantalla' -or $_.TaskName -like 'VisitaAlex-*') })) { "tarea|$($task.TaskName)" }
    $shell = New-Object -ComObject WScript.Shell
    # The common desktop is also one of the folders of C:\Users: each icon once.
    $seen = @{}
    foreach ($place in @('C:\Users\Public\Desktop', 'C:\ProgramData\Microsoft\Windows\Start Menu') + @(Get-ChildItem 'C:\Users' -Directory -ErrorAction SilentlyContinue | ForEach-Object { "$($_.FullName)\Desktop"; "$($_.FullName)\AppData\Roaming\Microsoft\Windows\Start Menu" })) {
        foreach ($link in @(Get-ChildItem -LiteralPath $place -Recurse -Filter '*.lnk' -ErrorAction SilentlyContinue)) {
            if ($seen[$link.FullName]) { continue }
            $seen[$link.FullName] = $true
            $target = [string](Quiet { $shell.CreateShortcut($link.FullName).TargetPath })
            if (@($Ours | Where-Object { $target -eq $_ -or $target.StartsWith("$_\", 'OrdinalIgnoreCase') }).Count) { "icono|$($link.FullName)" }
        }
    }
}
function Get-Mark([string[]]$Rows) {
    $sha = [Security.Cryptography.SHA256]::Create()
    ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($Rows -join "`n")))) -replace '-').Substring(0, 12)
}
function Remove-Leftovers {
    $rows = @(Get-Leftovers)
    if (!$rows.Count) { 'QUEDAN=0'; return }
    if ((Get-Mark $rows) -ne $Huella) { throw 'the list changed; ask for it again' }
    if (@(Get-ScheduledTask | Where-Object { $_.TaskName -eq 'GourmelyPrint Setup' }).Count) { throw 'the installer has not finished' }
    if (!(Get-Health)) { throw 'no program answers; nothing is deleted now' }
    foreach ($row in $rows) {
        $kind, $what = $row -split '\|', 2
        try {
            if ($kind -eq 'tarea') {
                if ((Get-ScheduledTask -TaskName $what -TaskPath '\').State -eq 'Running') { throw 'it is running' }
                Unregister-ScheduledTask -TaskName $what -TaskPath '\' -Confirm:$false
            } else {
                $item = Get-Item -LiteralPath $what -Force
                if ($item.PSIsContainer) {
                    if (@(Get-CimInstance Win32_Process | Where-Object { "$($_.ExecutablePath) $($_.CommandLine)" -like "*$what\*" }).Count) { throw 'something runs from it' }
                    # Never follow a link to somewhere else.
                    $links = @($item) + @(Get-ChildItem -LiteralPath $what -Recurse -Force) | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }
                    if (@($links).Count) { throw 'it has a link inside' }
                }
                Remove-Item -LiteralPath $what -Recurse -Force
            }
            "BORRADO=$row"
        } catch { "NO_BORRADO=$row ($($_.Exception.Message))" }
    }
    "QUEDAN=$(@(Get-Leftovers).Count)"
}

try {
    switch ($Haz) {
        'huellas' { foreach ($file in @(Get-ChildItem -LiteralPath $Kit -File)) { "$((Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant())  $($file.Name)" } }
        'lanzar' { Start-Run $Nombre }
        'trabajo' { Invoke-Run $Nombre }
        'seguir' { Show-Run $Nombre }
        'previo' { Test-Before }
        'manual' { Restore-ByHand }
        'estado' { Show-State }
        'papel' { Send-Paper }
        'amenazas' {
            $found = @(Get-MpThreatDetection | Where-Object { "$($_.Resources)" -match 'Gourmely|print-bridge|\\visita\\' })
            "AMENAZAS=$($found.Count)"
            "PROTECCION=$((Get-MpComputerStatus).RealTimeProtectionEnabled)"
        }
        'limpiar' { $rows = @(Get-Leftovers); $rows | ForEach-Object { "ES_NUESTRO=$_" }; "CUANTOS=$($rows.Count)"; "HUELLA=$(Get-Mark $rows)" }
        'borrar' { Remove-Leftovers }
        default { throw 'unknown action' }
    }
    'FIN=1'
    exit 0
} catch {
    "ERROR=$($_.Exception.Message)"
    exit 1
}
