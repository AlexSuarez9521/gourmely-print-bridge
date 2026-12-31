# Functions only. lab.ps1 owns the hosted-runner boundary and the single
# controlled service. Do not start or stop any printer or submit a document.
function Assert-LateFailure($Code, [string]$Log) {
    $removed = @(Get-LabResults $Log | Where-Object {
        $_.Groups['action'].Value -ceq 'RemoveExistingProducts' -and $_.Groups['code'].Value -eq '1'
    })
    $fault = [regex]::Match($Log, '(?m)^CustomAction WixFailWhenDeferred returned actual error code 1603\b')
    if ($Code -ne 1603 -or $removed.Count -ne 1 -or !$fault.Success -or $fault.Index -le $removed[0].Index) {
        throw "Late failure not proved: status=$Code removal=$($removed.Count) injector=$($fault.Success)"
    }
}

function Assert-UpgradeSnapshot($Before, $After) {
    foreach ($key in 'image','settings','acl','principal','fresh','files','updateId','updateAcl','updateFiles') {
        if ($Before[$key] -cne $After[$key]) { throw "Upgrade changed $key" }
    }
}

function Get-ServiceProduct {
    $key = Get-Item 'HKLM:\SOFTWARE\GourmelyPrint\Installer'
    $id = $key.GetValue('ServiceProduct')
    if ($id -notmatch '^\{[0-9A-Fa-f-]{36}\}$' -or
        !(Test-Path -LiteralPath "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\$id")) {
        throw 'Missing service package registration'
    }
    return $id
}

function Assert-EarlyFailure($Code, [string]$Log, [string]$Expected = 'CheckServiceIdle') {
    # A different launch condition (for example, a foreign service) is not proof.
    if ($Expected -eq 'LaunchConditions' -and $Log -cnotmatch 'Se requiere Windows de 64 bits con reversi.n habilitada\.') {
        throw 'Missing disabled rollback diagnostic'
    }
    $results = @(Get-LabResults $Log)
    $failed = @($results | Where-Object { $_.Groups['code'].Value -eq '3' })
    $unsafe = @($results | Where-Object {
        $_.Groups['action'].Value -in 'InstallValidate','InstallInitialize','RemoveExistingProducts','StopServices'
    })
    if ($Code -ne 1603 -or !$failed.Count -or $failed[0].Groups['action'].Value -cne $Expected -or $unsafe.Count) {
        throw "Missing early refusal at $Expected"
    }
}

function Assert-RollbackRefusal([bool]$Paired) {
    $supervisor = (Service).ProcessId
    $engine = Get-TrialOwner
    Transaction next -NoRollback
    Healthy $thisVersion $Paired | Out-Null
    if ((Service).ProcessId -ne $supervisor -or (Get-TrialOwner) -ne $engine) {
        throw 'Disabled rollback refusal replaced the supervisor or engine'
    }
    Write-Host "Disabled rollback refused before removal; supervisor and engine unchanged; paired=$Paired."
}

# The desktop version leaves a logon entry that starts the installed program
# without arguments. On a till nobody may be there to close a window.
function Assert-QuietStart([bool]$Paired) {
    $quiet = Start-Process $exe -PassThru
    if (!$quiet.WaitForExit(5000)) { throw 'Logon start stayed open with a healthy service' }
    if ($quiet.ExitCode -ne 0) { throw 'Logon start failed' }
    $status = Start-Process $exe -ArgumentList '--status' -PassThru
    if ($status.WaitForExit(3000)) { throw 'The requested status window did not open' }
    if (!$status.WaitForExit(75000)) { throw 'The status window did not close by itself' }
    Healthy $thisVersion $Paired | Out-Null
    Write-Host "Logon start silent; requested status window closed by itself; paired=$Paired."
}

function Assert-ViewerRefusal([bool]$Paired) {
    $supervisor = (Service).ProcessId
    $engine = Get-TrialOwner
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = Join-Path $env:RUNNER_TEMP 'wix-probe/release/print-bridge.exe'
    $info.UseShellExecute = $false
    $info.RedirectStandardInput = $true
    $info.Arguments = 'wait-for-eof'
    $viewer = [Diagnostics.Process]::Start($info)
    try {
        if ($viewer.WaitForExit(500)) { throw 'Inert viewer did not start' }
        Transaction next -Viewer
        if ($viewer.HasExited -or (Service).ProcessId -ne $supervisor) {
            throw 'Viewer refusal interrupted an existing process'
        }
    } finally {
        $viewer.StandardInput.Close()
        if (!$viewer.WaitForExit(5000)) { throw 'Inert viewer did not exit on EOF' }
        $viewer.Dispose()
    }
    # The trusted health check requires exactly two processes, not the decoy.
    Healthy $thisVersion $Paired | Out-Null
    if ((Service).ProcessId -ne $supervisor -or (Get-TrialOwner) -ne $engine) {
        throw 'Viewer refusal replaced the live service or engine'
    }
    Write-Host "Viewer refused before removal; supervisor and engine unchanged; paired=$Paired."
}

# /health belongs to the engine. The supervisor starts its first poll
# asynchronously and commits last_alive BEFORE attempting network access.
# In this egress-blocked fixture a paired record must otherwise be empty.
function Read-PairedHeartbeat([DateTimeOffset]$Started) {
    try {
        $root = [IO.File]::GetAttributes($updates)
        if ($root -band [IO.FileAttributes]::ReparsePoint) { throw 'Unsafe directory' }
        $path = Join-Path $updates 'update.json'
        try { $attributes = [IO.File]::GetAttributes($path) }
        catch [IO.FileNotFoundException] { return 'missing' }
        if ($attributes -band ([IO.FileAttributes]::ReparsePoint -bor [IO.FileAttributes]::Directory)) {
            throw 'Unsafe record'
        }
        # Share deletes so that reading cannot block the atomic replacement.
        $stream = [IO.File]::Open($path, 'Open', 'Read', [IO.FileShare]'ReadWrite,Delete')
        try {
            if ($stream.Length -gt 32768) { throw 'Oversized record' }
            $written = [IO.File]::GetLastWriteTimeUtc($stream.SafeFileHandle)
            $json = [Text.Json.JsonDocument]::Parse($stream, [Text.Json.JsonDocumentOptions]::new())
            try {
                $record = $json.RootElement
                $fields = @($record.EnumerateObject())
                if ($fields.Count -ne 5) { throw 'Unexpected fields' }
                foreach ($name in 'feed','active','previous','blocked_through') {
                    if ($record.GetProperty($name).ValueKind -ne [Text.Json.JsonValueKind]::Null) {
                        throw 'Unexpected update state'
                    }
                }
                $alive = $record.GetProperty('last_alive').GetInt64()
            } finally { $json.Dispose() }
        } finally { $stream.Dispose() }
        if ($alive -le 0 -or $alive -gt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) { throw 'Invalid clock' }
        # The record only has whole seconds. Also check the write time on
        # that very handle to exclude a prior run within the same second.
        if ($alive -lt $Started.ToUnixTimeSeconds() -or $written -lt $Started.UtcDateTime) { return 'stale' }
        return 'fresh'
    } catch { throw 'Invalid paired heartbeat' }
}

function Wait-PairedHeartbeat($SupervisorId, $Worker) {
    $manager = Get-Process -Id $SupervisorId -ErrorAction Stop
    $started = [DateTimeOffset]$manager.StartTime
    $timer = [Diagnostics.Stopwatch]::StartNew()
    for ($i = 0; $i -lt 120; $i++) {
        if ($manager.HasExited -or $Worker.HasExited) { throw 'Paired service changed during heartbeat proof' }
        $status = Read-PairedHeartbeat $started
        if ($status -eq 'fresh') {
            if ((Get-TrialOwner) -ne $Worker.Id -or (Service).ProcessId -ne $SupervisorId -or
                $manager.HasExited -or $Worker.HasExited) { throw 'Paired service changed during heartbeat proof' }
            Write-Host "Fresh paired supervisor heartbeat; wait=$($timer.ElapsedMilliseconds) ms."
            return
        }
        if ($timer.ElapsedMilliseconds -ge 12000) { break }
        Start-Sleep -Milliseconds 100
    }
    throw "No fresh paired heartbeat: $status"
}

# The hosted Windows fixture uses NTFS. Compare volume and file index
# while both handles are live so a rename on the last read is visible.
function Assert-LedgerBinding($Stream, [string]$Path) {
    $current = [IO.File]::Open($Path, 'Open', 'Read', [IO.FileShare]'ReadWrite,Delete')
    try {
        if ($IsWindows) {
            if (!('LabLedgerIdentity' -as [type])) {
                Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class LabLedgerIdentity {
    [StructLayout(LayoutKind.Sequential)]
    struct Info {
        public uint Attributes, CreatedLo, CreatedHi, AccessLo, AccessHi,
                    WrittenLo, WrittenHi, Volume, SizeHi, SizeLo, Links, IndexHi, IndexLo;
    }
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool GetFileInformationByHandle(SafeFileHandle handle, out Info info);
    public static bool Same(SafeFileHandle first, SafeFileHandle current) {
        Info a, b;
        if (!GetFileInformationByHandle(first, out a) || !GetFileInformationByHandle(current, out b))
            throw new IOException("Cannot verify ledger handles");
        return a.Links == 1 && b.Links == 1 && a.Volume == b.Volume &&
               a.IndexHi == b.IndexHi && a.IndexLo == b.IndexLo;
    }
}
'@ -ErrorAction Stop
            }
            if (![LabLedgerIdentity]::Same($Stream.SafeFileHandle, $current.SafeFileHandle)) {
                throw 'Ledger replaced during upgrade snapshot'
            }
        } elseif ([IO.File]::GetLastWriteTimeUtc($Stream.SafeFileHandle) -ne
                  [IO.File]::GetLastWriteTimeUtc($current.SafeFileHandle)) {
            # Timestamp stand-in for portable fixtures only. The lab refuses non-Windows hosts.
            throw 'Portable ledger fixture changed'
        }
    } finally { $current.Dispose() }
}

# Get-FileHash by path uses File.OpenRead, incompatible with the live
# append handle. Share writes and replacements, never write to the ledger.
function Get-LiveLedgerHash([string]$Path) {
    # Compaction may replace the path without changing the open stream.
    # Require two stable reads from separately opened handles, not retries.
    $first = $null
    foreach ($pass in 1,2) {
        $stream = [IO.File]::Open($Path, 'Open', 'Read', [IO.FileShare]'ReadWrite,Delete')
        try {
            $length = $stream.Length
            $hash = (Get-FileHash -InputStream $stream -Algorithm SHA256 -ErrorAction Stop).Hash
            Assert-LedgerBinding $stream $Path
            if ($stream.Position -ne $length -or $stream.Length -ne $length -or $hash -notmatch '^[A-F0-9]{64}$') {
                throw 'Unstable ledger during upgrade snapshot'
            }
            if ($pass -eq 1) { $first = $hash }
            elseif ($first -cne $hash) { throw 'Ledger changed between upgrade reads' }
        } finally { $stream.Dispose() }
    }
    return $first
}

function Get-UpgradeSnapshot {
    $files = foreach ($name in 'local-print-intents.jsonl','print-jobs.jsonl') {
        $path = Join-Path $data $name
        if (Test-Path -LiteralPath $path -ErrorAction Stop) {
            $name + ':' + (Get-LiveLedgerHash $path) + ':' + (Get-Acl -LiteralPath $path).Sddl
        } elseif ($name -eq 'local-print-intents.jsonl') {
            throw 'Healthy service is missing its local ledger'
        }
    }
    $updateId = (Get-Item $checkpoint).GetValue('UpdateDirectory')
    if (!$updateId) { throw 'Missing private update directory identity' }
    # Egress is blocked for this image, so only the heartbeat may change.
    # A partially written file, unexpected engine or lost state is not benign.
    $updateFiles = foreach ($file in Get-ChildItem -LiteralPath $updates -Force) {
        if ($file.Name -cne 'update.json' -or $file.PSIsContainer -or
            ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unexpected update file' }
        $record = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json
        if (!$record.last_alive) { throw 'Missing heartbeat' }
        $record.PSObject.Properties.Remove('last_alive')
        (Get-Acl -LiteralPath $file.FullName).Sddl + ':' + ($record | ConvertTo-Json -Depth 8 -Compress)
    }
    return [ordered]@{
        updateId = $updateId
        updateAcl = (Get-Acl -LiteralPath $updates).Sddl
        updateFiles = $updateFiles -join '|'
        image = (Get-FileHash $exe).Hash
        settings = (Get-FileHash $config).Hash
        acl = AclSnapshot
        principal = Previous
        fresh = (Get-Item $checkpoint).GetValue('ProvisionedDirectory')
        files = $files -join '|'
    }
}

function Invoke-UpgradeProbe([bool]$Paired) {
    # Never stop a healthy service before MSI preflight or between attempts.
    if ((Service).State -ne 'Running') { throw 'Upgrade requires a live service' }
    $id = Get-ServiceProduct
    $before = Get-UpgradeSnapshot
    if ($Paired -and !$before.updateFiles) { throw 'Paired supervisor did not persist its heartbeat' }
    if (($Paired -and $before.principal -cne $sid) -or
        (!$Paired -and (!$before.fresh -or $before.principal))) { throw 'Unexpected starting ownership' }

    Assert-RollbackRefusal $Paired
    if ((Get-ServiceProduct) -cne $id) { throw 'Disabled rollback refusal changed the package' }
    if ($Paired) { Assert-QuietStart $Paired }
    Assert-ViewerRefusal $Paired
    if ((Get-ServiceProduct) -cne $id) { throw 'Viewer refusal changed the package' }
    Transaction next -InjectFailure
    Assert-Version $thisVersion
    if ((Get-ServiceProduct) -cne $id) { throw 'Rollback lost the original product' }
    # The outgoing MSI must request startup. Healthy waits for readiness.
    if ((Service).State -notin 'Start Pending','Running') {
        throw 'Rollback did not start the original service'
    }
    Healthy $thisVersion $Paired | Out-Null
    Assert-UpgradeSnapshot $before (Get-UpgradeSnapshot)
    Write-Host "Late MSI failure: 0.2.0 resumed without lab startup; identity, data and ACL unchanged; paired=$Paired."

    Transaction next
    # The package version changes. The fixture deliberately embeds the very
    # same executable and must NOT identify itself as a new build on /health.
    Healthy $thisVersion $Paired -Registration $nextVersion | Out-Null
    if ((Get-ServiceProduct) -ceq $id) { throw 'The product code did not change' }
    Assert-UpgradeSnapshot $before (Get-UpgradeSnapshot)
    Write-Host "0.2.1 package with 0.2.0 engine: ownership, data and ACL unchanged; paired=$Paired."
    Transaction next -Remove
    Assert-Absent
    if (Test-Path 'HKLM:\SOFTWARE\GourmelyPrint\Installer') {
        if ((Get-Item 'HKLM:\SOFTWARE\GourmelyPrint\Installer').GetValue('ServiceProduct')) {
            throw 'Service marker persisted after removal'
        }
    }
}
