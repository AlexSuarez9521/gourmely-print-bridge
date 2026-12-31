# The order of the installation. Everything that touches Windows is in
# machine.ps1, so the whole flow is tested with a power cut at every step.
#
# One rule above all others: at any moment, after any failure, ONE program
# prints, without anybody at the keyboard, and nothing waits for ever.
# So on the way back the previous program opens first. What can be checked,
# tidied or written down comes later and can only be reported.

function Set-Phase($State, [string]$Phase) {
    $State.Phase = $Phase
    Write-SetupLog $Phase
    Save-State $State
}
# For everything that must not decide whether the shop prints.
function Try-Step([string]$Name, [scriptblock]$Action) {
    try { [void](. $Action) } catch { Write-SetupLog "problem-$Name" $_ }
}

# Usually there is nothing left and the task goes. If another program's work, or
# some that nobody can tell apart, is still pending, the task stays and watches.
function Complete-Task($State) {
    # Everything after «done» or «returned» was also tried. Without this mark,
    # a cut in between left the old logon task behind (sixth run).
    Try-Step 'state' { $State.Tidy = $true; Save-State $State }
    $watch = $false
    try { $watch = Test-Leftover $State } catch { Write-SetupLog 'problem-leftover' $_; $watch = $true }
    if ($watch) { Write-SetupLog 'watching'; Try-Step 'watch' { Register-Resume -Watch } }
    else { Try-Step 'task' { Unregister-Resume } }
}
function Complete-Setup($State) {
    # Only a healthy program gets here. Nothing below can take printing down.
    Try-Step 'state' { Set-Phase $State 'done' }
    # The power can also go when everything was in place, before Windows closed
    # its own books. It prints, so nobody may undo it tomorrow.
    Try-Step 'hand-rollback' { Remove-Rollback $State }
    Try-Step 'other-registration' { Remove-OtherRegistration $State }
    Try-Step 'old-start' { Remove-OldStart }
    Set-Notice 'listo'
    Complete-Task $State
}

# The normal way back: Windows Installer removes one and installs the other.
function Undo-Package($State) {
    $before = $State.Before
    Clear-Installer
    if ((Get-InstallerState) -eq 'suspended') {
        # Windows first undoes the installation that the power cut interrupted.
        Invoke-Msi $(if ($before.Kind -eq 'absent') { 'install' } else { 'previous' }) -Settle
    }
    if (Test-NewRegistered $State) { Invoke-Msi 'remove' }
    if ($before.Kind -ne 'absent' -and !(Test-PreviousRegistered $before)) { Invoke-Msi 'previous' }
}

function Undo-Setup($State) {
    $before = $State.Before
    if ($State.Phase -ne 'returning') { Try-Step 'state' { Set-Phase $State 'returning' } }
    if ($before.Kind -eq 'legacy') {
        # After a cut Windows Installer first undoes what it left half done. That
        # took from 35 seconds to 4 minutes in the lab, with nobody printing. By
        # hand it is a few seconds, so it is the first choice then.
        if (!(Test-AfterCut) -and !(Test-OldReady $before)) { Try-Step 'package' { Undo-Package $State } }
        # Also when Windows Installer could not, or not completely.
        if (!(Test-OldReady $before)) { Try-Step 'by-hand' { Repair-OldProgram $State } }
        Try-Step 'old-start' { Restore-OldStart }
        # The only step that may stop here, and then the task tries again.
        Restore-OldProgram $before
        # It prints again. Now what can be slow, so that the installer works later.
        Try-Step 'hand-rollback' { Remove-Rollback $State }
        Try-Step 'registration' { Remove-NewRegistration }
        Try-Step 'listing' { Restore-Listing $State }
        Try-Step 'icons' { Remove-NewIcons }
        Restore-OldProgram $before
        Try-Step 'check' {
            $now = Get-Edition
            if ($now.Kind -ne 'legacy' -or $now.Version -ne $before.Version) { throw "Windows shows $($now.Kind) $($now.Version)" }
            if ($before.Paired -and !$State.Later) { Assert-StationKept -Restored }
        }
    } else {
        Try-Step 'package' { Undo-Package $State }
        if ($before.Kind -eq 'service') { Assert-ServiceHealthy $before.Version $before.Paired }
        elseif (Test-NewRegistered $State) { throw 'The new program is still installed.' }
    }
    Try-Step 'state' { Set-Phase $State 'returned' }
    Set-Notice 'regreso'
    Complete-Task $State
}

function Test-NewProgram($State) {
    Assert-ServiceHealthy $State.Version $State.Before.Paired
    # Healthy, connected and with its station: a difference in the history is
    # something to read in the log, not a reason to stop a shop that prints.
    if ($State.Before.Paired) { Try-Step 'history' { Assert-StationKept } }
}

function Invoke-Setup {
    $version = Get-KitVersion
    $now = Get-Edition
    if ($now.Kind -eq 'service' -and [version]$now.Version -ge [version]$version) {
        Assert-ServiceHealthy $now.Version $null
        return 'already'
    }
    # Everything that can say no does it here, before any change.
    $before = Get-Before
    $state = New-SetupState $version $before
    Save-Previous $before
    Set-Phase $state 'prepared'
    Register-Resume
    try {
        Try-Step 'notice' { Start-Notice $before }
        Wait-PrintersQuiet
        Set-Phase $state 'installing'
        Stop-OldProgram $before
        # Closed first, so that no ticket changes while it is copied.
        Try-Step 'history-copy' { Save-StationCopy $before }
        Invoke-Msi 'install'
        Try-Step 'state' { Set-Phase $state 'checking' }
        Test-NewProgram $state
    } catch {
        Write-SetupLog 'failed' $_
        Undo-Setup $state
        return 'returned'
    }
    Complete-Setup $state
    return 'done'
}

# Runs when the computer starts and every minute, until there is an end.
function Invoke-Resume {
    $state = Read-State
    if (!$state) { Unregister-Resume; return 'nothing' }
    if ($state.Phase -in 'done', 'returned') {
        if (Test-StillRight $state) {
            if (!$state.Tidy) {
                if ($state.Phase -eq 'done') { Complete-Setup $state } else { Set-AfterCut; Undo-Setup $state }
                return 'tidied'
            }
            if (Test-Leftover $state) { return 'watching' }
            Unregister-Resume
            return 'nothing'
        }
        # Another installer ran what was left and brought the other program back.
        Write-SetupLog 'undone-by-another-installer'
        $state.Phase = if ($state.Phase -eq 'done') { 'installing' } else { 'returning' }
        $state.Tidy = $false
    }
    Set-AfterCut
    if ((Get-InstallerState) -eq 'busy') {
        # Really alive, and it has a limit.
        if (!(Test-InstallerStuck)) { return 'wait' }
        Try-Step 'installer' { Clear-Installer -Now }
    }
    if ($state.Phase -eq 'installing' -and !(Test-NewInstalled $state) -and !(Test-OldRunning)) {
        # The power was cut in the middle and nothing prints. Once, and only
        # once, go forward: the new program prints without anybody signing in.
        Try-Step 'finish' {
            Set-Phase $state 'finishing'
            # Windows looks for older versions before it undoes what the cut left,
            # so it missed 0.1.9 and listed both. Undo first, then install.
            if (Test-Leftover $state) { Try-Step 'settle' { Invoke-Msi 'previous' -Settle } }
            Invoke-Msi 'install'
        }
    }
    # Working is not enough: a service that Windows does not have on its list of
    # programs could never be updated or removed again.
    if ($state.Phase -ne 'returning' -and (Get-InstallerState) -ne 'busy' -and (Test-NewInstalled $state)) {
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
    if (!$state -or $state.Phase -ne 'done' -or $state.Before.Kind -ne 'legacy') { throw 'No hay una versión anterior para volver.' }
    Wait-PrintersQuiet
    $state.Later = $true
    $state.Since = Get-Stamp
    $state.Tidy = $false
    Set-Phase $state 'returning'
    Register-Resume
    Try-Step 'notice' { Start-Notice $state.Before }
    Undo-Setup $state
    return 'returned'
}
