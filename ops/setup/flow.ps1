# The order of the installation. Everything that touches Windows is in
# machine.ps1, so the whole flow is tested with a power cut at every step.
#
# One rule: from the first change until the end there is always a task that
# finishes the job, forward or back, without anybody in front of the computer.

function Set-Phase($State, [string]$Phase) {
    $State.Phase = $Phase
    Save-State $State
    Write-SetupLog $Phase
}

function Complete-Setup($State) {
    # Only a healthy program gets here. What is left cannot take printing down.
    try { Remove-OldStart } catch { Write-SetupLog 'old-start-kept' $_ }
    Set-Phase $State 'done'
    Set-Notice 'listo'
    Unregister-Resume
}

function Undo-Setup($State) {
    if ($State.Phase -ne 'returning') { Set-Phase $State 'returning' }
    Wait-InstallerIdle
    $before = $State.Before
    $now = Get-Edition
    if ($now.Kind -eq 'service' -and $now.Version -eq $State.Version) {
        Invoke-Msi 'remove'
        $now = Get-Edition
    }
    if ($now.Kind -eq 'absent' -and $before.Kind -ne 'absent') {
        Invoke-Msi 'previous'
        $now = Get-Edition
    }
    if ($now.Kind -ne $before.Kind -or $now.Version -ne $before.Version) { throw 'The previous version is not back yet.' }
    if ($before.Kind -ne 'absent') {
        if ((Get-ProgramHash) -ne $before.Hash) { throw 'The previous program is not the same file.' }
        if ($before.Paired -and !$State.Later) { Assert-StationKept -Restored:($before.Kind -eq 'legacy') }
    }
    if ($State.Later) { Restore-OldStart }
    if ($before.Kind -eq 'legacy') { Restore-OldProgram $before }
    if ($before.Kind -eq 'service') { Assert-ServiceHealthy $before.Version $before.Paired }
    Set-Phase $State 'returned'
    Set-Notice 'regreso'
    Unregister-Resume
}

function Test-NewProgram($State) {
    Assert-ServiceHealthy $State.Version $State.Before.Paired
    if ($State.Before.Paired) { Assert-StationKept }
}

function Invoke-Setup {
    $version = Get-KitVersion
    $before = Get-Edition
    if ($before.Kind -eq 'service' -and [version]$before.Version -ge [version]$version) {
        Assert-ServiceHealthy $before.Version $null
        return 'already'
    }
    # Everything that can say no does it here, before any change.
    $before = Get-Before
    $state = New-SetupState $version $before
    Save-Previous $before
    Set-Phase $state 'prepared'
    Register-Resume
    try {
        Start-Notice $before
        Wait-PrintersQuiet
        Set-Phase $state 'installing'
        Stop-OldProgram $before
        Invoke-Msi 'install'
        Set-Phase $state 'checking'
        Test-NewProgram $state
    } catch {
        Write-SetupLog 'failed' $_
        Undo-Setup $state
        return 'returned'
    }
    Complete-Setup $state
    return 'done'
}

function Invoke-Resume {
    $state = Read-State
    if (!$state -or $state.Phase -in 'done', 'returned') { Unregister-Resume; return 'nothing' }
    # Windows Installer finishes or undoes its own work after a power cut.
    if (!(Test-InstallerIdle)) { return 'wait' }
    $now = Get-Edition
    if ($state.Phase -ne 'returning' -and $now.Kind -eq 'service' -and $now.Version -eq $state.Version) {
        $healthy = $false
        try { Test-NewProgram $state; $healthy = $true } catch { Write-SetupLog 'failed' $_ }
        if ($healthy) { Complete-Setup $state; return 'done' }
    }
    Undo-Setup $state
    return 'returned'
}

# Only when a person asks for it, days later. Never by itself.
function Invoke-GoBack {
    $state = Read-State
    if (!$state -or $state.Phase -ne 'done' -or $state.Before.Kind -eq 'absent') { throw 'There is no previous version to go back to.' }
    $state.Later = $true
    Set-Phase $state 'returning'
    Register-Resume
    Start-Notice $state.Before
    Undo-Setup $state
    return 'returned'
}
