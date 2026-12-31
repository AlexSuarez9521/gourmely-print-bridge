# What the installer does to Windows. Windows PowerShell 5.1, elevated.
# Fixed paths only; nothing here comes from the network or from a user's file.

# Whoever opens this one leaves it the list of module folders. The one of
# PowerShell 7 hides the modules of Windows, and then not even Get-FileHash
# exists. Always the folders of this Windows, whoever starts the installer.
if ($env:SystemRoot) { $env:PSModulePath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\Modules;$env:ProgramFiles\WindowsPowerShell\Modules" }
# Everything that the installer calls, also on the way back. It is checked
# before any change: a step that cannot run is not found halfway.
$Commands = @'
Add-Type ConvertFrom-Json ConvertTo-Json Copy-Item Export-ScheduledTask ForEach-Object Get-Acl Get-ChildItem Get-CimClass Get-CimInstance Get-Date
Get-FileHash Get-Item Get-ItemProperty Get-NetTCPConnection Get-Printer Get-Process Get-PSDrive Get-ScheduledTask Get-Variable
Invoke-CimMethod Join-Path New-CimInstance New-Item New-Object New-ScheduledTaskAction New-ScheduledTaskPrincipal New-ScheduledTaskSettingsSet
New-ScheduledTaskTrigger New-TimeSpan Out-Null Register-ScheduledTask Remove-Item Remove-ItemProperty Set-Acl Set-ItemProperty
Set-StrictMode Split-Path Start-Process Start-ScheduledTask Start-Service Start-Sleep Stop-Process Test-Path
Unregister-ScheduledTask Where-Object Write-Host
C:\Windows\System32\curl.exe C:\Windows\System32\msiexec.exe C:\Windows\System32\reg.exe C:\Windows\System32\sc.exe
'@ -split '\s+' | Where-Object { $_ }
function Assert-Commands {
    foreach ($name in $Commands) {
        if (!(Get-Command $name -ErrorAction SilentlyContinue)) { throw "A este Windows le falta «$name», que el instalador necesita. No se cambió nada. Escribe a soporte." }
    }
}

$SetupRoot = 'C:\Program Files\GourmelyPrint Setup'
$NoticeRoot = 'C:\Program Files\GourmelyPrint Aviso'
$ProgramExe = 'C:\Program Files\GourmelyPrint Bridge\print-bridge.exe'
$StationConfig = 'C:\ProgramData\GourmelyPrint\config.json'
$PowerShellExe = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
# Outside the folder, so that the folder can be replaced while it is held.
$LockFile = 'C:\Program Files\GourmelyPrint Setup.lock'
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
        $path = Join-Path $SetupRoot 'setup.log'
        # The task can insist for days. A full disk helps nobody.
        if ([IO.File]::Exists($path) -and (Get-Item -LiteralPath $path).Length -gt 1MB) { return }
        [IO.File]::AppendAllText($path, $row + [Environment]::NewLine)
    } catch { return }
}

function Get-KitVersion {
    $version = [IO.File]::ReadAllText((Join-Path $SetupRoot 'version.txt')).Trim()
    if ($version -notmatch '^\d+\.\d+\.\d+$') { throw 'Invalid package version.' }
    $version
}

# ---- state that survives a power cut ----------------------------------------
function New-SetupState([string]$Version, $Before) {
    [pscustomobject]@{ Version = $Version; Before = $Before; Phase = ''; Later = $false; Since = Get-Stamp; Tidy = $false }
}
# When this attempt began, as text that PowerShell does not turn into a date.
function Get-Stamp { [string][datetime]::UtcNow.Ticks }
function Write-Whole([string]$Path, [string]$Text) {
    $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
    $file = [IO.File]::Open("$Path.new", 'Create', 'Write', 'None')
    try { $file.Write($bytes, 0, $bytes.Length); $file.Flush($true) } finally { $file.Dispose() }
    # An antivirus can hold the file for a moment.
    for ($i = 1; ; $i++) {
        try {
            if ([IO.File]::Exists($Path)) { [IO.File]::Replace("$Path.new", $Path, [NullString]::Value) }
            else { [IO.File]::Move("$Path.new", $Path) }
            return
        } catch { if ($i -ge 10) { throw }; Start-Sleep -Milliseconds 200 }
    }
}
function Save-State($State) {
    $text = $State | ConvertTo-Json -Depth 5 -Compress
    # What there was before never changes again: a second copy of it.
    if ($State.Phase -eq 'prepared') { Write-Whole (Join-Path $SetupRoot 'state-first.json') $text }
    Write-Whole (Join-Path $SetupRoot 'state.json') $text
}
function Read-State {
    $path = Join-Path $SetupRoot 'state.json'
    if (![IO.File]::Exists($path)) { return }
    try {
        $state = [IO.File]::ReadAllText($path) | ConvertFrom-Json
        if (!$state.Before.Kind -or !$state.Phase) { throw 'Incomplete state.' }
        return $state
    } catch { Write-SetupLog 'state-damaged' $_ }
    # A disk can lose the last thing written when the power goes.
    $state = [IO.File]::ReadAllText((Join-Path $SetupRoot 'state-first.json')) | ConvertFrom-Json
    $state.Phase = 'installing'
    $state
}

# One at a time: the person's window, a second double click, or the task.
function Enter-Setup {
    try { [IO.File]::Open($LockFile, 'OpenOrCreate', 'ReadWrite', 'None') } catch { return }
}

# ---- what is installed ------------------------------------------------------
function Get-Registration {
    foreach ($item in Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall') {
        if ($item.GetValue('DisplayName') -eq 'GourmelyPrint Bridge') {
            [pscustomobject]@{ Code = $item.PSChildName; Version = (([string]$item.GetValue('DisplayVersion') -split '\.')[0..2] -join '.') }
        }
    }
}
function Get-PrintService { Get-CimInstance Win32_Service -Filter "Name='GourmelyPrint'" }
function Get-FileVersion {
    if (![IO.File]::Exists($ProgramExe)) { return }
    $text = [string][Diagnostics.FileVersionInfo]::GetVersionInfo($ProgramExe).FileVersion
    if ($text -match '^\d+\.\d+\.\d+') { return $Matches[0] }
    $registered = @(Get-Registration)
    if ($registered.Count -eq 1) { return $registered[0].Version }
    throw 'No se pudo leer la versión de GourmelyPrint. Escribe a soporte.'
}
# By what is really there. After a power cut the list of installed programs can
# show none or two, and the shop still has one program that prints.
function Get-Edition {
    $version = Get-FileVersion
    $service = Get-PrintService
    if ($service -and $version) { return [pscustomobject]@{ Kind = 'service'; Version = $version } }
    if (!$service -and $version -and [version]$version -lt [version]'0.2.0') { return [pscustomobject]@{ Kind = 'legacy'; Version = $version } }
    [pscustomobject]@{ Kind = $(if ($service -or $version -or @(Get-Registration).Count) { 'broken' } else { 'absent' }); Version = '' }
}
function Test-NewRegistered($State) { @(Get-Registration | Where-Object { $_.Version -eq $State.Version }).Count -gt 0 }
function Test-NewInstalled($State) {
    $now = Get-Edition
    $now.Kind -eq 'service' -and $now.Version -eq $State.Version -and (Test-NewRegistered $State)
}
function Test-PreviousRegistered($Before) { @(Get-Registration | Where-Object { $_.Version -eq $Before.Version }).Count -gt 0 }
function Get-ProgramHash { (Get-FileHash -LiteralPath $ProgramExe -Algorithm SHA256).Hash }

# The new program has the same path; its two processes say what they are.
function Get-DesktopRows {
    @(Get-CimInstance Win32_Process -Filter "Name='print-bridge.exe'" |
        Where-Object { $_.ExecutablePath -eq $ProgramExe -and $_.CommandLine -notmatch '--(service|engine|status|connect)\b' })
}
function Get-OldProgram {
    $rows = @(Get-DesktopRows)
    if ($rows.Count -gt 1) { throw 'GourmelyPrint está abierto en dos sesiones de Windows. Deja abierta solo la de la caja.' }
    if (!$rows.Count) { return }
    $owner = Invoke-CimMethod -InputObject $rows[0] -MethodName GetOwnerSid
    if ($owner.ReturnValue -ne 0) { throw 'No se pudo comprobar qué usuario tiene abierto GourmelyPrint.' }
    [pscustomobject]@{ Id = [int]$rows[0].ProcessId; Session = [int]$rows[0].SessionId; Sid = [string]$owner.Sid }
}
function Test-OldRunning { (Get-Edition).Kind -eq 'legacy' -and @(Get-DesktopRows).Count -gt 0 }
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
    if (Get-ScheduledTask | Where-Object { $_.TaskName -like 'GourmelyPrint-Trial*' }) {
        throw 'Queda una tarea de la prueba supervisada, que podría deshacer esta instalación. Quítala primero.'
    }
    $edition = Get-Edition
    # Remains of something that did not print anyway: install over them.
    if ($edition.Kind -eq 'broken') { Write-SetupLog 'remains-found'; $edition.Kind = 'absent' }
    if ($edition.Kind -eq 'legacy' -and $edition.Version -notin '0.1.7', '0.1.8', '0.1.9') {
        throw "La versión instalada es $($edition.Version). Primero hay que actualizarla a la 0.1.7 o posterior."
    }
    if ((Get-CimInstance Win32_OperatingSystem).OSArchitecture -notmatch '64') { throw 'Este programa necesita Windows de 64 bits.' }
    if ((Get-PSDrive C).Free -lt 500MB) { throw 'Falta espacio en el disco C. Libera al menos 500 MB.' }
    # Only a living one. The next installation clears what a power cut left.
    if ((Get-InstallerState) -eq 'busy') { throw 'Windows está instalando otro programa. Espera a que termine y vuelve a intentarlo.' }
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
        Printers = @(Get-Printer | Where-Object { $_.Type -eq 'Local' }).Count
    }
}

# Windows keeps the original package of everything it installs. Prove, before
# touching anything, that this copy contains the very program that is running.
function Save-Previous($Before) {
    if ($Before.Kind -eq 'absent') { return }
    # The program itself, for the day on which Windows Installer cannot help.
    $spare = Join-Path $SetupRoot 'anterior.exe'
    [IO.File]::Copy($ProgramExe, $spare, $true)
    if ((Get-FileHash -LiteralPath $spare -Algorithm SHA256).Hash -ne $Before.Hash) { throw 'No se pudo copiar el programa anterior. No se cambió nada.' }
    $cached = $null
    foreach ($row in @(Get-Registration)) {
        try {
            $installer = New-Object -ComObject WindowsInstaller.Installer
            $cached = $installer.GetType().InvokeMember('ProductInfo', 'GetProperty', $null, $installer, @($row.Code, 'LocalPackage'))
            [void][Runtime.InteropServices.Marshal]::ReleaseComObject($installer)
        } catch { Write-SetupLog 'no-cached-package' $_ }
    }
    # A cleaned-up Windows can lose it. The kit can then bring the same package.
    $sources = @($cached) + @(Get-ChildItem -LiteralPath $SetupRoot -Filter 'respaldo-*.msi' | ForEach-Object { $_.FullName })
    $same = $false
    foreach ($source in $sources) {
        if (!$source -or ![IO.File]::Exists($source)) { continue }
        [IO.File]::Copy($source, (Join-Path $SetupRoot 'anterior.msi'), $true)
        if (Test-PackageImage $Before.Hash) { $same = $true; break }
    }
    if (!$same) { throw 'No se pudo preparar el regreso a la versión anterior. No se cambió nada.' }
}
# After closing the old program, so that nothing changes during the copy.
function Save-StationCopy($Before) {
    if (!$Before.Paired -or $Before.Kind -ne 'legacy') { return }
    $history = Join-Path $SetupRoot 'history.dpapi'
    if ([IO.File]::Exists($history)) { [IO.File]::Delete($history) }
    Save-TrialHistory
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

# One whole minute without a ticket. The queue empties in a second, so the
# record that the program itself writes for every ticket also has to be still.
# Old stuck jobs are nobody's ticket: leave them.
function Get-LastTicket {
    $last = [datetime]::MinValue
    foreach ($name in 'print-jobs.jsonl', 'local-print-intents.jsonl') {
        $path = Join-Path (Split-Path $StationConfig) $name
        if ([IO.File]::Exists($path)) {
            $written = [IO.File]::GetLastWriteTime($path)
            if ($written -gt $last) { $last = $written }
        }
    }
    foreach ($job in @(Get-CimInstance Win32_PrintJob -OperationTimeoutSec 20)) {
        if ($job.TimeSubmitted -and $job.TimeSubmitted -gt $last) { $last = $job.TimeSubmitted }
    }
    $last
}
function Wait-PrintersQuiet {
    $until = [datetime]::Now.AddMinutes(10)
    while ([datetime]::Now -lt $until) {
        $last = Get-LastTicket
        # A record dated in the future is a wrong clock, not a ticket.
        if ($last -lt [datetime]::Now.AddSeconds(-60) -or $last -gt [datetime]::Now.AddMinutes(5)) { return }
        Update-Notice
        Start-Sleep -Seconds 3
    }
    throw 'La caja no dejó de imprimir en diez minutos. Inténtalo en un momento tranquilo.'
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
# Alive means working now: Windows holds this lock while it installs. The mark
# in the registry only says that something started, and a power cut leaves it
# there for ever.
function Test-InstallerLock {
    try { $lock = [Threading.Mutex]::OpenExisting('Global\_MSIExecute', [Security.AccessControl.MutexRights]::Synchronize) }
    catch [UnauthorizedAccessException] { return @(Get-InstallerClients).Count -gt 0 }
    catch { return $false }
    try {
        $free = $false
        try { $free = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $free = $true }
        if ($free) { $lock.ReleaseMutex() }
        !$free
    } finally { $lock.Dispose() }
}
function Get-InstallerClients {
    $server = Get-CimInstance Win32_Service -Filter "Name='msiserver'"
    @(Get-CimInstance Win32_Process -Filter "Name='msiexec.exe'" |
        Where-Object { (!$server -or $_.ProcessId -ne $server.ProcessId) -and $_.CommandLine -notmatch '-Embedding|/V\b' })
}
function Resolve-InstallerState([bool]$Lock, [bool]$Starting, [bool]$Mark) {
    if ($Lock -or $Starting) { 'busy' } elseif ($Mark) { 'suspended' } else { 'idle' }
}
function Get-InstallerState {
    # A client takes a moment to get the lock. An old one without it is only a
    # window that somebody left open.
    $starting = @(Get-InstallerClients | Where-Object { $_.CreationDate -gt [datetime]::Now.AddSeconds(-60) }).Count -gt 0
    Resolve-InstallerState (Test-InstallerLock) $starting (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\InProgress')
}
# Whose is it? Only what we started names our folder. Another program being
# installed on this computer (Office, an antivirus, a printer) is never ours.
function Get-InstallerOwner {
    $clients = @(Get-InstallerClients)
    if (@($clients | Where-Object { $_.CommandLine -notlike "*$SetupRoot*" }).Count) { return 'other' }
    if ($clients.Count) { 'ours' } else { 'unknown' }
}
# How long to wait for one that is working. Not at all for a stranger's: the
# way back by hand does not need Windows Installer. Six minutes for ours, whose
# slowest real one was 24 seconds; a minute and a half if nobody can tell.
function Test-InstallerStuck {
    $minutes = switch (Get-InstallerOwner) { 'other' { 0 } 'ours' { 6 } default { 1.5 } }
    (Get-Item -LiteralPath (Join-Path $SetupRoot 'state.json')).LastWriteTime -lt [datetime]::Now.AddMinutes(-$minutes)
}
function Clear-Installer([switch]$Now) {
    $until = [datetime]::Now.AddSeconds($(if ($Now) { 0 } else { 90 }))
    while ((Get-InstallerState) -eq 'busy' -and (Get-InstallerOwner) -ne 'other' -and [datetime]::Now -lt $until) { Update-Notice; Start-Sleep -Seconds 2 }
    if ((Get-InstallerState) -ne 'busy') { return }
    if ((Get-InstallerOwner) -ne 'ours') { throw 'Windows is installing something that is not proved to be ours. Left alone.' }
    # Our own process, and Windows' one that works for it at this moment.
    Write-SetupLog 'installer-stopped'
    $server = Get-CimInstance Win32_Service -Filter "Name='msiserver'"
    foreach ($id in @(@(Get-InstallerClients) | ForEach-Object { $_.ProcessId }) + @($server | ForEach-Object { $_.ProcessId })) {
        if ($id) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
    }
    Start-Sleep -Seconds 2
}
# While Windows Installer works on the way back, nobody prints. In the lab it
# took four minutes once, after a cut (31 Dec 2026). It gets a limit, shorter
# when the shop already lost its power; after that the way back is by hand.
$AfterCut = $false
function Set-AfterCut { $script:AfterCut = $true }
function Test-AfterCut { $script:AfterCut }
function Get-MsiLimit([string]$Operation) {
    if ($Operation -eq 'install') { if ($AfterCut) { 75 } else { 150 } } elseif ($AfterCut) { 45 } else { 90 }
}
function Wait-Msi([string]$Arguments, [int]$Seconds = 120) {
    $process = Start-Process -FilePath $MsiExec -ArgumentList $Arguments -PassThru
    try {
        $null = $process.Handle
        $until = [datetime]::Now.AddSeconds($Seconds)
        while ([datetime]::Now -lt $until) {
            if ($process.WaitForExit(1000)) { return $process.ExitCode }
            Update-Notice
        }
    } finally { $process.Dispose() }
    try { Clear-Installer -Now } catch { Write-SetupLog 'installer-not-stopped' $_ }
    throw "Windows Installer took more than $Seconds seconds."
}
# -Settle: only to make Windows undo what a power cut interrupted. Its result
# does not matter; what is on the disk afterwards does.
function Invoke-Msi([ValidateSet('install', 'remove', 'previous')][string]$Operation, [switch]$Settle, [switch]$Listing) {
    if ($Operation -eq 'install') { Assert-Kit }
    if ($Listing -and (Get-PrintService)) { throw 'There is a service.' }
    # What a cut left half created: the package refuses a service that is not on
    # Windows' list, and cannot replace a file that is running.
    if ($Operation -ne 'remove' -and (Get-PrintService) -and !@(Get-Registration | Where-Object { [version]$_.Version -ge [version]'0.2.0' }).Count) {
        Write-SetupLog 'loose-service'
        Remove-PrintService
    }
    $target = switch ($Operation) {
        'install' { "/i `"$(Join-Path $SetupRoot 'service.msi')`"" }
        'previous' { "/i `"$(Join-Path $SetupRoot 'anterior.msi')`"" }
        # By its registration: it works even without our own package.
        'remove' { "/x $(@(Get-Registration | Where-Object { [version]$_.Version -ge [version]'0.2.0' })[0].Code)" }
    }
    # Only files older than its own, and never close a program that uses them.
    if ($Listing) { $target += ' REINSTALLMODE=omus MSIRESTARTMANAGERCONTROL=Disable' }
    $log = Join-Path $SetupRoot "$Operation.msi.log"
    $code = Wait-Msi "$target /qn /norestart /l*! `"$log`"" (Get-MsiLimit $Operation)
    Write-SetupLog "msi-$Operation-$code"
    if ($Settle) { return }
    # 3010: done, and an open window only delays deleting the old file.
    if ($code -ne 0 -and !($code -eq 3010 -and $Operation -ne 'install')) { throw "Windows Installer: $Operation $code" }
}

# ---- is the new program working ---------------------------------------------
function Read-ServiceStatus {
    $pipe = New-Object IO.Pipes.NamedPipeClientStream('.', 'GourmelyPrint.Connect', [IO.Pipes.PipeDirection]::InOut,
        [IO.Pipes.PipeOptions]::Asynchronous, [Security.Principal.TokenImpersonationLevel]::Identification)
    try {
        $pipe.Connect(3000)
        # Another program with that name must not pass for a healthy service.
        $owner = $null
        try {
            $owner = $pipe.GetAccessControl().GetOwner([Security.Principal.SecurityIdentifier])
            $expected = (New-Object Security.Principal.NTAccount('NT SERVICE\GourmelyPrint')).Translate([Security.Principal.SecurityIdentifier])
        } catch { $owner = $null }
        if ($owner -and $owner.Value -ne $expected.Value) { throw 'Another program answers for the service.' }
        $line = [Text.Encoding]::ASCII.GetBytes('{"op":"status"}' + "`n")
        $pipe.Write($line, 0, $line.Length)
        $reader = New-Object IO.StreamReader($pipe, [Text.Encoding]::UTF8)
        $answer = $reader.ReadLineAsync()
        if (!$answer.Wait(15000)) { throw 'No answer from the service.' }
        $answer.Result | ConvertFrom-Json
    } finally { $pipe.Dispose() }
}
# Two independent ways to ask. On 31 Dec 2026 a fault in the first one made the
# installer remove a program that was working.
function Get-ServiceView {
    try { return Read-ServiceStatus } catch { $why = $_.Exception.Message }
    $row = @(Get-NetTCPConnection -State Listen -LocalPort 8181 -ErrorAction SilentlyContinue)
    $service = Get-PrintService
    if ($row.Count -eq 1 -and $service -and $service.State -eq 'Running') {
        $engine = Get-CimInstance Win32_Process -Filter "ProcessId=$($row[0].OwningProcess)"
        $health = Get-OldHealth
        if ($engine -and $engine.ParentProcessId -eq $service.ProcessId -and $health -and $health.ok) {
            if (!$script:SecondWay) { $script:SecondWay = $true; Write-SetupLog "asked-by-the-local-port ($why)" }
            return [pscustomobject]@{ ok = $true; version = $health.version; paired = $health.relay.paired; connected = $health.relay.connected; printers = $health.printer_count }
        }
    }
    throw $why
}
$SecondWay = $false
# A shop can already have a newer engine than its package. `Paired` null:
# whatever it is now. A computer without internet is not a
# failed installation; a reachable server that never connects is.
function Assert-ServiceHealthy([string]$Version, $Paired) {
    $start = [datetime]::Now
    $answered = $false
    $why = 'no answer'
    $said = ''
    while ([datetime]::Now -lt $start.AddMinutes(3)) {
        Update-Notice
        try {
            $service = Get-PrintService
            if ($service -and $service.State -eq 'Stopped') { Start-Service GourmelyPrint }
            $status = Get-ServiceView
            $answered = $true
            $local = @(Get-Printer | Where-Object { $_.Type -eq 'Local' }).Count
            $why = "version=$($status.version) paired=$($status.paired) connected=$($status.connected) printers=$($status.printers) of $local"
            $station = $null -eq $Paired -or $status.paired -eq $Paired
            # A program that sees none of the printers of this computer is not
            # printing. Seeing fewer is for a person to read in the log.
            $printers = $status.printers -gt 0 -or $local -eq 0
            if ($status.ok -and [version]$status.version -ge [version]$Version -and $station -and $printers) {
                if ($status.printers -lt $local) { Write-SetupLog "fewer-printers $why" }
                if (!$status.paired -or $status.connected) { return }
                # Right after a power cut the router also needs its time.
                if ([datetime]::Now -gt $start.AddSeconds(90) -and !(Test-ServerReachable)) { Write-SetupLog 'healthy-without-internet'; return }
            }
        } catch { $why = $_.Exception.Message }
        # Each new reason once: whoever reads this was not there.
        if ($why -ne $said) { $said = $why; Write-SetupLog "waiting $why" }
        # A program that never answered does not get the whole three minutes.
        if (!$answered -and [datetime]::Now -gt $start.AddSeconds(100)) { break }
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
# Can the previous program open and read its station right now?
function Test-OldReady($Before) {
    $why = if (![IO.File]::Exists($ProgramExe)) { 'no program' }
    elseif (Get-PrintService) { 'the service is there' }
    elseif ((Get-ProgramHash) -ne $Before.Hash) { 'another file' }
    else {
        $sid = Get-StationOwner $Before
        if ($sid -and [IO.File]::Exists($StationConfig)) {
            foreach ($path in (Split-Path $StationConfig), $StationConfig) {
                $rules = (Get-Acl -LiteralPath $path).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])
                if (!@($rules | Where-Object { $_.IdentityReference.Value -eq $sid -and $_.AccessControlType -eq 'Allow' -and $_.FileSystemRights -eq 'FullControl' }).Count) { 'the station belongs to another user'; break }
            }
        }
    }
    if ($why) { Write-SetupLog "previous-not-ready: $why"; return $false }
    $true
}
# The user whose program it was: the one that had it open, or the one that the
# package wrote down when it changed the owner.
function Get-StationOwner($Before) {
    if ($Before.Sid) { return $Before.Sid }
    $key = 'HKLM:\SOFTWARE\GourmelyPrint\Migration'
    if (Test-Path -LiteralPath $key) { (Get-Item -LiteralPath $key).GetValue('PreviousPrincipal') }
}
# Without waiting for Windows to forget it: nothing here keeps it open.
function Remove-PrintService {
    & 'C:\Windows\System32\sc.exe' config GourmelyPrint start= disabled | Out-Null
    & 'C:\Windows\System32\sc.exe' stop GourmelyPrint | Out-Null
    for ($i = 0; $i -lt 10; $i++) {
        $left = @(Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -match '--(service|engine)\b' -and $_.Name -in 'print-bridge.exe', 'engine-a.exe', 'engine-b.exe' })
        if (!$left.Count) { break }
        # Five seconds to finish a ticket, then it has to go.
        if ($i -ge 5) { foreach ($row in $left) { Stop-Process -Id $row.ProcessId -Force -ErrorAction SilentlyContinue } }
        Start-Sleep -Seconds 1
    }
    & 'C:\Windows\System32\sc.exe' delete GourmelyPrint | Out-Null
    # Its own mark: with it and without a service, the package refuses.
    Remove-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\GourmelyPrint\Installer' -Name ServiceProduct -ErrorAction SilentlyContinue
    for ($i = 0; $i -lt 5 -and (Get-PrintService); $i++) { Start-Sleep -Seconds 1 }
}
# An interrupted installation leaves a script that undoes it, and the next
# installer of ANY program runs it: days later it would bring one program back
# over the other. Other programs leave the same kind of script in the same
# folder, and theirs has to stay. The proof is inside: ours names our folder.
$InstallerScripts = 'C:\Config.Msi'
$InstallerBase = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer'
function Test-Ours([byte[]]$Bytes) {
    $latin = [Text.Encoding]::GetEncoding(28591)
    $text = $latin.GetString($Bytes)
    # As plain text and as the two-byte text that Windows also uses.
    foreach ($name in 'GourmelyPrint Bridge', $latin.GetString([Text.Encoding]::Unicode.GetBytes('GourmelyPrint Bridge'))) {
        if ($text.IndexOf($name, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
    }
    $false
}
function Get-Leftover($State) {
    $since = New-Object datetime([long]$State.Since, [DateTimeKind]::Utc)
    foreach ($script in @(Get-ChildItem -LiteralPath $InstallerScripts -Filter '*.rbs' -Force -ErrorAction SilentlyContinue)) {
        if ($script.LastWriteTimeUtc -lt $since) { continue }
        $ours = $false
        try {
            $file = [IO.File]::Open($script.FullName, 'Open', 'Read', 'ReadWrite, Delete')
            try { $bytes = New-Object byte[] $file.Length; [void]$file.Read($bytes, 0, $bytes.Length) } finally { $file.Dispose() }
            $ours = Test-Ours $bytes
        } catch { Write-SetupLog 'leftover-unreadable' $_ }
        [pscustomobject]@{ Path = $script.FullName; Ours = $ours }
    }
}
function Remove-Rollback($State) {
    foreach ($script in @(Get-Leftover $State)) {
        if (!$script.Ours) { Write-SetupLog "leftover-not-ours-left-alone $($script.Path)"; continue }
        # In use means that Windows is working with it: this fails and it stays.
        Remove-Item -LiteralPath $script.Path -Force
        if (Test-Path -LiteralPath "$InstallerBase\Rollback\Scripts") { Remove-ItemProperty -LiteralPath "$InstallerBase\Rollback\Scripts" -Name $script.Path -ErrorAction SilentlyContinue }
        Write-SetupLog 'interrupted-installation-forgotten'
    }
    if (Test-Path -LiteralPath "$InstallerBase\InProgress") {
        $key = Get-Item -LiteralPath "$InstallerBase\InProgress"
        $text = @($key.GetValueNames() | ForEach-Object { [string]$key.GetValue($_) }) -join ' '
        if ((Get-InstallerState) -ne 'busy' -and (Test-Ours ([Text.Encoding]::Unicode.GetBytes($text)))) { Remove-Item -LiteralPath "$InstallerBase\InProgress" -Recurse -Force }
        else { Write-SetupLog 'installer-mark-not-ours-left-alone' }
    }
}
# Something from these minutes is still there and could not be proved ours. For
# a month at most, the task stays and looks after every installation.
function Test-Leftover($State) {
    if ((New-Object datetime([long]$State.Since, [DateTimeKind]::Utc)) -lt [datetime]::UtcNow.AddDays(-30)) { return $false }
    @(Get-Leftover $State).Count -gt 0
}
# Is what we left still what is there?
function Test-StillRight($State) {
    if ($State.Phase -eq 'done') { return (Test-NewInstalled $State) }
    $State.Before.Kind -ne 'legacy' -or (Test-OldReady $State.Before)
}
# Without Windows Installer: remove the service, put the same file back and
# return the station to its user. Each part is tried even if another fails.
function Repair-OldProgram($State) {
    $Before = $State.Before
    Write-SetupLog 'by-hand'
    Try-Step 'hand-rollback' { Remove-Rollback $State }
    Try-Step 'hand-service' { if (Get-PrintService) { Remove-PrintService } }
    Try-Step 'hand-file' {
        if (![IO.File]::Exists($ProgramExe) -or (Get-ProgramHash) -ne $Before.Hash) {
            [void][IO.Directory]::CreateDirectory((Split-Path $ProgramExe))
            [IO.File]::Copy((Join-Path $SetupRoot 'anterior.exe'), $ProgramExe, $true)
        }
    }
    Try-Step 'hand-owner' {
        $sid = Get-StationOwner $Before
        if ($sid -and [IO.File]::Exists($StationConfig)) {
            if ($sid -notmatch '^S-1-5-21-\d+-\d+-\d+-\d+$') { throw 'Unexpected user.' }
            # The same permissions that every 0.1.x writes for its own user.
            $folder = Split-Path $StationConfig
            foreach ($name in 'config.json', 'config.json.tmp', 'local-print-intents.jsonl', 'local-print-intents.jsonl.tmp', 'local-print-intents.lock',
                'local-print-intents.lock.owner', 'print-jobs.jsonl', 'print-jobs.jsonl.tmp', 'print-jobs.lock', 'print-jobs.lock.owner') {
                $path = Join-Path $folder $name
                if (![IO.File]::Exists($path)) { continue }
                $rules = New-Object Security.AccessControl.FileSecurity
                $rules.SetSecurityDescriptorSddlForm("D:P(A;;FA;;;$sid)(A;;FA;;;SY)(A;;FA;;;BA)(A;;RC;;;OW)")
                Set-Acl -LiteralPath $path -AclObject $rules
            }
            $rules = New-Object Security.AccessControl.DirectorySecurity
            $rules.SetSecurityDescriptorSddlForm("D:P(A;OICI;FA;;;$sid)(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;RC;;;OW)")
            Set-Acl -LiteralPath $folder -AclObject $rules
            Remove-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\GourmelyPrint\Migration' -Name PreviousPrincipal -ErrorAction SilentlyContinue
        }
    }
}
# After the previous program is open: first it prints, then this.
function Remove-NewRegistration {
    foreach ($row in @(Get-Registration | Where-Object { [version]$_.Version -ge [version]'0.2.0' })) { Remove-Registration $row.Code }
}
# The new program prints and an older one is still on the list, with the same
# file. Uninstalling that one from the list would delete the program.
function Remove-OtherRegistration($State) {
    foreach ($row in @(Get-Registration | Where-Object { [version]$_.Version -lt [version]'0.2.0' })) {
        Write-SetupLog "older-version-off-the-list $($row.Version)"
        Remove-Registration $row.Code
    }
}
# Put the previous version back on Windows' list by its own package, while it
# prints. The file is already the same one: Windows may not touch it, close it
# or leave it to be replaced at the next start.
function Restore-Listing($State) {
    if (Test-PreviousRegistered $State.Before) { return }
    # With something pending, Windows would first undo it.
    if ((Test-Leftover $State) -or (Get-InstallerState) -eq 'busy') { throw 'Something else is pending. It prints without being on the list.' }
    Invoke-Msi 'previous' -Listing
}
# Windows writes a product code in its own order in some places.
function ConvertTo-Packed([string]$Code) {
    $parts = $Code.Trim('{}').ToUpperInvariant().Split('-')
    $turn = { param($text) $letters = $text.ToCharArray(); [array]::Reverse($letters); -join $letters }
    $pairs = { param($text) -join (0..($text.Length / 2 - 1) | ForEach-Object { & $turn $text.Substring($_ * 2, 2) }) }
    (& $turn $parts[0]) + (& $turn $parts[1]) + (& $turn $parts[2]) + (& $pairs $parts[3]) + (& $pairs $parts[4])
}
# The parts of a product, as its own package declares them. Nothing if neither of
# the two packages kept here is that product.
function Get-PackageParts([string]$Code) {
    $ask = { param($Object, [string]$Name, [string]$Kind, [object[]]$Values) $Object.GetType().InvokeMember($Name, $Kind, $null, $Object, $Values) }
    $held = New-Object Collections.ArrayList
    try {
        $installer = New-Object -ComObject WindowsInstaller.Installer
        [void]$held.Add($installer)
        foreach ($file in 'service.msi', 'anterior.msi') {
            $path = Join-Path $SetupRoot $file
            if (![IO.File]::Exists($path)) { continue }
            $package = & $ask $installer 'OpenDatabase' 'InvokeMethod' @($path, 0)
            [void]$held.Add($package)
            $rows = foreach ($query in "SELECT ``Value`` FROM ``Property`` WHERE ``Property``='ProductCode'", 'SELECT `ComponentId` FROM `Component`') {
                $view = & $ask $package 'OpenView' 'InvokeMethod' @($query)
                [void]$held.Add($view)
                [void](& $ask $view 'Execute' 'InvokeMethod' $null)
                while ($record = & $ask $view 'Fetch' 'InvokeMethod' $null) {
                    [void]$held.Add($record)
                    & $ask $record 'StringData' 'GetProperty' @(1)
                }
                [void](& $ask $view 'Close' 'InvokeMethod' $null)
            }
            if (@($rows)[0] -eq $Code) { return @($rows)[1..(@($rows).Count - 1)] | Where-Object { $_ } }
        }
    } finally {
        for ($i = $held.Count - 1; $i -ge 0; $i--) { if ($held[$i]) { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($held[$i]) } }
    }
}
# Only after returning by hand. While Windows believes that the new program is
# installed, installing it again would do nothing at all.
function Remove-Registration([string]$Code) {
    if ($Code -notmatch '^\{[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\}$') { throw 'Unexpected product code.' }
    $packed = ConvertTo-Packed $Code
    $family = ConvertTo-Packed '{12baec8a-ee4c-5a9a-ab76-9574525c0beb}'
    $machine = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\UserData\S-1-5-18'
    foreach ($path in "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\$Code", "HKLM:\SOFTWARE\Classes\Installer\Products\$packed",
        "HKLM:\SOFTWARE\Classes\Installer\Features\$packed", "$machine\Products\$packed") {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force }
    }
    foreach ($path in "HKLM:\SOFTWARE\Classes\Installer\UpgradeCodes\$family", "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\UpgradeCodes\$family") {
        if (Test-Path -LiteralPath $path) { Remove-ItemProperty -LiteralPath $path -Name $packed -ErrorAction SilentlyContinue }
    }
    # Windows keeps one key for each part of every program, tens of thousands in an
    # old computer. Only ours are opened, one at a time, and each one is closed:
    # walking them all once held 180,000 open while the till waited (31 Dec 2026).
    $all = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($machine.Substring(6) + '\Components')
    if ($all) {
        try {
            $names = @()
            try { $names = @(Get-PackageParts $Code | ForEach-Object { ConvertTo-Packed $_ }) } catch { Write-SetupLog 'parts-not-read' $_ }
            Write-SetupLog "parts-of-the-package $($names.Count)"
            if (!$names.Count) { $names = $all.GetSubKeyNames() }
            foreach ($name in $names) {
                $part = $all.OpenSubKey($name)
                if (!$part) { continue }
                try { $mine = $null -ne $part.GetValue($packed) } finally { $part.Close() }
                if ($mine) { Remove-ItemProperty -LiteralPath "$machine\Components\$name" -Name $packed }
            }
        } finally { $all.Close() }
    }
    Write-SetupLog 'registration-removed'
}
function Restore-OldProgram($Before) {
    if (!$Before.Running) { return }
    if (!@(Get-DesktopRows).Count) {
        # Its own logon entry is still there and opens it at the next sign-in.
        if (!(Test-SignedIn $Before.Sid)) { Write-SetupLog 'previous-waits-for-sign-in'; return }
        Start-AsUser $OpenTask $Before.Sid $ProgramExe ''
    }
    # On 30 Dec 2026 a real till needed about a minute before it listened.
    $start = [datetime]::Now
    $steady = 0
    while ([datetime]::Now -lt $start.AddMinutes(3)) {
        Update-Notice
        $rows = @(Get-DesktopRows)
        # Open and not there after 40 seconds: it does not start.
        if (!$rows.Count -and [datetime]::Now -gt $start.AddSeconds(40)) { break }
        if ($rows.Count -and (!$Before.Listening -or (Test-Listening ([int]$rows[0].ProcessId)))) { $steady++ } else { $steady = 0 }
        if ($steady -ge 3) { Write-SetupLog 'previous-open'; return }
        Start-Sleep -Seconds 2
    }
    if (!@(Get-DesktopRows).Count) { throw 'The previous program did not open.' }
    # It is open, and what comes from the server does not need that port.
    Write-SetupLog 'previous-open-without-local-port'
}

# ---- icons ------------------------------------------------------------------
# 0.1.x keeps its icons when it is upgraded, and they open the new program
# without a word: a cashier would click and see nothing. The one on the desktop
# now shows whether printing works; the old folder of the Start menu goes away,
# because the new one has its own. Copies are kept for the way back.
$MenuFolder = 'C:\ProgramData\Microsoft\Windows\Start Menu\Programs'
$OldIcons = @("$MenuFolder\GourmelyPrint Bridge\GourmelyPrint Bridge.lnk", 'C:\Users\Public\Desktop\GourmelyPrint Bridge.lnk')
$NewIcons = @("$MenuFolder\GourmelyPrint Bridge.lnk", "$MenuFolder\Conectar GourmelyPrint.lnk")
function Save-OldIcons([string]$Folder) {
    for ($i = 0; $i -lt $OldIcons.Count; $i++) {
        $copy = Join-Path $Folder "icono-$i.lnk"
        # The first copy is the original one. A second pass must not replace it.
        if ([IO.File]::Exists($OldIcons[$i]) -and ![IO.File]::Exists($copy)) { [IO.File]::Copy($OldIcons[$i], $copy) }
    }
    if ([IO.File]::Exists($OldIcons[0])) { [IO.File]::Delete($OldIcons[0]) }
    $menu = Split-Path $OldIcons[0]
    if ([IO.Directory]::Exists($menu) -and !@([IO.Directory]::GetFileSystemEntries($menu)).Count) { [IO.Directory]::Delete($menu) }
    if ([IO.File]::Exists($OldIcons[1])) {
        $shell = New-Object -ComObject WScript.Shell
        $icon = $shell.CreateShortcut($OldIcons[1])
        $icon.TargetPath = $ProgramExe
        $icon.Arguments = '--status'
        $icon.Save()
        [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
    }
}
function Restore-OldIcons([string]$Folder) {
    for ($i = 0; $i -lt $OldIcons.Count; $i++) {
        $copy = Join-Path $Folder "icono-$i.lnk"
        if (![IO.File]::Exists($copy)) { continue }
        [void][IO.Directory]::CreateDirectory((Split-Path $OldIcons[$i]))
        [IO.File]::Copy($copy, $OldIcons[$i], $true)
    }
}
# After a return by hand nobody removed them, and they open an error of Windows.
function Remove-NewIcons {
    if (Get-PrintService) { return }
    foreach ($path in $NewIcons) { if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) } }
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
    Try-Step 'icons' { Save-OldIcons $saved }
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
# The registry of a user who is signed out is a file. Open it, write, close it.
function Set-UserRun([string]$Sid, [string]$Name, [string]$Value) {
    $loaded = $false
    if (!(Test-Path -LiteralPath "Registry::HKEY_USERS\$Sid")) {
        $home1 = (Get-ItemProperty -LiteralPath "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$Sid").ProfileImagePath
        & 'C:\Windows\System32\reg.exe' load "HKU\$Sid" "$home1\NTUSER.DAT" | Out-Null
        if ($LASTEXITCODE) { throw 'The user registry could not be opened.' }
        $loaded = $true
    }
    try {
        $key = [Microsoft.Win32.Registry]::Users.CreateSubKey("$Sid\Software\Microsoft\Windows\CurrentVersion\Run")
        try { $key.SetValue($Name, $Value) } finally { $key.Dispose() }
    } finally {
        if ($loaded) {
            [gc]::Collect(); [gc]::WaitForPendingFinalizers()
            & 'C:\Windows\System32\reg.exe' unload "HKU\$Sid" | Out-Null
            if ($LASTEXITCODE) { Write-SetupLog 'user-registry-still-open' }
        }
    }
}
function Restore-OldStart {
    $saved = Join-Path $SetupRoot 'arranque-anterior'
    if (!(Test-Path -LiteralPath $saved)) { return }
    Try-Step 'icons' { Restore-OldIcons $saved }
    $list = Join-Path $saved 'run.json'
    if ([IO.File]::Exists($list)) {
        foreach ($entry in @([IO.File]::ReadAllText($list) | ConvertFrom-Json | ForEach-Object { $_ })) {
            if ($entry.Path -notmatch 'HKEY_USERS\\(S-1-5-21-[\d-]+)\\') {
                Try-Step 'start-machine' {
                    if (!(Test-Path -LiteralPath $entry.Path)) { [void](New-Item -Path $entry.Path -Force) }
                    Set-ItemProperty -LiteralPath $entry.Path -Name $entry.Name -Value $entry.Value }
                continue
            }
            $sid = $Matches[1]
            try { Set-UserRun $sid $entry.Name $entry.Value }
            catch {
                # The same effect without that file: a task of that user.
                Write-SetupLog 'start-by-task' $_
                Try-Step 'start-task' {
                    $account = (New-Object Security.Principal.SecurityIdentifier($sid)).Translate([Security.Principal.NTAccount]).Value
                    [void](Register-ScheduledTask -TaskName 'GourmelyPrint inicio' -TaskPath '\' -Force `
                        -Action (New-ScheduledTaskAction -Execute $ProgramExe) -Trigger (New-ScheduledTaskTrigger -AtLogOn -User $account) `
                        -Principal (New-ScheduledTaskPrincipal -UserId $sid -LogonType Interactive -RunLevel Limited) `
                        -Settings (New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries))
                }
            }
        }
    }
    foreach ($file in @(Get-ChildItem -LiteralPath $saved -Filter 'tarea-*.json')) {
        Try-Step 'start-saved-task' {
            $task = [IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json
            [void](Register-ScheduledTask -TaskName $task.Name -TaskPath $task.Path -Xml $task.Xml -Force)
        }
    }
}

# ---- somebody always finishes -----------------------------------------------
function Register-Resume([switch]$Watch) {
    $action = New-ScheduledTaskAction -Execute $PowerShellExe -WorkingDirectory $SetupRoot `
        -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$SetupRoot\setup.ps1`" -Resume"
    $principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 30)
    $again = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 1)
    $triggers = @((New-ScheduledTaskTrigger -AtStartup), $again)
    if ($Watch) {
        # The moment at which Windows Installer finishes with any program, and
        # every ten minutes in case that notice does not come.
        $event = New-CimInstance -CimClass (Get-CimClass -Namespace 'Root/Microsoft/Windows/TaskScheduler' -ClassName MSFT_TaskEventTrigger) -ClientOnly
        $event.Enabled = $true
        $event.Subscription = '<QueryList><Query Id="0" Path="Application"><Select Path="Application">*[System[Provider[@Name="MsiInstaller"] and (EventID=1042)]]</Select></Query></QueryList>'
        $triggers = @((New-ScheduledTaskTrigger -AtStartup), $event,
            (New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(10) -RepetitionInterval (New-TimeSpan -Minutes 10)))
    }
    [void](Register-ScheduledTask -TaskName $ResumeTask -TaskPath '\' -Action $action -Principal $principal -Settings $settings -Trigger $triggers -Force)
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

function Remove-Folder([string]$Path) {
    if ((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Carpeta inesperada. Escribe a soporte.' }
    Remove-Item -LiteralPath $Path -Recurse -Force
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
