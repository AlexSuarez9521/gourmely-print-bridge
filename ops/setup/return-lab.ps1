# Disposable hosted Windows only. What the return by hand costs, and what it
# deletes, with the approved installer and with the one of this commit, one after
# the other on the same machine. The package (service.msi) is the same.
param([Parameter(Mandatory)][string]$Approved, [Parameter(Mandatory)][string]$New, [Parameter(Mandatory)][string]$Legacy)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if (!$IsWindows -or $env:GITHUB_ACTIONS -cne 'true' -or $env:LAB_ENVIRONMENT -cne 'github-hosted' -or
    $env:GITHUB_REPOSITORY -cne 'AlexSuarez9521/gourmely-print-bridge' -or $env:GITHUB_REF -cne 'refs/heads/lab/m649-return') {
    throw 'Disposable hosted Windows runner required'
}
$Kit = $Approved
. "$PSScriptRoot/lab-shop.ps1"
$kits = [ordered]@{ approved = $Approved; new = $New }
$machine = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\UserData\S-1-5-18'
$listed = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
$hive = [Microsoft.Win32.Registry]::LocalMachine
$foreign = '0123456789ABCDEF0123456789ABCDEF'
function Get-Count([string]$Path) { $key = $hive.OpenSubKey($Path); if (!$key) { return 0 }; try { $key.SubKeyCount } finally { $key.Close() } }
# Every value of the tree, one line each. Closed one by one, in the lab too.
function Get-Values([string]$Path, [string]$Only = '') {
    $rows = [Collections.Generic.List[string]]::new()
    $all = $hive.OpenSubKey($Path)
    try {
        foreach ($name in $all.GetSubKeyNames()) {
            $part = $all.OpenSubKey($name); if (!$part) { continue }
            try { foreach ($value in $part.GetValueNames()) { if (!$Only -or $value -eq $Only) { $rows.Add("$name|$value|$($part.GetValue($value))") } } } finally { $part.Close() }
        }
    } finally { $all.Close() }
    , $rows
}
# A part is a file or a key of an installed program. Each invented one belongs to
# one of 300 invented programs, as in Windows.
function Add-Years([string]$Parts, [int]$Count, [string]$List) {
    $random = [Random]::new(649)
    $hex = { $bytes = [byte[]]::new(16); $random.NextBytes($bytes); [Convert]::ToHexString($bytes) }
    $owners = @(foreach ($i in 1..300) { & $hex })
    $all = $hive.CreateSubKey($Parts)
    try { for ($i = 0; $i -lt $Count; $i++) { $part = $all.CreateSubKey((& $hex)); try { $part.SetValue($owners[$i % 300], "C:\Program Files\Lab $($i % 300)\part-$i.dll") } finally { $part.Close() } } } finally { $all.Close() }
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
function Add-Row([string]$Installer, [string]$What, [int]$Keys, $Seconds, $Top) {
    $row = [pscustomobject]@{ Installer = $Installer; What = $What; Keys = $Keys; Seconds = $Seconds; Handles = $Top.handles; Megabytes = $Top.megabytes; Processor = $Top.processor }
    $table.Add($row); Say ($row | ConvertTo-Json -Compress)
}

# ---- the function alone, on invented trees -----------------------------------
[IO.File]::WriteAllText("$env:RUNNER_TEMP\code.ps1", @'
param($Path, $Machine)
$i = New-Object -ComObject WindowsInstaller.Installer
$d = $i.GetType().InvokeMember('OpenDatabase', 'InvokeMethod', $null, $i, @($Path, 0))
$v = $d.GetType().InvokeMember('OpenView', 'InvokeMethod', $null, $d, @('SELECT `Value` FROM `Property` WHERE `Property`=''ProductCode'''))
[void]$v.GetType().InvokeMember('Execute', 'InvokeMethod', $null, $v, $null)
$r = $v.GetType().InvokeMember('Fetch', 'InvokeMethod', $null, $v, $null)
$code = $r.GetType().InvokeMember('StringData', 'GetProperty', $null, $r, @(1))
$t = [IO.File]::ReadAllText($Machine); $a = $t.IndexOf('function ConvertTo-Packed'); $b = $t.IndexOf('# ', $a)
Invoke-Expression $t.Substring($a, $b - $a)
"$code $(ConvertTo-Packed $code)"
'@)
$code, $packed = [string](& $shell -NoProfile -ExecutionPolicy Bypass -File "$env:RUNNER_TEMP\code.ps1" "$Approved\service.msi" "$Approved\machine.ps1") -split ' '
Check ($code -match '^\{[0-9A-F-]{36}\}$' -and $packed -match '^[0-9A-F]{32}$') "our product is $code, $packed"
function Measure-Function([string]$Installer, [string]$Name, [string]$Tree) {
    $folder = (New-Item -ItemType Directory (Join-Path $env:RUNNER_TEMP "function-$([guid]::NewGuid().ToString('N'))")).FullName
    $text = [IO.File]::ReadAllText("$($kits[$Installer])\machine.ps1")
    if ([regex]::Matches($text, [regex]::Escape("HKLM:\$machine")).Count -ne 1) { throw 'The tree is not written once' }
    $text = $text.Replace("HKLM:\$machine", "HKLM:\$Tree").Replace("`$SetupRoot = 'C:\Program Files\GourmelyPrint Setup'", "`$SetupRoot = '$folder'")
    $text += "`nSet-StrictMode -Version 2.0`n`$ErrorActionPreference = 'Stop'`n`$clock = [Diagnostics.Stopwatch]::StartNew()`nRemove-Registration '$code'`n[IO.File]::WriteAllText('$folder\seconds.txt', [string][int]`$clock.ElapsedMilliseconds)`nStart-Sleep -Milliseconds 300`n"
    [IO.File]::WriteAllText("$folder\one.ps1", $text, [Text.UTF8Encoding]::new($true))
    # Twelve parts of ours, each shared with another program.
    foreach ($i in 0..11) { $part = $hive.CreateSubKey("$Tree\Components\$('{0:X2}' -f ($i * 21))$('AB' * 15)"); try { $part.SetValue($packed, "ours $i"); $part.SetValue($foreign, "theirs $i") } finally { $part.Close() } }
    $before1 = Get-Values "$Tree\Components"
    $process = Start-Process $shell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$folder\one.ps1`"" -PassThru -WindowStyle Hidden
    $null = $process.Handle
    $top = Watch-While { $process.Id } { $process.HasExited } 300
    Check ($process.HasExited -and $process.ExitCode -eq 0) "$Installer, $Name`: it ended"
    $keys = Get-Count "$Tree\Components"
    Add-Row $Installer $Name $keys ([Math]::Round([int][IO.File]::ReadAllText("$folder\seconds.txt") / 1000, 1)) $top
    $after1 = [Collections.Generic.HashSet[string]]::new([string[]](Get-Values "$Tree\Components"))
    $gone = @($before1 | Where-Object { !$after1.Contains($_) } | Sort-Object)
    Check ($gone.Count -eq 12 -and !@($gone | Where-Object { $_ -notlike "*|$packed|ours *" }).Count -and $before1.Count - $after1.Count -eq 12) "$Installer, $Name`: exactly our 12 values went away, of $($before1.Count)"
    , $gone
}
Say "this machine comes with $(Get-Count "$machine\Components") parts and $(Get-Count $listed) programs"
foreach ($size in 20000, 60000) {
    Add-Years "SOFTWARE\M649Lab$size\Components" $size ''
    $deleted = @{}
    foreach ($installer in $kits.Keys) { $deleted[$installer] = Measure-Function $installer "$size parts" "SOFTWARE\M649Lab$size" }
    Check (($deleted.approved -join "`n") -ceq ($deleted.new -join "`n")) "$size parts: both delete the same values, one by one"
}

# ---- the whole return by hand, as after an antivirus ---------------------------
Add-Years "$machine\Components" 20000 $listed
[void](New-NetFirewallRule -DisplayName 'Disposable bridge egress guard' -Profile Any -Program $exe -Direction Outbound -Action Block -Protocol TCP -RemotePort 80,443)
$owned = @{}
try {
    foreach ($installer in $kits.Keys) {
        Say "======== the whole return, $installer"
        $Kit = $kits[$installer]
        New-Shop $Legacy
        Invoke-SetupHere 0 '' $Kit
        Assert-New $installer
        $owned[$installer] = @((Get-Values "$machine\Components" $packed) | Sort-Object)
        Set-Quiet
        Stop-Service GourmelyPrint -Force
        foreach ($i in 1..20) { if (!@(Programs).Count) { break }; Start-Sleep -Milliseconds 500 }
        Remove-Item $exe -Force
        $keys = Get-Count "$machine\Components"
        $back = Start-Setup '-GoBack' $root
        $null = $back.Handle
        $top = Watch-While { Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like '*setup.ps1*' } | ForEach-Object ProcessId } { $back.HasExited } 600
        Check ($back.HasExited -and $back.ExitCode -eq 0) "$installer`: the return ended with 0"
        $lines = @(Get-Content "$root\setup.log" -Encoding utf8); $lines | ForEach-Object { Write-Host "    $_" }
        $at = { param($Text, $Which) $line = @($lines | Where-Object { $_ -like "* $Text" })[$Which]; [datetime]::ParseExact($line.Substring(0, 19), 'yyyy-MM-dd HH:mm:ss', $null) }
        $prints = & $at 'previous-open' 0
        Add-Row $installer 'whole return: from printing to off the list' $keys ((& $at 'registration-removed' -1) - $prints).TotalSeconds $top
        Say "$installer`: it printed again $(($prints - (& $at 'returning' -1)).TotalSeconds) s after the return began"
        $left = @((Get-Values "$machine\Components" $packed) | ForEach-Object { $_ })
        Check ($owned[$installer].Count -gt 0 -and !$left.Count) "$installer`: 0.2.0 owned $($owned[$installer].Count) value(s) and now none"
        Check (!(Test-Path "HKLM:\$machine\Products\$packed") -and !(Test-Path "HKLM:\SOFTWARE\Classes\Installer\Products\$packed") -and !(Test-Path "HKLM:\$listed\$code")) "$installer`: Windows does not list it"
        Assert-Old $installer
        Reset-Computer
    }
    Check (($owned.approved -join "`n") -ceq ($owned.new -join "`n")) 'both took the same values away from the real registry'
} catch { Show-Log; throw }
$table | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
$table | ConvertTo-Json | Set-Content (Join-Path $env:RUNNER_TEMP 'return.json')
foreach ($row in $table) {
    if ($row.Installer -eq 'approved') { Check ($row.Handles -gt 15000) "approved, $($row.What): $($row.Handles) handles; the lab sees the fault" }
    else { Check ($row.Handles -lt 5000 -and $row.Seconds -lt 10) "new, $($row.What): $($row.Handles) handles, $($row.Seconds) s" }
}
exit 0
