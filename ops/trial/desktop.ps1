# Supervised 0.1.9 only. The independent return clock calls Restore again
# after sign-in. No startup hook is left to race the user's own Run entry.
function Get-LegacyHash {
    $exe = 'C:\Program Files\GourmelyPrint Bridge\print-bridge.exe'
    $file = Get-Item -LiteralPath $exe -ErrorAction Stop
    if (($file.Attributes -bor $file.Directory.Attributes) -band [IO.FileAttributes]::ReparsePoint) { throw 'Image' }
    $versions = @(foreach ($item in Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall' -ErrorAction Stop) {
        if ($item.GetValue('DisplayName') -eq 'GourmelyPrint Bridge') { $item.GetValue('DisplayVersion') }
    })
    if ($versions.Count -ne 1 -or $versions[0] -notin @('0.1.9','0.1.9.0')) { throw 'Registration' }
    return (Get-FileHash -LiteralPath $exe -Algorithm SHA256 -ErrorAction Stop).Hash
}

function Get-LegacyStatus {
    $name = 'localhost.gourmelyhub.busticco.com'
    $reply = & 'C:\Windows\System32\curl.exe' --disable --silent --fail --max-time 4 --noproxy '*' --resolve "$($name):8181:127.0.0.1" "https://$($name):8181/health"
    if ($LASTEXITCODE) { throw 'Unavailable' }
    $reply | ConvertFrom-Json -ErrorAction Stop
}

function Assert-LimitedDesktop($ProcessId) {
    if (!('TrialDesktopToken' -as [type])) {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class TrialDesktopToken {
    [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(uint access, bool inherit, int id);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("advapi32.dll")] static extern bool OpenProcessToken(IntPtr p, uint access, out IntPtr token);
    [DllImport("advapi32.dll")] static extern bool GetTokenInformation(IntPtr token, int info, out int value, int size, out int bytes);
    public static bool Limited(int id) {
        IntPtr process = OpenProcess(0x1000, false, id);
        if (process == IntPtr.Zero) return false;
        try {
            IntPtr token;
            if (!OpenProcessToken(process, 8, out token)) return false;
            try {
                int elevated, bytes;
                return GetTokenInformation(token, 20, out elevated, 4, out bytes) && bytes == 4 && elevated == 0;
            } finally { CloseHandle(token); }
        } finally { CloseHandle(process); }
    }
}
'@
    }
    if (![TrialDesktopToken]::Limited($ProcessId)) { throw 'Unexpected elevation' }
}

function Get-CashierShell {
    $shells = @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -ErrorAction Stop)
    if (!$shells.Count) { return }
    if ($shells.Count -ne 1 -or $shells[0].SessionId -le 0) { throw 'Ambiguous session' }
    $user = Invoke-CimMethod -InputObject $shells[0] -MethodName GetOwner -ErrorAction Stop
    $sidInfo = Invoke-CimMethod -InputObject $shells[0] -MethodName GetOwnerSid -ErrorAction Stop
    if ($sidInfo.ReturnValue -ne 0 -or $user.ReturnValue -ne 0 -or !$user.Domain -or !$user.User) { throw 'Shell' }
    [pscustomobject]@{Id=$shells[0].SessionId; Sid=$sidInfo.Sid; Account=($user.Domain+'\'+$user.User); ShellPid=$shells[0].ProcessId}
}

function Assert-Cashier($Shell) {
    if (!$Shell -or $Shell.Sid -notmatch '^S-1-5-21-\d+-\d+-\d+-\d+$' -or $Shell.Sid -match '-(500|501)$') { throw 'Session' }
    Assert-LimitedDesktop $Shell.ShellPid
}

function Get-LegacyProcesses {
    Get-CimInstance Win32_Process -Filter "Name='print-bridge.exe'" -ErrorAction Stop
}
function Get-LegacyListeners {
    Get-NetTCPConnection -State Listen -ErrorAction Stop | Where-Object LocalPort -eq 8181
}
function Assert-NoPrintService {
    if (Get-CimInstance Win32_Service -Filter "Name='GourmelyPrint'" -ErrorAction Stop) { throw 'Service exists' }
}

function Get-TrialDesktop {
    [CmdletBinding()]param()
    try {
        $ErrorActionPreference = 'Stop'
        $stage='probe-session'
        Assert-NoPrintService
        $cashier = Get-CashierShell
        Assert-Cashier $cashier
        $exe = 'C:\Program Files\GourmelyPrint Bridge\print-bridge.exe'
        $stage='probe-process'
        $rows = @(Get-LegacyProcesses)
        if ($rows.Count -ne 1 -or $rows[0].SessionId -ne $cashier.Id -or $rows[0].ExecutablePath -ne $exe) { throw 'Process' }
        $id = [int]$rows[0].ProcessId
        $pin = Get-Process -Id $id -ErrorAction Stop
        try {
            $null = $pin.Handle
            $stage='probe-owner'
            $who = Invoke-CimMethod -InputObject $rows[0] -MethodName GetOwnerSid -ErrorAction Stop
            if ($who.ReturnValue -ne 0 -or $who.Sid -cne $cashier.Sid -or $pin.Path -ne $exe) { throw 'Owner' }
            Assert-LimitedDesktop $id
            $stage='probe-image'
            $hash = Get-LegacyHash
            if ($hash -notmatch '^[a-f0-9]{64}$') { throw 'Image' }
            foreach ($sample in 1,2) {
                $stage='probe-listener'
                $listeners = @(Get-LegacyListeners)
                if ($listeners.Count -ne 1 -or $listeners[0].LocalAddress -ne '127.0.0.1' -or
                    $listeners[0].OwningProcess -ne $id -or $pin.HasExited) { throw 'Listener' }
                $stage='probe-health'
                $status = Get-LegacyStatus
                if ($status.ok -isnot [bool] -or !$status.ok -or $status.version -cne '0.1.9' -or
                    $status.configuration_security -or $status.relay.paired -isnot [bool] -or !$status.relay.paired -or
                    $status.relay.connected -isnot [bool] -or $status.relay.ledger_recovered -or
                    $status.local_print_intents.ok -isnot [bool] -or !$status.local_print_intents.ok) { throw 'Health' }
                if ($sample -eq 1) { Start-Sleep -Milliseconds 400 }
            }
            $stage='probe-stable'
            if ($pin.HasExited -or @(Get-LegacyProcesses).Count -ne 1) { throw 'Unstable process' }
            [pscustomobject]@{Sid=[string]$who.Sid; ProcessId=$id; Hash=$hash; Connected=$status.relay.connected
                StartedUtcTicks=[string]$pin.StartTime.ToUniversalTime().Ticks}
        } finally { $pin.Dispose() }
    } catch { Write-TrialDiagnostic $stage $_; throw 'Trial desktop identity or health could not be verified.' }
}

# Capture only stable spooler identity, never a document name, owner or contents.
function Get-TrialQueueBaseline {
    $printers = @(Get-Printer -ErrorAction Stop)
    if (!$printers.Count) { throw 'No queues' }
    foreach ($item in $printers) {
        $queue = [string]$item.Name
        if (!$queue) { throw 'Unknown queue' }
        foreach ($job in @(Get-PrintJob -PrinterName $queue -ErrorAction Stop)) {
            if ($queue.Trim() -in @('cocina','CAJA','tirilla 58')) { throw 'Active queue not idle' }
            if ($job.SubmittedTime -isnot [datetime] -or $job.SubmittedTime -eq [datetime]::MinValue -or
                [long]$job.Id -le 0) { throw 'Unknown job identity' }
            [pscustomobject]@{ Queue=$queue; Id=[long]$job.Id; Submitted=[string]$job.SubmittedTime.ToUniversalTime().Ticks }
        }
    }
}

function Assert-LegacyIdle([object[]]$Expected=@()) {
    $current = @(Get-TrialQueueBaseline)
    if ($current.Count -ne $Expected.Count) { throw 'Queue inventory changed' }
    foreach ($job in $current) {
        $matchesFound = @($Expected | Where-Object {
            $_.Queue -ceq $job.Queue -and $_.Id -eq $job.Id -and $_.Submitted -ceq $job.Submitted
        })
        if ($matchesFound.Count -ne 1) { throw 'Queue inventory changed' }
    }
}

function Stop-TrialDesktop {
    [CmdletBinding()]param([Parameter(Mandatory)]$Desktop,[Parameter(Mandatory)][scriptblock]$AcquireStop,[object[]]$Baseline=@())
    try {
        $ErrorActionPreference = 'Stop'
        $pin = Get-Process -Id ([int]$Desktop.ProcessId) -ErrorAction Stop
        try {
            # Force acquisition before rechecking. Never reopen by name to kill.
            $null = $pin.Handle
            $live = Get-TrialDesktop
            if ($live.Sid -cne $Desktop.Sid -or $live.Hash -ne $Desktop.Hash -or
                $live.ProcessId -ne $Desktop.ProcessId -or $live.StartedUtcTicks -cne $Desktop.StartedUtcTicks -or
                [string]$pin.StartTime.ToUniversalTime().Ticks -cne $live.StartedUtcTicks) { throw 'Changed worker' }
            Assert-LegacyIdle $Baseline
            $lease = & $AcquireStop
            try {
                if (!$lease) { throw 'Lease missing' }
                # A job can arrive while acquiring the cutover lock.
                Assert-LegacyIdle $Baseline
                if ($pin.HasExited) { throw 'Exited' }
                $pin.Kill()
                if (!$pin.WaitForExit(10000)) { throw 'Timeout' }
            } finally { if ($lease) { $lease.Dispose() } }
        } finally { $pin.Dispose() }
        if ((Get-LegacyProcesses) -or (Get-LegacyListeners)) { throw 'Still running' }
        Assert-LegacyIdle $Baseline
    } catch { throw 'Trial desktop did not reach a verified idle stop.' }
}

function Resolve-TrialAccountSid([string]$Account) {
    ([Security.Principal.NTAccount]::new($Account)).Translate([Security.Principal.SecurityIdentifier]).Value
}

function Get-OwnedLaunch($Name,$Cashier,$Exe) {
    $found = @(Get-ScheduledTask -TaskPath '\' -ErrorAction Stop | Where-Object TaskName -eq $Name)
    if (!$found.Count) { return }
    $entry = $found[0]
    if ($found.Count -ne 1 -or $entry.Description -cne "GourmelyPrint one-shot $Name" -or
        $entry.Triggers -or @($entry.Actions).Count -ne 1 -or $entry.Actions[0].Execute -ne $Exe -or
        $entry.Actions[0].Arguments -or $entry.Actions[0].WorkingDirectory -ne 'C:\Program Files\GourmelyPrint Bridge' -or
        $entry.Principal.LogonType -ne 'Interactive' -or $entry.Principal.RunLevel -ne 'Limited') { throw 'Unowned task' }
    # Scheduler may return an unqualified account. Never trust the name alone.
    $user = $entry.Principal.UserId
    if ($user -notin @($Cashier.Sid,$Cashier.Account)) {
        try {
            if (!$user -or $user -ne $Cashier.Account.Split('\')[-1] -or
                (Resolve-TrialAccountSid $user) -cne $Cashier.Sid) { throw 'Principal mismatch' }
        } catch { Write-TrialDiagnostic 'task-principal' $_; throw }
    }
    return $entry
}

function New-TrialDesktopTask($Name,$Cashier,$Exe) {
    $action = New-ScheduledTaskAction -Execute $Exe -WorkingDirectory 'C:\Program Files\GourmelyPrint Bridge'
    $principal = New-ScheduledTaskPrincipal -UserId $Cashier.Sid -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName $Name -TaskPath '\' -Description "GourmelyPrint one-shot $Name" -Action $action -Principal $principal -Settings $settings | Out-Null
}

function Request-TrialDesktop($Name,$Cashier,$Exe,$Desktop) {
    $stage='task-read'
    try {
        if (Test-TrialMark 'desktop-requested') { Write-TrialDiagnostic 'already-requested'; return }
        if (!(Get-OwnedLaunch $Name $Cashier $Exe)) {
            $stage='task-register'
            New-TrialDesktopTask $Name $Cashier $Exe
        }
        $stage='task-read'
        $owned = Get-OwnedLaunch $Name $Cashier $Exe
        if (!$owned) { throw 'Missing task' }
        if ($owned.State -ne 'Ready') { Write-TrialDiagnostic 'task-info'; return }
        $stage='task-info'
        $info = Get-ScheduledTaskInfo -TaskName $Name -TaskPath '\' -ErrorAction Stop
        if ($info.LastTaskResult -ne 0x41303 -or $info.LastRunTime -ge [datetime]'2000-01-01') {
            Write-TrialDiagnostic 'already-requested'
            return
        }
        $stage='preflight'
        Assert-NoPrintService
        $current = Get-CashierShell
        Assert-Cashier $current
        if ($current.Sid -cne $Cashier.Sid -or $current.Id -ne $Cashier.Id -or
            $current.ShellPid -ne $Cashier.ShellPid -or (Get-LegacyHash) -ne $Desktop.Hash) { throw 'Preflight changed' }
        # A logon start during registration wins; observe it instead of racing it.
        if ((Get-LegacyListeners) -or (Get-LegacyProcesses)) { return 'observe' }
        $stage='task-start'
        Start-ScheduledTask -TaskName $Name -TaskPath '\' -ErrorAction Stop
        Set-TrialMark 'desktop-requested'
        Write-TrialDiagnostic 'task-start'
    } catch { Write-TrialDiagnostic $stage $_; throw }
}

function Start-TrialObservation { [Diagnostics.Stopwatch]::StartNew() }

function Restore-TrialDesktop {
    [CmdletBinding()]param([Parameter(Mandatory)]$Desktop)
    $stage='preflight'
    try {
        $ErrorActionPreference = 'Stop'
        Assert-NoPrintService
        if ($Desktop.Hash -notmatch '^[a-f0-9]{64}$' -or (Get-LegacyHash) -ne $Desktop.Hash -or
            $Desktop.Sid -notmatch '^S-1-5-21-\d+-\d+-\d+-\d+$') { throw 'Invalid original' }
        $cashier = Get-CashierShell
        if (!$cashier) {
            if ((Get-LegacyProcesses) -or (Get-LegacyListeners)) { throw 'Unknown session owner' }
            Write-TrialDiagnostic 'wait-signin'
            return $false
        }
        Assert-Cashier $cashier
        if ($cashier.Sid -cne $Desktop.Sid) { throw 'Wrong user' }
        $exe = 'C:\Program Files\GourmelyPrint Bridge\print-bridge.exe'
        $name = "GourmelyPrint-Trial019-$($Desktop.Hash.Substring(0,20))-$([int]$Desktop.ProcessId)"
        # The return gate serializes the operator and clock. Neither a same-name
        # viewer nor a Start request proves the pinned desktop is serving.
        # Without any program there is nothing to wait for beyond 25 seconds. Once
        # one is starting, allow three minutes: the shop's till needs more
        # than the eleven seconds left on 30 Dec 2026 to open its listener.
        $timer=Start-TrialObservation
        $empty=0; $requested=$false; $healthy=$null; $limit=25
        for ($i=0; $i -lt 440 -and $timer.Elapsed.TotalSeconds -lt $limit; $i++) {
            if ($i) { Start-Sleep -Milliseconds 500 }
            $stage='wait-process'
            $processes=@(Get-LegacyProcesses)
            $listeners=@(Get-LegacyListeners)
            if ($processes.Count -gt 1 -or $listeners.Count -gt 1) { throw 'Ambiguous desktop' }
            if (!$processes.Count -and !$listeners.Count) {
                $empty++
                # Preserve the original eight-second logon grace even when
                # two empty observations happen much sooner.
                if ($timer.Elapsed.TotalSeconds -ge 8 -and $empty -ge 2 -and !$requested) {
                    $result = Request-TrialDesktop $name $cashier $exe $Desktop
                    $requested = $result -ne 'observe'
                    if ($requested) { $limit=$timer.Elapsed.TotalSeconds + 180 }
                    $empty=0
                }
                continue
            }
            $empty=0
            if ($limit -eq 25) { $limit=$timer.Elapsed.TotalSeconds + 180 }
            $stage='wait-listener'
            if (!$listeners.Count -or !$processes.Count) { continue }
            $stage='health'
            try { $healthy=Get-TrialDesktop } catch { continue }
            break
        }
        if (!$healthy -or $healthy.Hash -ne $Desktop.Hash -or $healthy.Sid -cne $Desktop.Sid) { throw 'Recovery mismatch' }
        $stage='task-read'
        if (Get-OwnedLaunch $name $cashier $exe) {
            $stage='task-cleanup'
            Unregister-ScheduledTask -TaskPath '\' -TaskName $name -Confirm:$false -ErrorAction Stop
            if (Get-OwnedLaunch $name $cashier $exe) { throw 'Cleanup' }
            $stage='verify-again'
            $after = Get-TrialDesktop
            if ($after.ProcessId -ne $healthy.ProcessId -or $after.StartedUtcTicks -cne $healthy.StartedUtcTicks -or
                $after.Hash -ne $Desktop.Hash -or $after.Sid -cne $Desktop.Sid) { throw 'Process changed' }
        }
        return $true
    } catch {
        Write-TrialDiagnostic $stage $_
        throw 'Trial desktop return could not be verified.'
    }
}
