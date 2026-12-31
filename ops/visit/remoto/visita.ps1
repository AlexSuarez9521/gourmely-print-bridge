# Runs on the shop computer (Windows PowerShell 5.1), copied by `visita.sh copiar`.
# Answers KEY=VALUE in ASCII and ends with FIN=1. No secret is ever written.
[CmdletBinding()]param([string]$Haz, [string]$Nombre = '', [string]$Desde = '', [string]$Titulo = '', [string]$Huella = '', [switch]$Otra)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Base = $PSScriptRoot
$Kit = "$Base\kit"
$Runs = "$Base\corridas"
$Setup = 'C:\Program Files\GourmelyPrint Setup'
$ProgramDir = 'C:\Program Files\GourmelyPrint Bridge'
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
    if ($Otra) {
        if ((Get-Run $Name) -and !(Test-Path $ended)) { 'YA=corre'; return }
        $stamp = Get-Date -Format 'HHmmss'
        foreach ($file in $began, $ended, "$Runs\$Name.texto") { if (Test-Path $file) { Rename-Item $file "$(Split-Path $file -Leaf).$stamp" } }
    }
    if (Test-Path $ended) { 'YA=termino'; return }
    if (Test-Path $began) { 'YA=empezo'; return }
    $action = New-ScheduledTaskAction -Execute $PS -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Base\visita.ps1 -Haz trabajo -Nombre $Name"
    $who = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
    $how = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Priority 4 -ExecutionTimeLimit (New-TimeSpan -Minutes 40)
    Register-ScheduledTask -TaskName (TaskName $Name) -TaskPath '\' -Action $action -Principal $who -Settings $how -Force | Out-Null
    [IO.File]::WriteAllText($began, [string][datetime]::UtcNow.Ticks)
    Start-ScheduledTask -TaskName (TaskName $Name) -TaskPath '\'
    'YA=no'
}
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
            'instalar' { $text = (& $PS -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$Kit\setup.ps1" 2>&1 | Out-String); $code = $LASTEXITCODE }
            'volver' { $text = (& $PS -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$Setup\setup.ps1" -GoBack 2>&1 | Out-String); $code = $LASTEXITCODE }
            default { $text = 'unknown work' }
        }
    } catch { $text += $_.Exception.Message }
    [IO.File]::WriteAllText("$Runs\$Name.texto", $text)
    [IO.File]::WriteAllText("$Runs\$Name.nuevo", [string]$code)
    Move-Item "$Runs\$Name.nuevo" "$Runs\$Name.salida" -Force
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
    "AVISO=$(@(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like '*GourmelyPrint Aviso\aviso.ps1*' }).Count)"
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
    "PREVIO=bien $($before.Kind) $($before.Version) vinculada=$($before.Paired) abierta=$($before.Running) escucha=$($before.Listening) impresoras=$($before.Printers)"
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
    "$(Split-Path $Base)\lab018\kit-816", 'C:\Users\Public\pantalla.ps1', 'C:\Users\Public\aviso-fin.txt'
function Get-Leftovers {
    foreach ($path in $Ours) { if (Test-Path -LiteralPath $path) { "carpeta|$path" } }
    foreach ($task in @(Get-ScheduledTask | Where-Object { $_.TaskPath -eq '\' -and ($_.TaskName -like 'GourmelyPrint-Trial*' -or $_.TaskName -eq 'AvisoPantalla') })) { "tarea|$($task.TaskName)" }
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
