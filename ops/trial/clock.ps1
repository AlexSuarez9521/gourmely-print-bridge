# One clock independent of the operator's process, desktop, and network.
function Get-ReturnIdentity {
    $id = [guid](Read-TrialPlan).Id
    $name = "GourmelyPrint-Trial-$($id.ToString('N'))"
    $exe = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $PSScriptRoot + '\return.ps1" -Timer -KitHash ' + $KitHash.ToUpperInvariant()
    [pscustomobject]@{Name=$name; Exe=$exe; Arguments=$arguments}
}
function Get-ReturnClock($identity) {
    $tasks = @(Get-ScheduledTask -TaskPath '\' -ErrorAction Stop | Where-Object TaskName -ceq $identity.Name)
    if (!$tasks.Count) { return }
    $entry = $tasks[0]
    if ($tasks.Count -ne 1 -or $entry.Description -cne $identity.Name -or @($entry.Actions).Count -ne 1 -or
        $entry.Actions[0].Execute -ne $identity.Exe -or $entry.Actions[0].Arguments -cne $identity.Arguments -or
        $entry.Principal.UserId -notin @('SYSTEM','NT AUTHORITY\SYSTEM','S-1-5-18') -or
        $entry.Actions[0].WorkingDirectory -ne $PSScriptRoot) { throw 'Different clock; not touching it.' }
    return $entry
}

function Start-ReturnClock {
    $id = Get-ReturnIdentity
    if (Get-ReturnClock $id) { throw 'Clock already exists.' }
    $a = New-ScheduledTaskAction -Execute $id.Exe -Argument $id.Arguments -WorkingDirectory $PSScriptRoot
    $p = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
    $start = New-ScheduledTaskTrigger -AtStartup
    $repeat = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 1)
    Register-ScheduledTask -TaskName $id.Name -TaskPath '\' -Description $id.Name -Principal $p `
        -Action $a -Trigger @($start,$repeat) -Settings $settings -ErrorAction Stop | Out-Null
    $clock = Get-ReturnClock $id
    if (!$clock -or !$clock.Settings.Enabled -or $clock.Settings.RunOnlyIfNetworkAvailable -or
        @($clock.Triggers).Count -ne 2 -or
        !($clock.Triggers | Where-Object { $_.Enabled -and $_.CimClass.CimClassName -eq 'MSFT_TaskBootTrigger' }) -or
        !($clock.Triggers | Where-Object { $_.Enabled -and $_.CimClass.CimClassName -eq 'MSFT_TaskTimeTrigger' -and
            $_.Repetition.Interval -eq 'PT1M' })) { throw 'Return triggers did not register.' }
    Start-ScheduledTask -TaskName $id.Name -TaskPath '\' -ErrorAction Stop
    for ($i=0; $i -lt 40; $i++) {
        Start-Sleep -Milliseconds 500
        if (Test-TrialMark 'armed') { return }
    }
    throw 'No proof that the independent clock can run.'
}

function Stop-ReturnClock {
    $identity = Get-ReturnIdentity
    if (Get-ReturnClock $identity) {
        Unregister-ScheduledTask -TaskName $identity.Name -TaskPath '\' -Confirm:$false -ErrorAction Stop
        if (Get-ReturnClock $identity) { throw 'Clock cleanup incomplete.' }
    }
}
