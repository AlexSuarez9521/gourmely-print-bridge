# What the installer does to Windows. Windows PowerShell 5.1, elevated.
# Fixed paths only; nothing here comes from the network or from a user's file.
$SetupRoot = 'C:\Program Files\GourmelyPrint Setup'
$NoticeRoot = 'C:\Program Files\GourmelyPrint Aviso'
$ProgramExe = 'C:\Program Files\GourmelyPrint Bridge\print-bridge.exe'
$StationConfig = 'C:\ProgramData\GourmelyPrint\config.json'
$PowerShellExe = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
$MsiExec = 'C:\Windows\System32\msiexec.exe'
$ResumeTask = 'GourmelyPrint Setup'
$NoticeTask = 'GourmelyPrint Aviso'
$OpenTask = 'GourmelyPrint Setup abrir'

# Administrators only. No tokens or tickets are ever read into these lines.
function Write-SetupLog([string]$Stage, $Failure = $null) {
    try {
        $row = [datetime]::Now.ToString('yyyy-MM-dd HH:mm:ss') + " $Stage"
        if ($Failure) {
            $row += " line=$($Failure.InvocationInfo.ScriptLineNumber) " + ($Failure.Exception.Message -replace '\s+', ' ')
        }
        [IO.File]::AppendAllText((Join-Path $SetupRoot 'setup.log'), $row + [Environment]::NewLine)
    } catch { return }
}

function Get-KitVersion {
    $version = [IO.File]::ReadAllText((Join-Path $SetupRoot 'version.txt')).Trim()
    if ($version -notmatch '^\d+\.\d+\.\d+$') { throw 'Invalid package version.' }
    $version
}

# ---- state that survives a power cut ----------------------------------------
function New-SetupState([string]$Version, $Before) {
    [pscustomobject]@{ Version = $Version; Before = $Before; Phase = ''; Later = $false }
}
function Save-State($State) {
    $path = Join-Path $SetupRoot 'state.json'
    $bytes = [Text.Encoding]::UTF8.GetBytes(($State | ConvertTo-Json -Depth 5 -Compress))
    $file = [IO.File]::Open("$path.new", 'Create', 'Write', 'None')
    try { $file.Write($bytes, 0, $bytes.Length); $file.Flush($true) } finally { $file.Dispose() }
    if ([IO.File]::Exists($path)) { [IO.File]::Replace("$path.new", $path, [NullString]::Value) }
    else { [IO.File]::Move("$path.new", $path) }
}
function Read-State {
    $path = Join-Path $SetupRoot 'state.json'
    if ([IO.File]::Exists($path)) { [IO.File]::ReadAllText($path) | ConvertFrom-Json }
}

# ---- what is installed ------------------------------------------------------
function Get-Registration {
    $found = @(foreach ($item in Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall') {
        if ($item.GetValue('DisplayName') -eq 'GourmelyPrint Bridge') {
            [pscustomobject]@{ Code = $item.PSChildName; Version = [string]$item.GetValue('DisplayVersion') }
        }
    })
    if ($found.Count -gt 1) { throw 'GourmelyPrint aparece instalado dos veces. Escribe a soporte.' }
    $found
}
function Get-Edition {
    $registered = @(Get-Registration)
    $service = @(Get-CimInstance Win32_Service -Filter "Name='GourmelyPrint'")
    if (!$registered.Count) {
        if ($service.Count) { throw 'Hay un servicio GourmelyPrint sin programa instalado. Escribe a soporte.' }
        return [pscustomobject]@{ Kind = 'absent'; Version = '' }
    }
    $version = ($registered[0].Version -split '\.')[0..2] -join '.'
    if ($service.Count) { return [pscustomobject]@{ Kind = 'service'; Version = $version } }
    [pscustomobject]@{ Kind = 'legacy'; Version = $version }
}
function Get-ProgramHash { (Get-FileHash -LiteralPath $ProgramExe -Algorithm SHA256).Hash }

function Get-OldProgram {
    $rows = @(Get-CimInstance Win32_Process -Filter "Name='print-bridge.exe'" | Where-Object { $_.ExecutablePath -eq $ProgramExe })
    if ($rows.Count -gt 1) { throw 'GourmelyPrint está abierto en dos sesiones de Windows. Deja abierta solo la de la caja.' }
    if (!$rows.Count) { return }
    $owner = Invoke-CimMethod -InputObject $rows[0] -MethodName GetOwnerSid
    if ($owner.ReturnValue -ne 0) { throw 'No se pudo comprobar qué usuario tiene abierto GourmelyPrint.' }
    [pscustomobject]@{ Id = [int]$rows[0].ProcessId; Session = [int]$rows[0].SessionId; Sid = [string]$owner.Sid }
}
function Test-Listening([int]$Id) {
    @(Get-NetTCPConnection -State Listen -LocalPort 8181 -ErrorAction SilentlyContinue | Where-Object { $_.OwningProcess -eq $Id }).Count -eq 1
}
# The certificate of an old version can be expired; the port already proves
# which process answers, and only the connection state is read.
function Get-OldHealth {
    $name = 'localhost.gourmelyhub.busticco.com'
    $reply = & 'C:\Windows\System32\curl.exe' --disable --silent --insecure --max-time 5 --noproxy '*' --resolve "$($name):8181:127.0.0.1" "https://$($name):8181/health"
    if ($LASTEXITCODE -eq 0 -and $reply) { try { return ($reply | ConvertFrom-Json) } catch { return } }
}

function Get-StationSettings {
    if (![IO.File]::Exists($StationConfig)) { return }
    $value = [IO.File]::ReadAllText($StationConfig) | ConvertFrom-Json
    $names = @($value.PSObject.Properties | ForEach-Object { $_.Name })
    $server = 'https://api-gourmelyhub.busticco.com'
    if ('serverUrl' -in $names -and $value.serverUrl) { $server = [string]$value.serverUrl }
    [pscustomobject]@{ Paired = ('stationToken' -in $names -and [bool]$value.stationToken); Server = $server }
}
# Any answer from the server, even an error page, proves that it can be reached.
function Test-ServerReachable {
    $station = Get-StationSettings
    if (!$station) { return $false }
    & 'C:\Windows\System32\curl.exe' --disable --silent --output NUL --max-time 10 $station.Server
    $LASTEXITCODE -eq 0
}

# ---- before any change ------------------------------------------------------
function Get-Before {
    $edition = Get-Edition
    if ($edition.Kind -eq 'legacy' -and $edition.Version -notin '0.1.7', '0.1.8', '0.1.9') {
        throw "La versión instalada es $($edition.Version). Primero hay que actualizarla a la 0.1.7 o posterior."
    }
    if ((Get-CimInstance Win32_OperatingSystem).OSArchitecture -notmatch '64') { throw 'Este programa necesita Windows de 64 bits.' }
    if ((Get-PSDrive C).Free -lt 500MB) { throw 'Falta espacio en el disco C. Libera al menos 500 MB.' }
    if (!(Test-InstallerIdle)) { throw 'Windows está instalando otro programa. Espera a que termine y vuelve a intentarlo.' }
    # The service has no user, so it does not see printers that belong to one.
    $shared = @(Get-UserHives '\Printers\Connections' | Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { Get-ChildItem -LiteralPath $_ })
    if ($shared.Count) {
        throw "La impresora «$($shared[0].PSChildName.Replace(',', '\'))» está compartida desde otro computador. Instálala aquí como impresora de red de este computador y vuelve a intentarlo."
    }
    $station = Get-StationSettings
    $program = $null; $listening = $false; $hash = ''
    if ($edition.Kind -ne 'absent') { $hash = Get-ProgramHash }
    if ($edition.Kind -eq 'legacy') {
        $program = Get-OldProgram
        if ($program) { $listening = Test-Listening $program.Id }
        if ($listening) {
            $health = Get-OldHealth
            if ($health -and $health.relay.paired -and !$health.relay.connected -and (Test-ServerReachable)) {
                throw 'El programa actual no está conectado con GourmelyHub. Revisa la estación antes de actualizar.'
            }
        }
    }
    [pscustomobject]@{
        Kind = $edition.Kind; Version = $edition.Version; Hash = $hash
        Paired = [bool]($station -and $station.Paired)
        Running = [bool]$program; Listening = $listening
        Id = $(if ($program) { $program.Id } else { 0 })
        Sid = $(if ($program) { $program.Sid } else { '' })
    }
}

# Windows keeps the original package of everything it installs. Prove, before
# touching anything, that this copy contains the very program that is running.
function Save-Previous($Before) {
    if ($Before.Kind -eq 'absent') { return }
    $code = (@(Get-Registration))[0].Code
    $installer = New-Object -ComObject WindowsInstaller.Installer
    $cached = $installer.GetType().InvokeMember('ProductInfo', 'GetProperty', $null, $installer, @($code, 'LocalPackage'))
    [void][Runtime.InteropServices.Marshal]::ReleaseComObject($installer)
    # A cleaned-up Windows can lose it. The kit can then bring the same package.
    $sources = @($cached) + @(Get-ChildItem -LiteralPath $SetupRoot -Filter 'respaldo-*.msi' | ForEach-Object { $_.FullName })
    $same = $false
    foreach ($source in $sources) {
        if (!$source -or ![IO.File]::Exists($source)) { continue }
        [IO.File]::Copy($source, (Join-Path $SetupRoot 'anterior.msi'), $true)
        if (Test-PackageImage $Before.Hash) { $same = $true; break }
    }
    if (!$same) { throw 'No se pudo preparar el regreso a la versión anterior. No se cambió nada.' }
    if ($Before.Paired -and $Before.Kind -eq 'legacy') {
        $history = Join-Path $SetupRoot 'history.dpapi'
        if ([IO.File]::Exists($history)) { [IO.File]::Delete($history) }
        Save-TrialHistory
    }
}
function Test-PackageImage([string]$Hash) {
    $trial = Join-Path $SetupRoot 'prueba'
    if (Test-Path -LiteralPath $trial) { Remove-Item -LiteralPath $trial -Recurse -Force }
    [void](New-Item -ItemType Directory -Path $trial)
    $code = Wait-Msi "/a `"$(Join-Path $SetupRoot 'anterior.msi')`" /qn TARGETDIR=`"$trial`""
    $image = @(Get-ChildItem -LiteralPath $trial -Recurse -File -Filter 'print-bridge.exe')
    $same = $code -eq 0 -and $image.Count -eq 1 -and (Get-FileHash -LiteralPath $image[0].FullName -Algorithm SHA256).Hash -eq $Hash
    Write-SetupLog "previous-package-$code-$same"
    Remove-Item -LiteralPath $trial -Recurse -Force
    $same
}
function Assert-StationKept([switch]$Restored) {
    if ([IO.File]::Exists((Join-Path $SetupRoot 'history.dpapi'))) { Assert-TrialHistory -Restored:$Restored }
}

# A minute without new jobs. Old stuck jobs are nobody's ticket: leave them.
function Wait-PrintersQuiet {
    $until = [datetime]::Now.AddMinutes(5)
    $quiet = 0
    while ($quiet -lt 2) {
        $jobs = @(Get-CimInstance Win32_PrintJob -OperationTimeoutSec 20 | Where-Object {
            !$_.TimeSubmitted -or $_.TimeSubmitted -gt [datetime]::Now.AddSeconds(-60)
        })
        if ($jobs.Count) { $quiet = 0 } else { $quiet++ }
        if ([datetime]::Now -gt $until) { throw 'Printers are busy.' }
        if ($quiet -lt 2) { Update-Notice; Start-Sleep -Seconds 3 }
    }
}
function Stop-OldProgram($Before) {
    if ($Before.Kind -ne 'legacy') { return }
    $program = Get-OldProgram
    if ($program) {
        $process = Get-Process -Id $program.Id
        try {
            $null = $process.Handle
            if ($process.Path -ne $ProgramExe) { throw 'Unexpected program.' }
            $process.Kill()
            if (!$process.WaitForExit(15000)) { throw 'The previous program did not close.' }
        } finally { $process.Dispose() }
    }
    if (Get-OldProgram) { throw 'The previous program opened again.' }
}

# ---- Windows Installer ------------------------------------------------------
function Test-InstallerIdle {
    if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\InProgress') { return $false }
    $server = Get-CimInstance Win32_Service -Filter "Name='msiserver'"
    @(Get-CimInstance Win32_Process -Filter "Name='msiexec.exe'" | Where-Object { !$server -or $_.ProcessId -ne $server.ProcessId }).Count -eq 0
}
function Wait-InstallerIdle {
    for ($i = 0; $i -lt 150; $i++) {
        if (Test-InstallerIdle) { return }
        Update-Notice
        Start-Sleep -Seconds 2
    }
    throw 'Windows Installer is still working.'
}
# Never kill msiexec. If it is still working the task tries again later.
function Wait-Msi([string]$Arguments) {
    $process = Start-Process -FilePath $MsiExec -ArgumentList $Arguments -PassThru
    try {
        $null = $process.Handle
        for ($i = 0; $i -lt 300; $i++) {
            if ($process.WaitForExit(2000)) { return $process.ExitCode }
            Update-Notice
        }
        throw 'Windows Installer is taking too long.'
    } finally { $process.Dispose() }
}
function Invoke-Msi([ValidateSet('install', 'remove', 'previous')][string]$Operation) {
    Assert-Kit
    $file = Join-Path $SetupRoot $(if ($Operation -eq 'previous') { 'anterior.msi' } else { 'service.msi' })
    $verb = if ($Operation -eq 'remove') { '/x' } else { '/i' }
    $log = Join-Path $SetupRoot "$Operation.msi.log"
    $code = Wait-Msi "$verb `"$file`" /qn /norestart /l* `"$log`""
    Write-SetupLog "msi-$Operation-$code"
    # 3010: done, and an open window only delays deleting the old file.
    if ($code -ne 0 -and !($code -eq 3010 -and $Operation -eq 'remove')) { throw "Windows Installer: $Operation $code" }
}

# ---- is the new program working ---------------------------------------------
function Read-ServiceStatus {
    $pipe = New-Object IO.Pipes.NamedPipeClientStream('.', 'GourmelyPrint.Connect', [IO.Pipes.PipeDirection]::InOut,
        [IO.Pipes.PipeOptions]::Asynchronous, [Security.Principal.TokenImpersonationLevel]::Identification)
    try {
        $pipe.Connect(3000)
        $line = [Text.Encoding]::ASCII.GetBytes('{"op":"status"}' + "`n")
        $pipe.Write($line, 0, $line.Length)
        $reader = New-Object IO.StreamReader($pipe, [Text.Encoding]::UTF8)
        $answer = $reader.ReadLineAsync()
        if (!$answer.Wait(15000)) { throw 'No answer from the service.' }
        $answer.Result | ConvertFrom-Json
    } finally { $pipe.Dispose() }
}
# `Paired` null: whatever it is now. A computer without internet is not a
# failed installation; a reachable server that never connects is.
function Assert-ServiceHealthy([string]$Version, $Paired) {
    $start = [datetime]::Now
    $until = $start.AddMinutes(3)
    $why = 'no answer'
    while ([datetime]::Now -lt $until) {
        Update-Notice
        try {
            $status = Read-ServiceStatus
            $why = "version=$($status.version) paired=$($status.paired) connected=$($status.connected) printers=$($status.printers)"
            $station = $null -eq $Paired -or $status.paired -eq $Paired
            if ($status.ok -and $status.version -eq $Version -and $station) {
                if (!$status.paired -or $status.connected) { return }
                # Right after a power cut the router also needs its time.
                if ([datetime]::Now -gt $start.AddSeconds(90) -and !(Test-ServerReachable)) { Write-SetupLog 'healthy-without-internet'; return }
            }
        } catch { $why = $_.Exception.Message }
        Start-Sleep -Seconds 3
    }
    throw "The service is not healthy: $why"
}

# ---- the previous program comes back ----------------------------------------
function Test-SignedIn([string]$Sid) {
    foreach ($shell in @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'")) {
        if ((Invoke-CimMethod -InputObject $shell -MethodName GetOwnerSid).Sid -eq $Sid) { return $true }
    }
    $false
}
function Start-AsUser([string]$Name, [string]$Sid, [string]$Execute, [string]$Argument) {
    $options = @{ Execute = $Execute }
    if ($Argument) { $options.Argument = $Argument }
    $action = New-ScheduledTaskAction @options
    $principal = New-ScheduledTaskPrincipal -UserId $Sid -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    [void](Register-ScheduledTask -TaskName $Name -TaskPath '\' -Action $action -Principal $principal -Settings $settings -Force)
    Start-ScheduledTask -TaskName $Name -TaskPath '\'
}
function Remove-Task([string]$Name) {
    if (Get-ScheduledTask -TaskName $Name -TaskPath '\' -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $Name -TaskPath '\' -Confirm:$false
    }
}
function Restore-OldProgram($Before) {
    if (!$Before.Running) { return }
    if (!(Get-OldProgram)) {
        # Its own logon entry is still there and opens it at the next sign-in.
        if (!(Test-SignedIn $Before.Sid)) { Write-SetupLog 'previous-waits-for-sign-in'; return }
        Start-AsUser $OpenTask $Before.Sid $ProgramExe ''
    }
    # On 30 Dec 2026 a real till needed about a minute before it listened.
    $until = [datetime]::Now.AddMinutes(3)
    $steady = 0
    while ([datetime]::Now -lt $until) {
        Update-Notice
        $program = Get-OldProgram
        if ($program -and $program.Sid -eq $Before.Sid -and (!$Before.Listening -or (Test-Listening $program.Id))) { $steady++ } else { $steady = 0 }
        if ($steady -ge 3) { Remove-Task $OpenTask; return }
        Start-Sleep -Seconds 2
    }
    throw 'The previous program did not open.'
}

# ---- the old ways of starting -----------------------------------------------
# Only of the users that are signed in. In any other session the old entry
# starts the new program, which sees its own service and closes in silence.
function Get-UserHives([string]$Key) {
    Get-ChildItem 'Registry::HKEY_USERS' -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^S-1-5-21-[\d-]+$' } |
        ForEach-Object { "Registry::HKEY_USERS\$($_.PSChildName)$Key" }
}
function Remove-OldStart {
    $saved = Join-Path $SetupRoot 'arranque-anterior'
    if (!(Test-Path -LiteralPath $saved)) { [void](New-Item -ItemType Directory -Path $saved) }
    $entries = @(foreach ($path in @(Get-UserHives '\Software\Microsoft\Windows\CurrentVersion\Run') + 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run') {
        if (!(Test-Path -LiteralPath $path)) { continue }
        $key = Get-Item -LiteralPath $path
        foreach ($name in $key.GetValueNames()) {
            $value = [string]$key.GetValue($name)
            if ($value -like '*\GourmelyPrint Bridge\print-bridge.exe*') { [pscustomobject]@{ Path = $path; Name = $name; Value = $value } }
        }
    })
    $list = Join-Path $saved 'run.json'
    if ($entries.Count -and ![IO.File]::Exists($list)) {
        [IO.File]::WriteAllText($list, (ConvertTo-Json -InputObject $entries -Compress))
    }
    foreach ($entry in $entries) { Remove-ItemProperty -LiteralPath $entry.Path -Name $entry.Name }
    foreach ($task in @(Get-ScheduledTask | Where-Object { $_.TaskName -ne $OpenTask })) {
        $programs = @($task.Actions | Where-Object { $_.PSObject.Properties['Execute'] -and $_.Execute } | ForEach-Object { $_.Execute.Trim('"') })
        if ($ProgramExe -notin $programs) { continue }
        $xml = Export-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath
        $file = Join-Path $saved ('tarea-' + [guid]::NewGuid().ToString('N') + '.json')
        [IO.File]::WriteAllText($file, (ConvertTo-Json -Compress @{ Name = $task.TaskName; Path = $task.TaskPath; Xml = [string]$xml }))
        Unregister-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath -Confirm:$false
    }
    Remove-Task $OpenTask
}
function Restore-OldStart {
    $saved = Join-Path $SetupRoot 'arranque-anterior'
    if (!(Test-Path -LiteralPath $saved)) { return }
    $list = Join-Path $saved 'run.json'
    if ([IO.File]::Exists($list)) {
        foreach ($entry in @([IO.File]::ReadAllText($list) | ConvertFrom-Json | ForEach-Object { $_ })) {
            if (Test-Path -LiteralPath $entry.Path) { Set-ItemProperty -LiteralPath $entry.Path -Name $entry.Name -Value $entry.Value }
        }
    }
    foreach ($file in Get-ChildItem -LiteralPath $saved -Filter 'tarea-*.json') {
        $task = [IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json
        [void](Register-ScheduledTask -TaskName $task.Name -TaskPath $task.Path -Xml $task.Xml -Force)
    }
}

# ---- somebody always finishes -----------------------------------------------
function Register-Resume {
    $action = New-ScheduledTaskAction -Execute $PowerShellExe -WorkingDirectory $SetupRoot `
        -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$SetupRoot\setup.ps1`" -Resume"
    $principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 30)
    $again = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 1)
    [void](Register-ScheduledTask -TaskName $ResumeTask -TaskPath '\' -Action $action -Principal $principal -Settings $settings `
        -Trigger @((New-ScheduledTaskTrigger -AtStartup), $again) -Force)
    if (!(Get-ScheduledTask -TaskName $ResumeTask -TaskPath '\')) { throw 'No task to finish the installation.' }
}
function Unregister-Resume {
    foreach ($name in $NoticeTask, $OpenTask, $ResumeTask) { Remove-Task $name }
}

# ---- the big notice ---------------------------------------------------------
# Best effort from start to end: the notice can never decide the installation.
function Set-Notice([string]$Text) {
    $script:NoticeText = $Text
    try { if ([IO.Directory]::Exists($NoticeRoot)) { [IO.File]::WriteAllText((Join-Path $NoticeRoot 'estado.txt'), $Text) } } catch { return }
}
function Update-Notice { if (Get-Variable NoticeText -Scope Script -ErrorAction SilentlyContinue) { Set-Notice $script:NoticeText } }
function Start-Notice($Before) {
    try {
        $sid = $Before.Sid
        if (!$sid) {
            $shell = @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'")
            if (!$shell.Count) { return }
            $sid = [string](Invoke-CimMethod -InputObject $shell[0] -MethodName GetOwnerSid).Sid
        }
        if (![IO.Directory]::Exists($NoticeRoot)) { [void][IO.Directory]::CreateDirectory($NoticeRoot) }
        [IO.File]::Copy((Join-Path $SetupRoot 'aviso.ps1'), (Join-Path $NoticeRoot 'aviso.ps1'), $true)
        Set-Notice 'instalando'
        Start-AsUser $NoticeTask $sid $PowerShellExe "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$NoticeRoot\aviso.ps1`""
    } catch { Write-SetupLog 'no-notice' $_ }
}

# ---- the package itself -----------------------------------------------------
$KitFiles = 'aviso.ps1', 'flow.ps1', 'history.ps1', 'machine.ps1', 'service.msi', 'setup.ps1', 'version.txt'
function Assert-Kit([string]$Root = $SetupRoot) {
    $expected = @([IO.File]::ReadAllLines((Join-Path $Root 'SHA256SUMS')) | Where-Object { $_ })
    $actual = @(foreach ($name in $KitFiles) {
        (Get-FileHash -LiteralPath (Join-Path $Root $name) -Algorithm SHA256).Hash.ToLowerInvariant() + "  $name"
    })
    if (($expected -join "`n") -cne ($actual -join "`n")) { throw 'Los archivos del instalador están incompletos o cambiaron. Descárgalo de nuevo.' }
}
