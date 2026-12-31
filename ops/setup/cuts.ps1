# Disposable hosted Windows only. The real installer, the real Windows Installer
# and a power cut at every step: everything that belongs to the installation is
# killed at once, the computer «starts», the cashier «signs in» and the task of
# the installer runs. One question: WHO PRINTS one minute later?
#
# Killing processes is not pulling the plug: what Windows had not written to the
# disk yet is not lost here. tests/setup-flow.ps1 covers the rest by simulation.
param([Parameter(Mandatory)][string]$Kit, [Parameter(Mandatory)][string]$Legacy, [int]$Part = 1, [int]$Of = 1)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../lab-handover.ps1"
Assert-LabRunner ([Environment]::GetEnvironmentVariables()) $IsWindows
. "$PSScriptRoot/lab-shop.ps1"
[void](New-NetFirewallRule -DisplayName 'Disposable bridge egress guard' -Profile Any -Program $exe -Direction Outbound -Action Block -Protocol TCP -RemotePort 80,443)

$mark = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\InProgress'
$moved = 'HKLM:\SOFTWARE\GourmelyPrint\Migration'
[void](Get-Service Spooler)
function Test-Svc { @([ServiceProcess.ServiceController]::GetServices() | Where-Object ServiceName -eq 'GourmelyPrint').Count -gt 0 }
function Test-SvcRunning { @([ServiceProcess.ServiceController]::GetServices() | Where-Object { $_.ServiceName -eq 'GourmelyPrint' -and $_.Status -eq 'Running' }).Count -gt 0 }
# The preparation also uses Windows Installer, to read the old package.
function Test-Working([string]$Now) { (Test-Path $mark) -and (Phase) -eq $Now }
function File-Version { if ([IO.File]::Exists($exe)) { [Diagnostics.FileVersionInfo]::GetVersionInfo($exe).FileVersion } else { '' } }
function Test-Moved { (Test-Path $moved) -and (Get-Item $moved).GetValue('PreviousPrincipal') }

# In the order in which they happen. Seen from outside, on the disk.
$forward = [ordered]@{
    'prepared'                = { (Phase) -eq 'prepared' }
    'old program closing'     = { (Phase) -eq 'installing' }
    'Windows Installer begins' = { Test-Working 'installing' }
    'old package unregistered' = { !(Kinds) }
    'old file deleted'        = { !(File-Version) }
    'new file copied'         = { (File-Version) -like '0.2.*' }
    'service created'         = { Test-Svc }
    'station handed over'     = { Test-Moved }
    'service started'         = { Test-SvcRunning }
    'new package registered'  = { (Kinds) -like '0.2.*' }
    'checking'                = { (Phase) -eq 'checking' }
    'done'                    = { (Phase) -eq 'done' }
}
$back = [ordered]@{
    'back: decided'             = { (Phase) -eq 'returning' }
    'back: Windows Installer begins' = { Test-Working 'returning' }
    'back: service stopped'     = { !(Test-SvcRunning) }
    'back: service removed'     = { !(Test-Svc) }
    'back: new file deleted'    = { !(File-Version) }
    'back: old file copied'     = { (File-Version) -like '0.1.*' }
}

# Windows Installer needs about two seconds there. Some of the states above can
# pass too fast to be seen, so also cut by the clock, well inside its work.
$inside = [Diagnostics.Stopwatch]::new()
function Test-Inside([string]$Now, [int]$Milliseconds) {
    if (!$inside.IsRunning -and (Test-Working $Now)) { $inside.Start() }
    $inside.IsRunning -and $inside.ElapsedMilliseconds -ge $Milliseconds
}
foreach ($ms in 100, 300, 600, 1000, 1500) { $forward["inside, $ms ms"] = [scriptblock]::Create("Test-Inside 'installing' $ms") }
foreach ($ms in 150, 500, 1000) { $back["back: inside, $ms ms"] = [scriptblock]::Create("Test-Inside 'returning' $ms") }

function Stop-Power {
    Get-ScheduledTask -TaskName 'GourmelyPrint Setup' -ErrorAction SilentlyContinue | Disable-ScheduledTask | Out-Null
    $all = @(Get-CimInstance Win32_Process | Where-Object {
        $_.Name -in 'msiexec.exe', 'print-bridge.exe', 'engine-a.exe', 'engine-b.exe' -or ($_.Name -eq 'powershell.exe' -and $_.CommandLine -match 'setup\.ps1|aviso\.ps1')
    })
    foreach ($process in $all) { Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue }
}
function Start-Power {
    if (Test-Svc) { try { Start-Service GourmelyPrint } catch { Say "service did not start: $($_.Exception.Message)" } }
    if ((Test-RunEntry) -and [IO.File]::Exists($exe)) { [void](Start-Process (Get-Item $run).GetValue('GourmelyPrint Bridge').Trim('"') -PassThru) }
    if (Get-ScheduledTask -TaskName 'GourmelyPrint Setup' -ErrorAction SilentlyContinue) {
        Enable-ScheduledTask -TaskName 'GourmelyPrint Setup' | Out-Null
        Start-ScheduledTask -TaskName 'GourmelyPrint Setup'
    }
}

$table = [Collections.Generic.List[object]]::new()
function Invoke-Cut([string]$Name, [scriptblock]$When, [string]$Extra = '') {
    Say "---- cut: $Name"
    $from = if ($Extra) { $root } else { $Kit }
    $p = Start-Setup $Extra $from
    $null = $p.Handle
    $inside.Reset()
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $hit = $false
    while ($watch.Elapsed.TotalSeconds -lt 240) {
        try { if (& $When) { $hit = $true; break } } catch { }
        if ($p.HasExited) { break }
        [Threading.Thread]::Sleep(15)
    }
    Stop-Power
    $left = "phase=$(Phase) mark=$(Test-Path $mark) file=$(File-Version) service=$(Test-Svc) registered=$(@(Kinds) -join ',')"
    Say "$(if ($hit) { 'cut' } else { 'MISSED' }) after $($watch.ElapsedMilliseconds) ms: $left"
    Start-Sleep -Seconds 2
    $clock = [Diagnostics.Stopwatch]::StartNew()
    Start-Power
    $who = ''; $first = 0; $two = $false
    while ($clock.Elapsed.TotalSeconds -lt 60 -or (!$who -and $clock.Elapsed.TotalSeconds -lt 420)) {
        $now = Get-Who
        if ($now -like '*+*') { $two = $true }
        if ($now -and !$who) { $first = [int]$clock.Elapsed.TotalSeconds }
        $who = $now
        Start-Sleep -Milliseconds 700
    }
    # And it ends by itself.
    foreach ($i in 1..100) { if (!(Get-ScheduledTask -TaskName 'GourmelyPrint Setup' -ErrorAction SilentlyContinue)) { break }; Start-Sleep -Seconds 4 }
    $ended = !(Get-ScheduledTask -TaskName 'GourmelyPrint Setup' -ErrorAction SilentlyContinue)
    $last = Get-Who
    # A state that nobody saw is a cut after the end: it still has to print.
    $ok = $ended -and !$two -and $last -in 'old', 'new' -and $first -le 60 -and $who
    if (!$ok) { Show-Log }
    $row = [pscustomobject]@{ Cut = "$Name$(if (!$hit) { ' (not seen)' })"; Left = $left; Prints = $last; After = "$first s"; Ended = "$ended $(Phase)"; Ok = $ok }
    $table.Add($row)
    Say "who prints: «$last», first seen after $first s, two at once=$two, ended=$ended, ok=$ok"
}
function Invoke-Again([string]$Name) {
    if ((Get-Who) -eq 'old') { Set-Quiet }
    $p = Start-Setup; $null = $p.Handle
    if (!$p.WaitForExit(600000)) { Show-Log; throw 'The second run did not finish' }
    foreach ($i in 1..20) { $who = Get-Who; if ($who) { break }; Start-Sleep -Seconds 1 }
    $ok = $p.ExitCode -eq 0 -and $who -eq 'new'
    if (!$ok) { Show-Log }
    $table.Add([pscustomobject]@{ Cut = "$Name, then again"; Left = ''; Prints = $who; After = ''; Ended = "exit $($p.ExitCode)"; Ok = $ok })
    Say "second run: exit $($p.ExitCode), prints «$who», ok=$ok"
    UserPrograms | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
}

# One broken row must not hide the others.
$dirty = $false
$count = 0
function Row([string]$Name, [scriptblock]$Body) {
    # Several machines share the rows, so that one round is not an hour.
    $script:count++
    if (($script:count - 1) % $Of -ne $Part - 1) { return }
    if ($script:dirty) { $table.Add([pscustomobject]@{ Cut = $Name; Left = 'NOT RUN'; Prints = ''; After = ''; Ended = ''; Ok = $false }); return }
    try { . $Body }
    catch {
        Say "ROW FAILED: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
        try { Show-Log } catch { }
        $table.Add([pscustomobject]@{ Cut = $Name; Left = $_.Exception.Message; Prints = '?'; After = ''; Ended = ''; Ok = $false })
    }
    try { Reset-Computer } catch { Say "could not clean: $($_.Exception.Message)"; $script:dirty = $true }
}
foreach ($name in $forward.Keys) {
    Row $name {
        New-Shop $Legacy -Unpaired
        Invoke-Cut $name $forward[$name]
        if ($table[-1].Left -like '*mark=True*' -or $name -eq 'prepared') { Invoke-Again $name }
    }
}
foreach ($name in $back.Keys) {
    Row $name {
        New-Shop $Legacy -Unpaired
        Invoke-SetupHere 0
        UserPrograms | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
        Set-Quiet
        Invoke-Cut $name $back[$name] '-GoBack'
    }
}
# Windows Installer refuses everything (a policy, a broken service): the way
# back is done by hand, and afterwards the installer has to work again.
Say '---- Windows Installer refuses everything'
$policy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Installer'
Row 'no Windows Installer' {
    New-Shop $Legacy -Unpaired
    Invoke-SetupHere 0
    UserPrograms | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    [void](New-Item -Path $policy -Force)
    Set-ItemProperty -Path $policy -Name DisableMSI -Value 2 -Type DWord
    Set-Quiet
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $p = Start-Setup '-GoBack' $root; $null = $p.Handle
    if (!$p.WaitForExit(600000)) { Show-Log; throw 'By hand did not finish' }
    foreach ($i in 1..60) { $who = Get-Who; if ($who) { break }; Start-Sleep -Seconds 1 }
    $byHand = [bool](Select-String -Path "$root\setup.log" -Pattern 'by-hand' -Quiet)
    $same = (Get-FileHash $exe).Hash -eq $before.exe -and (Get-FileHash $config).Hash -eq $before.config -and !(Test-Svc)
    $entry = Test-RunEntry
    Show-Log
    $table.Add([pscustomobject]@{ Cut = 'no Windows Installer'; Left = "by hand=$byHand same=$same entry=$entry"; Prints = $who; After = "$([int]$clock.Elapsed.TotalSeconds) s"
        Ended = "exit $($p.ExitCode)"; Ok = ($who -eq 'old' -and $byHand -and $same -and $entry -and $p.ExitCode -eq 0) })
    Remove-ItemProperty -Path $policy -Name DisableMSI
    Invoke-Again 'no Windows Installer'
}
$table | Format-Table Cut, Prints, After, Ended, Ok, Left -AutoSize | Out-String -Width 300 | Write-Host
$marked = @($table | Where-Object { $_.Left -like '*mark=True*' }).Count
Say "$($table.Count) rows; $marked cuts left Windows Installer interrupted"
if ($table | Where-Object { !$_.Ok }) { throw 'At least one cut did not end with one program printing within a minute' }
if (!$table.Count) { throw 'Nothing ran' }
# The last job adds up the pieces.
"$($table.Count) $marked" | Set-Content (Join-Path $env:RUNNER_TEMP "cuts-$Part.txt") -Encoding ascii
