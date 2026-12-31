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
function Check($ok, $text) { if (!$ok) { Show-Log; throw "FAILED: $text" }; Say "ok: $text" }
function Show-Log { if (Test-Path "$root\setup.log") { Get-Content "$root\setup.log" | Write-Host } }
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
    if (!$p.WaitForExit(720000)) { Show-Log; throw 'The installer did not finish' }
    if ($p.ExitCode -ne $Expected) { Show-Log; throw "FAILED: exit $($p.ExitCode), expected $Expected" }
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
    foreach ($i in 1..120) { if (Get-NetTCPConnection -State Listen -LocalPort 8181 -ErrorAction SilentlyContinue) { Set-Quiet; return }; Start-Sleep -Milliseconds 500 }
    throw 'The previous program does not listen'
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
}

# Who prints? Asked from outside, without the installer's own functions.
function Get-Who {
    $who = @()
    $old = @(UserPrograms | Where-Object { [Diagnostics.FileVersionInfo]::GetVersionInfo($exe).FileVersion -like '0.1.*' })
    if ($old.Count -eq 1 -and (Get-NetTCPConnection -State Listen -LocalPort 8181 -ErrorAction SilentlyContinue).OwningProcess -contains $old[0].ProcessId) { $who += 'old' }
    if ($old.Count -gt 1) { $who += 'old', 'old' }
    if (Service) { try { if ((Ask '{"op":"status"}' 1500).ok) { $who += 'new' } } catch { } }
    $who -join '+'
}
# The cashier's desktop, so that «is she signed in?» has a real answer.
if (!(Get-Process explorer -ErrorAction SilentlyContinue)) { Start-Process explorer; Start-Sleep -Seconds 5 }
Say "desktop session: explorer=$(@(Get-Process explorer -ErrorAction SilentlyContinue).Count) session=$((Get-Process -Id $PID).SessionId)"
