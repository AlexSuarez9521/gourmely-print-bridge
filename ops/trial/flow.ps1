# No implicit printing. Only the two explicit, supervised steps submit a job.
# The return path is independent of the relay and takes precedence over a step.
function Assert-TrialWindow($record) {
    if (!(Test-TrialMark 'armed') -or (Test-TrialMark 'returning') -or
        (Test-TrialMark 'done') -or (Get-TrialTicks) -ge [long]$record.Deadline) {
        throw 'The trial is not armed or its time is up.'
    }
}

function Enter-TrialWindow($record) {
    $gate = Open-TrialGate
    try {
        Assert-TrialWindow $record
        return $gate
    } catch { $gate.Dispose(); throw }
}

function Invoke-TrialInstall {
    if ((Get-TrialEdition) -ne 'legacy') { throw 'Expected the original desktop.' }
    Assert-PreviousRestored
    Assert-InstallerIdle
    $original = Get-TrialDesktop
    Assert-ReturnImage $original.Hash
    if (!$original.Connected) { throw 'Desktop is offline.' }
    $baseline = @(Get-TrialQueueBaseline)
    Assert-LegacyIdle $baseline
    $before = Get-TrialBootWitness
    Save-TrialHistory
    $record = [pscustomobject]@{
        Id = [guid]::NewGuid().ToString('D')
        Desktop = $original
        Jobs = $baseline
        Boot = [string]$before.BootUtc.Ticks
        Deadline = [string]((Get-TrialTicks) + [TimeSpan]::FromMinutes(15).Ticks)
    }
    Save-TrialPlan $record
    Start-ReturnClock
    Assert-TrialWindow $record
    Assert-TrialHistory -Restored -Unchanged
    # Acquire only after the initial idle check. The desktop rechecks
    # idleness under the lock before stopping the pinned process.
    Stop-TrialDesktop -Desktop $original -Baseline $baseline -AcquireStop { Enter-TrialWindow $record }
    Assert-TrialHistory -Restored -Unchanged
    # The launch lease is separate from the return lock. A return either
    # fences a not-yet-started installer or sees the registered service.
    $launch = Open-TrialLaunchGate
    try {
        Assert-TrialWindow $record
        if ((Get-TrialEdition) -ne 'legacy') { throw 'The original registration changed.' }
        Set-TrialMark 'launching'
        Invoke-TrialMsi install $launch
    } finally { $launch.Dispose() }
    Assert-TrialWindow $record
    Assert-PreviousCashier $original.Sid
    Wait-TrialService
    Assert-TrialHistory
    if ((Test-TrialQueues) -ne $true) { throw 'Queue check failed.' }
    Assert-LegacyIdle $baseline
    Assert-TrialWindow $record
    Set-TrialMark 'installed'
    Write-Host 'Service healthy and paired; queues opened without a document. Return clock active.'
}

function Invoke-TrialPaper([int]$number) {
    $record = Read-TrialPlan
    Assert-TrialWindow $record
    if (!(Test-TrialMark 'installed') -or (Test-TrialMark "paper$number-start") -or
        ($number -eq 2 -and !(Test-TrialMark 'paper1-ok'))) { throw 'Wrong trial step or duplicate.' }
    Assert-PreviousCashier $record.Desktop.Sid
    Wait-TrialService
    Assert-TrialHistory
    Assert-LegacyIdle $record.Jobs
    $witness = Get-TrialBootWitness
    if ($number -eq 1 -and $witness.BootUtc.Ticks -ne [long]$record.Boot) { throw 'Unexpected restart.' }
    if ($number -eq 2 -and ($witness.BootUtc.Ticks -le [long]$record.Boot -or !$witness.NoInteractiveUser)) {
        throw 'Need a new boot without a signed-in cashier.'
    }
    $gate = Enter-TrialWindow $record
    try {
        if (Test-TrialMark "paper$number-start") { throw 'Already attempted.' }
        Set-TrialMark "paper$number-start"
    } finally { $gate.Dispose() }
    # Only the reservation is serialized. A stalled WSS exchange must
    # never block the clock. The channel separately pins the service PID.
    Assert-TrialWindow $record
    if ((Send-TrialPaper -Number $number -TrialId $record.Id) -ne $true) { throw 'No acknowledgement.' }
    $after = Get-TrialBootWitness
    if ($after.BootUtc -ne $witness.BootUtc -or ($number -eq 2 -and !$after.NoInteractiveUser)) {
        throw 'The session changed during the test.'
    }
    Assert-TrialWindow $record
    Assert-TrialHistory
    Set-TrialMark "paper$number-ok"
    Write-Host "CAJA $number acknowledged. A person must confirm the single paper. Never repeat it."
}

# A blocked spooler must not strand the service. The bridge returns no spooler
# id; only observe CAJA after a numbered attempt. Never remove or restart a job.
function Start-TrialQueueReader {
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    $info.UseShellExecute = $false
    $info.Arguments = @'
-NoProfile -NonInteractive -Command "try { for ($i=0; $i -lt 10; $i++) { if (!(Get-PrintJob -PrinterName CAJA -ErrorAction Stop)) { exit 0 }; Start-Sleep -Milliseconds 500 }; exit 1 } catch { exit 2 }"
'@
    [Diagnostics.Process]::Start($info)
}

function Wait-TrialPaper {
    $reader = Start-TrialQueueReader
    try {
        if (!$reader.WaitForExit(8000)) {
            $reader.Kill()
            return $false
        }
        return ($reader.ExitCode -eq 0)
    } finally { $reader.Dispose() }
}

function Invoke-TrialReturn([switch]$Timer) {
    $record = Read-TrialPlan
    if (!$Timer) {
        foreach ($number in 1,2) {
            if (Test-TrialMark "paper$number-unconfirmed") {
                Write-Warning "CAJA $number unconfirmed at return. Check the queue and paper; never repeat." -WarningAction Continue
            }
        }
    }
    if (Test-TrialMark 'done') { Stop-ReturnClock; return }
    if ($Timer -and !(Test-TrialMark 'returning') -and (Get-TrialTicks) -lt [long]$record.Deadline) {
        if (!(Test-TrialMark 'armed')) {
            Assert-TrialHistory -Restored -Unchanged
            Set-TrialMark 'armed'
        }
        return
    }
    # Publish intent before taking the lock: a late foreground command can no
    # longer stop the original desktop, install the service or submit paper.
    Set-TrialMark 'returning'
    $gate = Open-TrialGate
    try {
        if (Test-TrialMark 'done') { return }
        # A timed-out msiexec client may still be committing. Never infer
        # rollback from the old registration while that transaction is live.
        Assert-InstallerIdle
        if (!(Test-TrialMark 'launching') -or (Get-TrialEdition) -ne 'service') {
            # The returning mark excludes any later launch. If an earlier
            # launch still owns the lease, retry on the next tick.
            $fence = Open-TrialLaunchGate
            $fence.Dispose()
        }
        # A registered service proves the one-shot launch already happened,
        # even if the operator froze before releasing its lease. Never
        # interrupt an unsettled transaction in either case.
        Assert-InstallerIdle
        if ((Get-TrialEdition) -eq 'service') {
            $attempt = if (Test-TrialMark 'paper2-start') { 2 } elseif (Test-TrialMark 'paper1-start') { 1 }
            if ($attempt) {
                try { $empty = Wait-TrialPaper } catch { $empty = $false }
                if ($empty -ne $true) {
                    Write-Warning "CAJA $attempt unconfirmed. Returning anyway. Check the queue and paper; never repeat." -WarningAction Continue
                    try { Set-TrialMark "paper$attempt-unconfirmed" } catch { Write-Warning 'Could not save the warning.' -WarningAction Continue }
                }
            }
            Assert-InstallerIdle
            Invoke-TrialMsi remove
        }
        if ((Get-TrialEdition) -eq 'absent') {
            Assert-PreviousRestored
            Invoke-TrialMsi restore
        }
        if ((Get-TrialEdition) -ne 'legacy') { throw 'Unexpected registered version.' }
        Assert-PreviousRestored
        Assert-TrialHistory -Restored
        if ((Get-LegacyHash) -ne $record.Desktop.Hash) { throw 'Unexpected desktop image.' }
        Set-TrialMark 'machine-restored'
        Write-TrialDiagnostic 'machine'
        if (!(Restore-TrialDesktop -Desktop $record.Desktop)) {
            Write-Host '0.1.9 restored on disk. Waiting for the original user to sign in.'
            return
        }
        try { Assert-TrialHistory -Restored } catch { Write-TrialDiagnostic 'history' $_; throw }
        Set-TrialMark 'done'
        Write-TrialDiagnostic 'verified'
        try { Stop-ReturnClock } catch { Write-TrialDiagnostic 'clock' $_; throw }
        Write-Host '0.1.9 running as the original user. Check relay separately when online.'
    } finally { $gate.Dispose() }
}

function Invoke-TrialStep([ValidateSet('Install','Paper1','Paper2')][string]$Step) {
    try {
        if ($Step -eq 'Install') { Invoke-TrialInstall }
        else { Invoke-TrialPaper ([int]$Step.Substring(5)) }
    } catch {
        $cause = $_.Exception.Message
        try {
            if (Test-TrialMark 'plan.json') { Invoke-TrialReturn }
        } catch { throw 'Trial stopped. Return incomplete. Check Windows and run return.ps1. Do not repeat a paper.' }
        throw "Trial stopped: $cause Never repeat a paper."
    }
}
