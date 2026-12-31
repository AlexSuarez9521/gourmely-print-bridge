# Lab only. The pretend shop of lab.ps1 and cuts.ps1 on a disposable Windows.
$PSNativeCommandUseErrorActionPreference = $false
$exe = 'C:\Program Files\GourmelyPrint Bridge\print-bridge.exe'
$root = 'C:\Program Files\GourmelyPrint Setup'
$data = 'C:\ProgramData\GourmelyPrint'
$config = "$data\config.json"
$shell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$port = 18080
$hub = $null
# A clean Windows profile does not have this key.
if (!(Test-Path $run)) { [void](New-Item -Path $run -Force) }
if ((Test-Path $root) -or (Test-Path $data) -or (Test-Path $exe)) { throw 'Fresh runner required' }

function Say($text) { Write-Host "[$([datetime]::Now.ToString('HH:mm:ss'))] $text" }
function Check($ok, $text) { if (!$ok) { throw "FAILED: $text" }; Say "ok: $text" }
# Everything that is needed to understand a failure without another round.
function Show-File([string]$Path, [int]$Last = 60) {
    if (![IO.File]::Exists($Path)) { Write-Host "  ($Path does not exist)"; return }
    $file = [IO.File]::Open($Path, 'Open', 'Read', [IO.FileShare]'ReadWrite, Delete')
    try { $text = [IO.StreamReader]::new($file).ReadToEnd() } finally { $file.Dispose() }
    # Invented credentials, and still never in a public log.
    foreach ($secret in $secrets) { $text = $text.Replace($secret, '***') }
    Write-Host "  --- $Path"
    $text.TrimEnd().Split("`n") | Select-Object -Last $Last | ForEach-Object { Write-Host "  $($_.TrimEnd())" }
}
$secrets = [Collections.Generic.List[string]]::new()
function Show-Log {
    $parts = [ordered]@{
        service = { sc.exe queryex GourmelyPrint; sc.exe qc GourmelyPrint }
        processes = { Get-CimInstance Win32_Process | Where-Object Name -in 'print-bridge.exe', 'engine-a.exe', 'engine-b.exe', 'msiexec.exe', 'powershell.exe' | ForEach-Object { "$($_.ProcessId) parent=$($_.ParentProcessId) session=$($_.SessionId) $($_.CommandLine)" } }
        'port 8181' = { Get-NetTCPConnection -LocalPort 8181 -ErrorAction SilentlyContinue | ForEach-Object { "$($_.State) owner=$($_.OwningProcess)" } }
        'connection pipe' = { [IO.Directory]::GetFiles('\\.\pipe\') -like '*GourmelyPrint*' }
        'pipe answers' = { foreach ($i in 1, 2) { try { "$i $(Ask '{"op":"status"}' 2000 | ConvertTo-Json -Compress)" } catch { "$i $($_.Exception.Message)" } } }
        registered = { Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall' | Where-Object { $_.GetValue('DisplayName') -eq 'GourmelyPrint Bridge' } | ForEach-Object { "$($_.PSChildName) $($_.GetValue('DisplayVersion'))" } }
        marks = { reg.exe query 'HKLM\SOFTWARE\GourmelyPrint' /s }
        'Windows Installer' = { "mark=$(Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\InProgress') rollback=$(@(Get-Rollback).Count)"; reg.exe query 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\Rollback' /s 2>$null }
        file = { if ([IO.File]::Exists($exe)) { "$([Diagnostics.FileVersionInfo]::GetVersionInfo($exe).FileVersion) $((Get-FileHash $exe).Hash.Substring(0, 8))" } else { 'no program' } }
        station = { (Get-Acl $data -ErrorAction SilentlyContinue).Sddl; (Get-Acl $config -ErrorAction SilentlyContinue).Sddl }
        'logon entry' = { Test-RunEntry }
        tasks = { Get-ScheduledTask | Where-Object TaskName -like 'GourmelyPrint*' | ForEach-Object { "$($_.TaskName) $($_.State) last=$((Get-ScheduledTaskInfo $_).LastTaskResult)" } }
        printers = { Get-Printer | ForEach-Object { "$($_.Name) $($_.PrinterStatus) jobs=$($_.JobCount)" } }
        events = { Get-WinEvent -FilterHashtable @{ LogName = 'System', 'Application'; StartTime = (Get-Date).AddMinutes(-6) } -ErrorAction SilentlyContinue |
            Where-Object { $_.ProviderName -in 'Service Control Manager', 'MsiInstaller', 'Application Error', 'GourmelyPrint' } | Select-Object -First 25 | ForEach-Object { "$($_.TimeCreated.ToString('HH:mm:ss')) $($_.ProviderName) $($_.Id) $(($_.Message -split "`n")[0])" } }
    }
    Write-Host '######## state of the computer'
    foreach ($name in $parts.Keys) {
        Write-Host "  [$name]"
        try { & $parts[$name] | ForEach-Object { Write-Host "    $_" } } catch { Write-Host "    ? $($_.Exception.Message)" }
    }
    foreach ($path in "$root\setup.log", "$data\supervisor.log", "$data\engine.log") { try { Show-File $path } catch { Write-Host "  ? $path $($_.Exception.Message)" } }
    foreach ($log in Get-ChildItem "$root\*.msi.log" -ErrorAction SilentlyContinue) {
        Write-Host "  --- $($log.Name): actions that did not end well"
        Select-String -Path $log.FullName -Pattern 'Return value 3|returned actual error|error code|Error \d{4}|suspended' | Select-Object -Last 15 | ForEach-Object { Write-Host "  $($_.Line.Trim())" }
    }
    Write-Host '######## end of the state'
}
function Get-Rollback { try { [IO.Directory]::GetFiles('C:\Config.Msi', '*.rbs') } catch { } }
function Kinds { @(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall' | Where-Object { $_.GetValue('DisplayName') -eq 'GourmelyPrint Bridge' } | ForEach-Object { $_.GetValue('DisplayVersion') }) }
function Service { Get-CimInstance Win32_Service -Filter "Name='GourmelyPrint'" }
function Programs { @(Get-CimInstance Win32_Process -Filter "Name='print-bridge.exe'") }
# By command line: a hosted runner can itself live in session zero.
function UserPrograms { @(Programs | Where-Object { $_.CommandLine -notmatch '--(service|engine)\b' }) }
# Read it without getting in the way of the installer that replaces it.
function Phase {
    try {
        $file = [IO.File]::Open("$root\state.json", 'Open', 'Read', [IO.FileShare]'ReadWrite, Delete')
        try { ([IO.StreamReader]::new($file).ReadToEnd() | ConvertFrom-Json).Phase } finally { $file.Dispose() }
    } catch { '' }
}
function Tasks { @(Get-ScheduledTask | Where-Object TaskName -like 'GourmelyPrint*' | ForEach-Object TaskName) }
function Msi([string]$Arguments) {
    $p = Start-Process msiexec.exe -ArgumentList "$Arguments /qn /norestart" -PassThru -Wait
    if ($p.ExitCode -notin 0, 3010) { throw "msiexec $Arguments $($p.ExitCode)" }
}
function Start-Hub {
    $script:hub = Start-Process node -ArgumentList "`"$PSScriptRoot/hub.mjs`" $port" -PassThru -WindowStyle Hidden
    foreach ($i in 1..40) { if (Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue) { return }; Start-Sleep -Milliseconds 250 }
    throw 'No stand-in server'
}
function Stop-Hub { if ($hub) { $hub.Kill(); $hub.WaitForExit(); $script:hub = $null } }
# The same command that a remote session uses. Started from PowerShell 7 on
# purpose, with its module folders inherited: the first real run failed there.
function Start-Setup([string]$Extra = '', [string]$From = $Kit) {
    Start-Process $shell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$From\setup.ps1`" $Extra" -PassThru -NoNewWindow
}
function Invoke-SetupHere([int]$Expected, [string]$Extra = '', [string]$From = $Kit) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $p = Start-Setup $Extra $From
    $null = $p.Handle
    if (!$p.WaitForExit(720000)) { throw 'The installer did not finish' }
    if ($p.ExitCode -ne $Expected) { throw "FAILED: exit $($p.ExitCode), expected $Expected" }
    Say "installer finished with $Expected in $([int]$timer.Elapsed.TotalSeconds) s"
}
function Ask([string]$Line, [int]$Wait = 10000) {
    $pipe = [IO.Pipes.NamedPipeClientStream]::new('.', 'GourmelyPrint.Connect', 'InOut', 'Asynchronous', 'Identification')
    try {
        $pipe.Connect($Wait)
        $bytes = [Text.Encoding]::ASCII.GetBytes("$Line`n")
        $pipe.Write($bytes, 0, $bytes.Length)
        $answer = [IO.StreamReader]::new($pipe).ReadLineAsync()
        if (!$answer.Wait(60000)) { throw 'no answer' }
        $answer.Result | ConvertFrom-Json
    } finally { $pipe.Dispose() }
}
# Whatever the last case left, also after a failure.
function Reset-Computer {
    Stop-Hub
    Remove-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Installer' -Name DisableMSI -ErrorAction SilentlyContinue
    Get-ScheduledTask | Where-Object TaskName -like 'GourmelyPrint*' | Unregister-ScheduledTask -Confirm:$false
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -match 'setup\.ps1|aviso\.ps1' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    UserPrograms | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    foreach ($item in Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall' | Where-Object { $_.GetValue('DisplayName') -eq 'GourmelyPrint Bridge' }) {
        try { Msi "/x $($item.PSChildName)" } catch { Say "cleaning: $($_.Exception.Message)" }
    }
    if (Service) {
        Say 'cleaning: a service was left behind'
        Stop-Service GourmelyPrint -Force -ErrorAction SilentlyContinue
        sc.exe delete GourmelyPrint | Out-Null
    }
    Programs | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    foreach ($i in 1..15) { if (!(Service) -and !(Programs)) { break }; Start-Sleep -Seconds 1 }
    $stamp = [guid]::NewGuid()
    foreach ($path in $data, 'C:\ProgramData\GourmelyPrint.Updates') { if (Test-Path $path) { Rename-Item $path "$(Split-Path $path -Leaf)-$stamp" } }
    foreach ($path in $root, (Split-Path $exe), 'HKLM:\SOFTWARE\GourmelyPrint') { if (Test-Path $path) { Remove-Item $path -Recurse -Force } }
    Remove-ItemProperty -Path $run -Name 'GourmelyPrint Bridge' -ErrorAction SilentlyContinue
    foreach ($path in "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\GourmelyPrint Bridge", "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\GourmelyPrint Bridge.lnk",
        "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\Conectar GourmelyPrint.lnk", "$env:PUBLIC\Desktop\GourmelyPrint Bridge.lnk") {
        if (Test-Path $path) { Say "cleaning: $path was left"; Remove-Item $path -Recurse -Force }
    }
    if ((Kinds) -or (Service) -or (Programs)) { throw 'The computer is not clean' }
}
# A shop like Pizza Brava: paired, opened by a logon entry and by a task.
function New-Shop([string]$Package, [switch]$Unpaired) {
    Msi "/i `"$Package`""
    [void](New-Item -ItemType Directory $data)
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetSecurityDescriptorSddlForm("D:P(A;OICI;FA;;;$sid)(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;RC;;;OW)")
    Set-Acl -LiteralPath $data -AclObject $acl
    $station = @{
        serverUrl = "http://127.0.0.1:$port"; localAuth = 'secret'; label = 'Lab till'; roles = @()
        stationToken = [guid]::NewGuid().ToString('N'); localSecret = [guid]::NewGuid().ToString('N')
        stationId = [guid]::NewGuid().ToString(); tenantId = [guid]::NewGuid().ToString(); branchId = [guid]::NewGuid().ToString()
    }
    foreach ($name in 'stationToken', 'localSecret') { $secrets.Add($station[$name]) }
    if ($Unpaired) { foreach ($name in 'stationToken', 'stationId', 'tenantId', 'branchId', 'label') { $station.Remove($name) } }
    $station | ConvertTo-Json | Set-Content $config -Encoding utf8NoBOM
    $acl = [Security.AccessControl.FileSecurity]::new()
    $acl.SetSecurityDescriptorSddlForm("D:P(A;;FA;;;$sid)(A;;FA;;;SY)(A;;FA;;;BA)(A;;RC;;;OW)")
    Set-Acl -LiteralPath $config -AclObject $acl
    Set-ItemProperty -Path $run -Name 'GourmelyPrint Bridge' -Value "`"$exe`""
    $action = New-ScheduledTaskAction -Execute $exe
    [void](Register-ScheduledTask -TaskName 'GourmelyPrint Bridge' -Action $action -Trigger (New-ScheduledTaskTrigger -AtLogOn -User $sid))
    $script:before = @{ exe = (Get-FileHash $exe).Hash; config = (Get-FileHash $config).Hash }
    [void](Start-Process $exe -PassThru)
    $script:footprintOld = $null
    $listening = $false
    foreach ($i in 1..120) { if (Get-NetTCPConnection -State Listen -LocalPort 8181 -ErrorAction SilentlyContinue) { $listening = $true; break }; Start-Sleep -Milliseconds 500 }
    if (!$listening) { throw 'The previous program does not listen' }
    $ticket = Test-Ticket
    if ($ticket -ne 'one ticket') { throw "THE LAB IS WRONG, or this version does not print here: untouched previous program, $ticket" }
    $script:footprintOld = @(Get-Footprint)
    Set-Quiet
}
# The last ticket was two minutes ago.
function Set-Quiet {
    foreach ($name in 'print-jobs.jsonl', 'local-print-intents.jsonl') {
        if (Test-Path "$data\$name") { [IO.File]::SetLastWriteTime("$data\$name", [datetime]::Now.AddMinutes(-2)) }
    }
}
function Test-RunEntry { (Test-Path $run) -and $null -ne (Get-Item $run).GetValue('GourmelyPrint Bridge') }
# One check, one line, with what was found.
function Assert-New([string]$Name) {
    $kinds = @(Kinds); $service = Service; $rows = @(Programs); $user = @(UserPrograms)
    Check ($kinds.Count -eq 1 -and $kinds[0] -like '0.2.*') "$Name`: only the new version is registered [$($kinds -join ', ')]"
    Check ($service -and $service.State -eq 'Running') "$Name`: the service works [$(if ($service) { $service.State } else { 'no service' })]"
    Check ($service.StartMode -eq 'Auto') "$Name`: it starts with Windows [$($service.StartMode)]"
    Check ($rows.Count -eq 2 -and !$user.Count) "$Name`: one supervisor and one engine, nothing opened by a user [$($rows.Count), $($user.Count)]"
    Check (!@($rows | Where-Object SessionId -ne 0).Count) "$Name`: nothing in a user session [$(@($rows.SessionId) -join ', ')]"
    Check (!(Test-RunEntry)) "$Name`: no old logon entry"
    Check (!@(Tasks).Count) "$Name`: no task left [$(@(Tasks) -join ', ')]"
    Check ((Phase) -eq 'done') "$Name`: finished [$(Phase)]"
    $ticket = Test-Ticket
    Check ((Get-Who) -eq 'new' -and $ticket -eq 'one ticket') "$Name`: it prints [$(Get-Who), $ticket]"
    # The installer was the first caller; the person's window comes later.
    foreach ($turn in 1..3) { Check ((Ask '{"op":"status"}').ok) "$Name`: the connection window is answered, turn $turn" }
}
function Assert-Old([string]$Name) {
    $kinds = @(Kinds); $tasks = @(Tasks)
    Check ($kinds.Count -eq 1 -and $kinds[0] -like '0.1.*') "$Name`: only the previous version is registered [$($kinds -join ', ')]"
    Check (!(Service)) "$Name`: no service left"
    Check ((Get-FileHash $exe).Hash -eq $before.exe) "$Name`: the same file"
    Check ((Get-FileHash $config).Hash -eq $before.config) "$Name`: the same station"
    Check (Test-RunEntry) "$Name`: the logon entry is there"
    Check ($tasks.Count -eq 1 -and $tasks[0] -eq 'GourmelyPrint Bridge') "$Name`: its own task and no other [$($tasks -join ', ')]"
    if ((Test-Path "$root\setup.log") -and (Select-String -Path "$root\setup.log" -Pattern 'previous-waits-for-sign-in' -Quiet)) { Say "$Name`: no desktop session; opening was left for the next sign-in" }
    else { Check (@(Programs).Count -eq 1 -and @(UserPrograms).Count -eq 1) "$Name`: opened again for the same user [$(@(Programs).Count), $(@(UserPrograms).Count)]" }
    $ticket = Test-Ticket
    Check ((Get-Who) -eq 'old' -and $ticket -eq 'one ticket') "$Name`: it prints [$(Get-Who), $ticket]"
}

# Who prints? The one that has the local port, by its own command line. Not by
# the connection window: a fault there once hid a program that was printing.
function Get-Who {
    $who = foreach ($row in @(Get-NetTCPConnection -State Listen -LocalPort 8181 -ErrorAction SilentlyContinue)) {
        $owner = Get-CimInstance Win32_Process -Filter "ProcessId=$($row.OwningProcess)"
        if ($owner) { if ($owner.CommandLine -match '--engine\b') { 'new' } else { 'old' } }
    }
    $second = @(UserPrograms).Count - [int](@($who) -contains 'old')
    if (@($who) -contains 'old' -and $second -gt 0) { $who = @($who) + 'old' }
    @($who) -join '+'
}
# Everything that an installation leaves on the computer. By every road the shop
# has to end with the same.
function Get-Footprint {
    $service = Get-CimInstance Win32_Service -Filter "Name='GourmelyPrint'"
    if ($service) { "service $($service.State) $($service.StartMode) $($service.StartName) $($service.PathName)" } else { 'no service' }
    "listed $(@(Kinds) -join ', ')"
    "file $([Diagnostics.FileVersionInfo]::GetVersionInfo($exe).FileVersion) $((Get-FileHash $exe).Hash.Substring(0, 8))"
    "station $((Get-Acl $data).Sddl -replace '^.*?D:', '') $((Get-Acl $config).Sddl -replace '^.*?D:', '')"
    "logon entry $(Test-RunEntry)"
    "tasks $(@(Tasks | Sort-Object) -join ', ')"
    foreach ($place in "$env:ProgramData\Microsoft\Windows\Start Menu", "$env:APPDATA\Microsoft\Windows\Start Menu", "$env:PUBLIC\Desktop", "$env:USERPROFILE\Desktop") {
        Get-ChildItem $place -Recurse -Filter '*Gourmely*' -ErrorAction SilentlyContinue | Sort-Object FullName | ForEach-Object { "shortcut $($_.FullName)$(if ($_.Extension -eq '.lnk') { ' [' + (New-Object -ComObject WScript.Shell).CreateShortcut($_.FullName).Arguments + ']' })" }
    }
    foreach ($name in 'ServiceProduct', 'PreviousPrincipal') {
        $found = @(Get-ChildItem 'HKLM:\SOFTWARE\GourmelyPrint' -ErrorAction SilentlyContinue | Where-Object { $_.GetValue($name) }).Count
        "mark $name $found"
    }
    $pending = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue)
    "at the next start $(@($pending | ForEach-Object { $_.PendingFileRenameOperations } | Where-Object { $_ -like '*GourmelyPrint Bridge*' }).Count)"
    "undo scripts $(@(Get-Rollback).Count)"
}
# Always a list, also with nothing or with one: `(Compare-Footprint …).Count` is
# safe under StrictMode.
function Compare-Footprint([string[]]$Normal, [string[]]$Now = @(Get-Footprint)) {
    $lines = @(foreach ($row in @(Compare-Object $Normal $Now)) { "$(if ($row.SideIndicator -eq '<=') { 'missing' } else { 'extra' }): $($row.InputObject)" })
    , $lines
}
# And the proof: one ticket handed to Windows, once. The queue is paused and its
# port is a closed one of this computer, so the job stays there to be counted.
# Not the port FILE:, where Windows drops the job at once, paused or not: the
# fourth run counted zero tickets of programs that were printing.
. "$PSScriptRoot/../trial/channel.ps1"
function New-Queue {
    if (Get-Printer -Name CAJA -ErrorAction SilentlyContinue) { return }
    $driver = 'Generic / Text Only'
    if (!(Get-PrinterDriver -Name $driver -ErrorAction SilentlyContinue)) { Add-PrinterDriver -Name $driver }
    Add-PrinterPort -Name 'Lab-Closed' -PrinterHostAddress 127.0.0.1 -PortNumber 9
    Add-Printer -Name CAJA -DriverName $driver -PortName 'Lab-Closed'
    $target = Get-CimInstance Win32_Printer -Filter "Name='CAJA'"
    if ((Invoke-CimMethod -InputObject $target -MethodName Pause).ReturnValue -ne 0) { throw 'The queue is not paused' }
}
# How many jobs did this leave? Waits for the first one, and then a moment more
# for a second one that should not exist. Leaves the queue empty.
function Measure-Jobs([scriptblock]$Action) {
    if (@(Get-PrintJob -PrinterName CAJA).Count) { throw 'The queue was not empty' }
    $said = & $Action
    foreach ($i in 1..20) { if (@(Get-PrintJob -PrinterName CAJA).Count) { break }; Start-Sleep -Milliseconds 500 }
    Start-Sleep -Milliseconds 1500
    $jobs = @(Get-PrintJob -PrinterName CAJA)
    foreach ($job in $jobs) { Remove-PrintJob -PrinterName CAJA -ID $job.Id }
    foreach ($i in 1..20) { if (!@(Get-PrintJob -PrinterName CAJA).Count) { break }; Start-Sleep -Milliseconds 250 }
    [pscustomobject]@{ Said = $said; Jobs = $jobs.Count; Bytes = ($jobs | Measure-Object Size -Sum).Sum }
}
function Test-Ticket {
    try {
        $seen = Measure-Jobs {
            Initialize-TrialChannel
            $wire = New-TrialTransport
            try { $wire.Exchange('/print', 1, [guid]::NewGuid()) } finally { $wire.Dispose() }
        }
    } catch { return "no ticket: $($_.Exception.Message)" }
    Set-Quiet
    if ($seen.Said -eq $true -and $seen.Jobs -eq 1) { 'one ticket' } else { "answer=$($seen.Said) tickets=$($seen.Jobs)" }
}
New-Queue
# Is the counter itself right? First with Windows' own printing, and later, in
# New-Shop, with a 0.1.9 that nobody has touched.
foreach ($i in 1..3) {
    $own = Measure-Jobs { 'counter' | Out-Printer -Name CAJA }
    if ($own.Jobs -ne 1) { throw "THE LAB IS WRONG: it counts $($own.Jobs) jobs for one document of Windows" }
}
Say 'the counter sees one job for one document, three times'
# The cashier's desktop, so that «is she signed in?» has a real answer.
if (!(Get-Process explorer -ErrorAction SilentlyContinue)) { Start-Process explorer; Start-Sleep -Seconds 5 }
Say "desktop session: explorer=$(@(Get-Process explorer -ErrorAction SilentlyContinue).Count) session=$((Get-Process -Id $PID).SessionId)"
