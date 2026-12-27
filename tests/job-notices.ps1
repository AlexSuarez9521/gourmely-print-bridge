$ErrorActionPreference = 'Stop'
$path = Join-Path $PSScriptRoot '../ops/notices/Run.ps1'
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errors)
if ($errors) { throw $errors[0] }
Add-Type -Path (Join-Path $PSScriptRoot '../ops/notices/NoticeLab.cs')
$queue = 'GmlyNotice' + [guid]::NewGuid().ToString('N')
if (![NoticeLab]::Safe($queue, $queue, $queue, 'Generic / Text Only') -or
    [NoticeLab]::Safe($queue, $queue, 'FILE:', 'Generic / Text Only') -or
    [NoticeLab]::Safe('Other', 'Other', 'Other', 'Generic / Text Only')) { throw 'Queue guard' }
$guard = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Assert-Hosted'}, $true)
if (!$guard) { throw 'Missing guard' }
. ([scriptblock]::Create($guard.Extent.Text))
$env:LAB_ENVIRONMENT = 'self-hosted'
$blocked = $false
try { Assert-Hosted } catch { $blocked = $true }
if (!$blocked) { throw 'Untrusted host accepted' }

# The successful fixture has PRINTED mixed with DELETING and DELETED.
$row = [NoticeLab]::new()
$row.Id = 42
$row.Event(43, 2)
$row.Event(44,148)
if ($row.Printed) { throw 'Wrong ID' }
foreach ($status in 8,0,0,16,8208,8208,8208,16,148,148,132,388) { $row.Event(42, $status) }
if (!$row.Printed -or !$row.Signal -or $row.Raw -cne '8,0,0,16,8208,8208,8208,16,148,148,132,388') { throw 'Control' }
$row.Discard(1, $true)
if (!$row.Printed -or $row.Signal -or !$row.Injected -or $row.Discarded) { throw 'Injected loss' }
foreach ($flag in 1,2,4,32,64,256,512,1024) {
    $row = [NoticeLab]::new()
    $row.Id = 42
    $row.Event(42, $flag)
    $row.Event(42, 148)
    if (!$row.Printed -or $row.Signal) { throw "Unsafe signal $flag" }
}
foreach ($case in 'cancel-paused','cancel-transfer','drop-transfer','pause-resume','restart','discard') {
    $row = [NoticeLab]::new()
    if ($row.Exercised($case)) { throw "Empty evidence accepted: $case" }
    $row.Id = 42
    $row.Expected = 100
    $row.Written = 100
    $row.Complete = $true
    $row.Event(42, 148)
    $row.ActionDone = $true
    $row.Paused = $true
    $row.Active = $true
    $row.Removed = $true
    $row.Bytes = switch ($case) { 'cancel-paused' {0} 'restart' {0} 'cancel-transfer' {50} 'drop-transfer' {50} default {100} }
    if ($case -eq 'restart') { $row.Restarted = $true }
    if ($case -like 'cancel-*') { $row.CancelAccepted = $true }
    if ($case -eq 'discard') { $row.Discard(1,$true) }
    if (!$row.Exercised($case)) { throw "Missing case $case" }
    $row.Written--
    if ($row.Exercised($case)) { throw "Partial write accepted: $case" }
    $row.Written++
    if ($case -eq 'restart' -and $row.Signal) { throw 'Invalid subscription survived restart' }
    if ($case -like 'cancel-*' -and !$row.CancelPrinted) { throw 'Cancelled 0x80 suppressed' }
    if ($case -like '*-transfer') {
        $row.Bytes = 100
        if ($row.Exercised($case)) { throw 'Missed timing window accepted' }
    }
    $row.Discard(1,$false)
    if ($row.Signal -or !$row.Discarded) { throw 'Native loss' }
}
# Fail closed on a stale observation; the status value may contain other bits.
$script:reads = 0
$script:sleeps = 0
$read = [Func[int]]{ $script:reads++; if ($script:reads -eq 1) { return 0 }; return 129 }
$pause = [Action]{ $script:sleeps++ }
if (![NoticeLab]::WaitForPause($true,$read,$pause) -or $script:reads -ne 2 -or $script:sleeps -ne 1) { throw 'Delayed pause missed' }
if (![NoticeLab]::WaitForPause($false,[Func[int]]{ return 128 },$pause)) { throw 'Resume missed' }
$script:sleeps = 0
if ([NoticeLab]::WaitForPause($false,[Func[int]]{ return 1 },$pause) -or $script:sleeps -ne 60) { throw 'Stale pause accepted or unbounded' }

$fn = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Remove-OwnedDocument'},$true)
if (!$fn) { throw 'Missing deletion observer' }
. ([scriptblock]::Create($fn.Extent.Text))
& {
    $fixture = @{Name=$queue;Row=@{Id=17}}
    $script:status = [pscustomobject]@{ID=17;DocumentName=$queue;JobStatus='Deleting'}
    function Get-PrintJob($PrinterName) {
        if ($PrinterName -cne $queue) { throw 'Wrong queue' }
        if ($script:remaining-- -gt 0) { return $script:status }
    }
    function Remove-PrintJob($PrinterName,$ID) {
        if ($PrinterName -cne $queue -or $ID -ne 17) { throw 'Wrong destination' }
        $script:requests++
    }
    function Start-Sleep($Milliseconds) { if ($Milliseconds -ne 200) { throw 'Invalid interval' } }
    $script:requests = 0
    $script:remaining = 3
    Remove-OwnedDocument $fixture
    if ($script:requests -ne 1 -or $script:remaining -ge 0) { throw 'Did not verify removal' }
    $script:remaining = 100
    try { Remove-OwnedDocument $fixture; throw 'Stuck job accepted' }
    catch { if ($_.Exception.Message -notlike 'Queue still busy*') { throw } }
    if ($script:requests -ne 2) { throw 'Deletion repeated' }
    $script:status.ID = 19
    try { Remove-OwnedDocument $fixture; throw 'Wrong ID accepted' }
    catch { if ($_.Exception.Message -notlike 'Unowned document*') { throw } }
    if ($script:requests -ne 2) { throw 'Unowned job touched' }
}
'notice controls verified'
