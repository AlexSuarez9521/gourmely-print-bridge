# The rehearsal of the cuts itself, on any computer: the real ops/setup/cuts.ps1
# and the real comparison, with a pretend Windows that answers with the shapes
# seen in the logs of 31 Dec 2026. A round on GitHub costs half an hour.
param([Parameter(Mandatory)][string]$Work)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$here = Join-Path $PSScriptRoot '../ops/setup'
$real = Get-Content -Raw "$here/lab-shop.ps1"
$from = $real.IndexOf('# Always a list, also with nothing'); $to = $real.IndexOf('# And the proof: one ticket handed')
if ($from -lt 0 -or $to -le $from) { throw 'The comparison moved' }
. ([scriptblock]::Create($real.Substring($from, $to - $from)))
function Check($ok, $text) { if (!$ok) { throw "FAILED: $text" } }
$menu = 'C:\ProgramData\Microsoft\Windows\Start Menu\Programs'
$new = @('service Running Auto', 'listed 0.2.0', 'tasks ', "shortcut $menu\GourmelyPrint Bridge.lnk [--status]", "shortcut $menu\Conectar GourmelyPrint.lnk [--connect]", 'shortcut C:\Users\Public\Desktop\GourmelyPrint Bridge.lnk [--status]', 'undo scripts 0')
$old = @('no service', 'listed 0.1.9', 'tasks GourmelyPrint Bridge', 'undo scripts 0')
# Zero, one and several differences, and lists of one line.
Check ((Compare-Footprint $new $new).Count -eq 0) 'equal'
Check ((Compare-Footprint $old ($old + "shortcut $menu\GourmelyPrint Bridge.lnk")).Count -eq 1) 'one more'
Check ((Compare-Footprint $new $old).Count -eq 9) "several: $((Compare-Footprint $new $old).Count)"
Check ((Compare-Footprint 'a' 'a').Count -eq 0 -and (Compare-Footprint 'a' 'b').Count -eq 2) 'single lines'
Check ((Compare-Footprint $old ($old[0..1] + $old[3]))[0] -eq 'missing: tasks GourmelyPrint Bridge') 'the text'

$setup = New-Item -ItemType Directory (Join-Path $Work 'ops/setup')
$cuts = Get-Content -Raw "$here/cuts.ps1"
# Only what does not exist outside Windows, and the waiting.
foreach ($pair in @(
    @('(?m)^function (Test-Svc|Test-SvcRunning|File-Version|Test-Moved) .*$', ''), @('(?m)^\[void\]\((Get-Service|New-NetFirewallRule).*$', ''),
    @('TotalSeconds -lt 60', 'TotalMilliseconds -lt 60'), @('TotalSeconds -lt 420', 'TotalMilliseconds -lt 400'), @('Start-Sleep -(Seconds|Milliseconds) \d+', '[void]0'))) {
    Check ($cuts -match $pair[0]) $pair[0]
    $cuts = $cuts -replace $pair[0], $pair[1]
}
[IO.File]::WriteAllText("$setup/cuts.ps1", $cuts)
[IO.File]::WriteAllText("$Work/ops/lab-handover.ps1", 'function Assert-LabRunner { }')
[IO.File]::WriteAllText("$setup/lab-shop.ps1", $real.Substring($from, $to - $from) + @'

$root = 'r'; $data = 'd'; $config = 'c'; $exe = 'e'; $run = 'k'; $hub = $null; $before = @{ exe = 'h'; config = 'h' }
$pc = @{ who = ''; print = @(); again = $false; msi = $false; tasks = 0 }
function Say($text) { Write-Host "[$text]" }
function Check($ok, $text) { if (!$ok) { throw $text } }
function Show-Log { Write-Host 'STATE SHOWN' }
function New-Shop($Package, [switch]$Unpaired) { $pc.who = 'old'; $pc.print = $oldShape; $script:footprintOld = @($oldShape); $script:row++ }
function Reset-Computer { $pc.who = '' }
function Set-Quiet { }
function Phase { 'installing' }
function Kinds { @(if ($pc.who -eq 'new') { '0.2.0' } elseif ($pc.who -eq 'old') { '0.1.9' }) }
function Tasks { @() }
function UserPrograms { @() }
function Get-Rollback { }
function Test-RunEntry { $pc.who -eq 'old' }
function Test-Svc { $pc.who -eq 'new' }
function Test-SvcRunning { $pc.who -eq 'new' }
function File-Version { if ($pc.who -eq 'new') { '0.2.0' } else { '0.1.9' } }
function Test-Moved { $false }
function Get-Who { $pc.who }
function Test-Ticket { 'one ticket' }
function Get-Footprint { $pc.print }
function Get-FileHash { [pscustomobject]@{ Hash = 'h' } }
function Select-String { $true }
function New-Item { }
function Set-ItemProperty { }
function Remove-ItemProperty { }
function Get-Item { [pscustomobject]@{} | Add-Member ScriptMethod GetValue { 'x' } -PassThru }
function Get-CimInstance { }
function Get-ScheduledTask { }
function Disable-ScheduledTask { }
function Enable-ScheduledTask { }
function Start-ScheduledTask { }
function Start-Service { }
function Start-Process { }
function Install($extra) { $pc.who = 'new'; $pc.print = @($newShape) + @($extra | Where-Object { $_ }) }
function Invoke-SetupHere { Install @() }
function Start-Setup([string]$Extra, [string]$From) {
    # Rows 5 and 9 end with one and with two differences, like the sixth run.
    $wrong = if (!$bad) { @() } elseif ($script:row -eq 5) { , 'tasks GourmelyPrint Bridge' } elseif ($script:row -eq 9) { 'shortcut one', 'shortcut two' } else { @() }
    if ($Extra) { $pc.who = 'old'; $pc.print = @($oldShape) + @($wrong | Where-Object { $_ }) } else { Install $wrong }
    [pscustomobject]@{ Handle = 1; HasExited = $true; ExitCode = 0 } | Add-Member ScriptMethod WaitForExit { $true } -PassThru
}
$row = 0
'@)
$env:RUNNER_TEMP = $Work
$common = "`$newShape = @('$($new -join "','")'); `$oldShape = @('$($old -join "','")');"
foreach ($bad in $false, $true) {
    $rows = 0; $out = ''
    foreach ($part in 1..7) {
        $text = pwsh -NoProfile -Command "$common `$bad = `$$bad; try { & '$setup/cuts.ps1' -Kit k -Legacy l -Part $part -Of 7 } catch { `"ENDED: `$_`" }" 6>&1 | Out-String
        $out += $text
        Check ($text -notmatch 'ROW FAILED|cannot be found|not recognized') "part ${part}: $text"
        Check (($text -match 'ENDED:') -eq ($text -match 'different from a normal one')) "part $part ends as it should: $text"
        Check ($text -match '\[(\d+) rows;') "part $part never added up"
        $rows += [int]$Matches[1]
        # The last job reads this file; it only exists when all went well.
        if (!$bad) { Check (Test-Path "$Work/cuts-$part.txt") "part ${part}: $text"; Check ((Get-Content "$Work/cuts-$part.txt") -match '^\d+ \d+$') "part $part left no sum" }
    }
    Check ($rows -ge 27) "only $rows rows"
    Check (($out -match 'different from a normal one') -eq $bad) "bad=$bad"
}
Write-Host "Cuts rehearsal passed; $rows rows in 7 parts"
