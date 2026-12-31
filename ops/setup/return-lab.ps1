# Disposable hosted Windows only. How much the return by hand costs: handles,
# seconds and memory of the approved installer and of the one of this commit, on
# a registry as full as that of a till with years of use, and on a fuller one.
param([Parameter(Mandatory)][string]$Before, [Parameter(Mandatory)][string]$Kit, [Parameter(Mandatory)][string]$Legacy, [Parameter(Mandatory)][ValidateSet('before', 'now')][string]$Which)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if (!$IsWindows -or $env:GITHUB_ACTIONS -cne 'true' -or $env:LAB_ENVIRONMENT -cne 'github-hosted' -or
    $env:GITHUB_REPOSITORY -cne 'AlexSuarez9521/gourmely-print-bridge' -or $env:GITHUB_REF -cnotin 'refs/heads/lab/m649-return', 'refs/heads/lab/m649-visit') {
    throw 'Disposable hosted Windows runner required'
}
if ($Which -eq 'before') { $Kit = $Before }
. "$PSScriptRoot/lab-shop.ps1"
$machine = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\UserData\S-1-5-18'
$hive = [Microsoft.Win32.Registry]::LocalMachine
function Get-Count([string]$Path) { $key = $hive.OpenSubKey($Path); if (!$key) { return 0 }; try { $key.SubKeyCount } finally { $key.Close() } }
# Which parts name this product? Each key closed, in the lab too.
function Get-Owned([string]$Path, [string]$Packed) {
    $all = $hive.OpenSubKey($Path)
    try { foreach ($name in $all.GetSubKeyNames()) { $part = $all.OpenSubKey($name); if ($part) { try { if ($null -ne $part.GetValue($Packed)) { $name } } finally { $part.Close() } } } } finally { $all.Close() }
}
# 20,000 parts and 300 programs. A part is a file or a key of an installed
# program; each invented one belongs to one of the 300, as in Windows.
function Add-Years([string]$Parts, [string]$List) {
    $random = [Random]::new(649)
    $hex = { $bytes = [byte[]]::new(16); $random.NextBytes($bytes); [Convert]::ToHexString($bytes) }
    $owners = @(foreach ($i in 1..300) { & $hex })
    $all = $hive.CreateSubKey($Parts)
    try { foreach ($i in 0..19999) { $part = $all.CreateSubKey((& $hex)); try { $part.SetValue($owners[$i % 300], "C:\Program Files\Lab $($i % 300)\part-$i.dll") } finally { $part.Close() } } } finally { $all.Close() }
    if ($List) { foreach ($i in 0..299) { $key = $hive.CreateSubKey("$List\{$([guid]::NewGuid())}"); try { $key.SetValue('DisplayName', "Lab program $i"); $key.SetValue('DisplayVersion', '1.0.0') } finally { $key.Close() } } }
}
# The highest that a PowerShell of the installer reached, looking 20 times a second.
function Watch-While([scriptblock]$Mine, [scriptblock]$Until, [int]$Seconds) {
    $top = [ordered]@{ handles = 0; megabytes = 0; processor = 0.0 }
    $clock = [Diagnostics.Stopwatch]::StartNew(); $ids = @{}; $next = 0
    while ($clock.Elapsed.TotalSeconds -lt $Seconds) {
        if ($clock.ElapsedMilliseconds -ge $next) { $next = $clock.ElapsedMilliseconds + 1000; foreach ($id in @(& $Mine)) { $ids[[int]$id] = 1 }; if (& $Until) { break } }
        foreach ($id in @($ids.Keys)) {
            $one = Get-Process -Id $id -ErrorAction SilentlyContinue
            if (!$one) { $ids.Remove($id); continue }
            $top.handles = [Math]::Max($top.handles, $one.HandleCount)
            $top.megabytes = [Math]::Max($top.megabytes, [int]($one.WorkingSet64 / 1MB))
            try { $top.processor = [Math]::Max($top.processor, [Math]::Round($one.TotalProcessorTime.TotalSeconds, 1)) } catch { }
        }
        Start-Sleep -Milliseconds 50
    }
    [pscustomobject]$top
}
$table = [Collections.Generic.List[object]]::new()
function Add-Row([string]$What, [int]$Keys, $Seconds, $Top) {
    $row = [pscustomobject]@{ Installer = $Which; What = $What; Keys = $Keys; Seconds = $Seconds; Handles = $Top.handles; Megabytes = $Top.megabytes; Processor = $Top.processor }
    $table.Add($row); Say ($row | ConvertTo-Json -Compress)
}

# ---- the function alone -----------------------------------------------------
[IO.File]::WriteAllText("$env:RUNNER_TEMP\code.ps1", @'
param($Path)
$i = New-Object -ComObject WindowsInstaller.Installer
$d = $i.GetType().InvokeMember('OpenDatabase', 'InvokeMethod', $null, $i, @($Path, 0))
$v = $d.GetType().InvokeMember('OpenView', 'InvokeMethod', $null, $d, @('SELECT `Value` FROM `Property` WHERE `Property`=''ProductCode'''))
[void]$v.GetType().InvokeMember('Execute', 'InvokeMethod', $null, $v, $null)
$r = $v.GetType().InvokeMember('Fetch', 'InvokeMethod', $null, $v, $null)
$r.GetType().InvokeMember('StringData', 'GetProperty', $null, $r, @(1))
'@)
$code = [string](& $shell -NoProfile -ExecutionPolicy Bypass -File "$env:RUNNER_TEMP\code.ps1" "$Kit\service.msi")
Check ($code -match '^\{[0-9A-F-]{36}\}$') "the product of the package is $code"
# Its text, pointed at an invented tree and at a folder with the two packages.
function Measure-Function([string]$Name, [string]$Tree, [bool]$Packages) {
    $folder = (New-Item -ItemType Directory (Join-Path $env:RUNNER_TEMP "function-$([guid]::NewGuid().ToString('N'))")).FullName
    if ($Packages) { Copy-Item "$Kit\service.msi" $folder; Copy-Item $Legacy "$folder\anterior.msi" }
    $text = [IO.File]::ReadAllText("$Kit\machine.ps1")
    $places = [regex]::Matches($text, [regex]::Escape("HKLM:\$machine")).Count
    if ($places -ne 1) { throw "The tree is written $places times" }
    $text = $text.Replace("HKLM:\$machine", "HKLM:\$Tree").Replace("`$SetupRoot = 'C:\Program Files\GourmelyPrint Setup'", "`$SetupRoot = '$folder'")
    $text += "`nSet-StrictMode -Version 2.0`n`$ErrorActionPreference = 'Stop'`n`$clock = [Diagnostics.Stopwatch]::StartNew()`nRemove-Registration '$code'`n[IO.File]::WriteAllText('$folder\seconds.txt', [string][int]`$clock.ElapsedMilliseconds)`nStart-Sleep -Milliseconds 300`n"
    [IO.File]::WriteAllText("$folder\one.ps1", $text, [Text.UTF8Encoding]::new($true))
    # One part of ours and one of somebody else's in the same key.
    $packed = [string](& $shell -NoProfile -ExecutionPolicy Bypass -Command "`$t = [IO.File]::ReadAllText('$Kit\machine.ps1'); `$i = `$t.IndexOf('function ConvertTo-Packed'); `$j = `$t.IndexOf('# ', `$i); Invoke-Expression `$t.Substring(`$i, `$j - `$i); ConvertTo-Packed '$code'; ConvertTo-Packed '{46f87398-9c96-477a-a2d7-a276f6b232e3}'") -split '\s+'
    $part = $hive.CreateSubKey("$Tree\Components\$($packed[1])")
    try { $part.SetValue($packed[0], 'ours'); $part.SetValue('0123456789ABCDEF0123456789ABCDEF', 'theirs') } finally { $part.Close() }
    $keys = Get-Count "$Tree\Components"
    $process = Start-Process $shell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$folder\one.ps1`"" -PassThru -WindowStyle Hidden
    $null = $process.Handle
    $top = Watch-While { $process.Id } { $process.HasExited } 300
    Check ($process.HasExited -and $process.ExitCode -eq 0) "$Name ended ($(if ($process.HasExited) { $process.ExitCode } else { 'still running' }))"
    Add-Row $Name $keys ([Math]::Round([int][IO.File]::ReadAllText("$folder\seconds.txt") / 1000, 1)) $top
    if (Test-Path "$folder\setup.log") { Get-Content "$folder\setup.log" | ForEach-Object { Write-Host "    $_" } }
    $part = $hive.OpenSubKey("$Tree\Components\$($packed[1])")
    try { Check ($null -eq $part.GetValue($packed[0]) -and $part.GetValue('0123456789ABCDEF0123456789ABCDEF') -eq 'theirs') "$Name`: ours went away and the other program's stayed" } finally { $part.Close() }
    Check ((Get-Count "$Tree\Components") -eq $keys) "$Name`: no key was lost ($keys)"
}
Say "this machine comes with $(Get-Count "$machine\Components") parts and $(Get-Count 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall') programs"
Add-Years 'SOFTWARE\M649Lab\Components' ''
Measure-Function 'till with years of use' 'SOFTWARE\M649Lab' $true
Measure-Function 'the same, without its packages' 'SOFTWARE\M649Lab' $false

# ---- the whole return by hand, as after an antivirus ---------------------------
Add-Years "$machine\Components" 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
[void](New-NetFirewallRule -DisplayName 'Disposable bridge egress guard' -Profile Any -Program $exe -Direction Outbound -Action Block -Protocol TCP -RemotePort 80,443)
try {
    New-Shop $Legacy
    Set-Quiet
    Invoke-SetupHere 0
    Assert-New 'before the return'
    Set-Quiet
    Stop-Service GourmelyPrint -Force
    foreach ($i in 1..20) { if (!@(Programs).Count) { break }; Start-Sleep -Milliseconds 500 }
    Remove-Item $exe -Force
    $keys = Get-Count "$machine\Components"
    $back = Start-Setup '-GoBack' $root
    $null = $back.Handle
    $top = Watch-While { Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like '*setup.ps1*' } | ForEach-Object ProcessId } { $back.HasExited } 600
    Check ($back.HasExited -and $back.ExitCode -eq 0) 'the return ended with 0'
    $lines = @(Get-Content "$root\setup.log" -Encoding utf8); $lines | ForEach-Object { Write-Host "    $_" }
    $from = @($lines | Where-Object { $_ -like '* previous-open' })[0]; $to = @($lines | Where-Object { $_ -like '* registration-removed' })[-1]
    $begin = @($lines | Where-Object { $_ -like '* returning' })[-1]
    $at = { param($line) [datetime]::ParseExact($line.Substring(0, 19), 'yyyy-MM-dd HH:mm:ss', $null) }
    Add-Row 'whole return: from printing to the list' $keys (& $at $to).Subtract((& $at $from)).TotalSeconds $top
    Say "it printed again $((& $at $from).Subtract((& $at $begin)).TotalSeconds) s after the return began"
    $packed = [string](& $shell -NoProfile -ExecutionPolicy Bypass -Command "`$t = [IO.File]::ReadAllText('$Kit\machine.ps1'); `$i = `$t.IndexOf('function ConvertTo-Packed'); `$j = `$t.IndexOf('# ', `$i); Invoke-Expression `$t.Substring(`$i, `$j - `$i); ConvertTo-Packed '$code'")
    $left = @(Get-Owned "$machine\Components" $packed)
    Check (!$left.Count) "no part of Windows names 0.2.0 any more [$($left -join ', ')]"
    Assert-Old 'after the return'
} catch { Show-Log; throw }
$table | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
$table | ConvertTo-Json | Set-Content (Join-Path $env:RUNNER_TEMP "return-$Which.json")
$most = ($table | Measure-Object Handles -Maximum).Maximum
if ($Which -eq 'before') { Check ($most -gt 20000) "the approved one opens $most handles: the lab sees the fault" }
else { Check ($most -lt 5000) "this one never opens more than $most handles" }
exit 0
