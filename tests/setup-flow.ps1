# A pretend shop with the real order of steps (ops/setup/flow.ps1). Windows
# Installer is not one step here: it removes the old files, copies the new ones,
# creates the service, changes the owner of the station and starts it, and the
# lights can go out between any two of those.
#
# One question after every cut and every fault: WHO PRINTS one minute after the
# power is back? It must be one program. Never none, never two.
param([switch]$Table)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../ops/setup/flow.ps1"
function Check($ok, $why = '') { if (!$ok) { throw "Failed line $($MyInvocation.ScriptLineNumber): $why" } }

class PowerCut : Exception { PowerCut() : base('power') {} }

# ---- the computer -----------------------------------------------------------
function New-Shop([string]$Kind = 'legacy', [string]$Version = '0.1.9', [bool]$Paired = $true) {
    $script:AfterCut = $false
    $file = @{ legacy = 'old'; service = 'mid'; absent = '' }[$Kind]
    $script:shop = @{
        # Disk and registry: what a power cut keeps.
        reg = @(if ($file) { $file }); file = $file; svc = ($Kind -eq 'service'); acl = $(if ($Kind -eq 'service') { 'service' } else { 'cashier' })
        run = ($Kind -eq 'legacy'); runCopy = $false; task = $false; state = $null; saved = ''; exeCopy = ''
        inProgress = $false; undo = $null
        # Memory: what a power cut loses.
        desktop = ($Kind -eq 'legacy'); running = ($Kind -eq 'service'); msiexec = $false; notice = $null
        # The scenario.
        version = $Version; paired = $Paired; healthy = $true; signedIn = $true; settles = $true; busy = $false
        steps = 0; cutAt = 0; dark = $false; fault = ''; faultOnce = $false; throwAt = 0; fullAfter = ''; provable = $true; missed = @(); windows = $true; icons = $(if ($Kind -eq 'legacy') { 'old' } else { '' }); stranger = ''; strangerUndo = $false; watch = $false; log = @(); two = $false; trace = @()
    }
}
function Light { if ($shop.dark) { throw [PowerCut]::new() } }
function Watch { if ((Test-OldPrints) -and (Test-NewPrints)) { $shop.two = $true } }
function Cut { $shop.dark = $true; $shop.desktop = $false; $shop.running = $false; $shop.msiexec = $false; throw [PowerCut]::new() }
# Every change to the computer goes through here.
function Change([string]$Name, [scriptblock]$Action) {
    Light
    if ($shop.fault -eq $Name) { if ($shop.faultOnce) { $shop.fault = '' }; throw "fault in $Name" }
    $shop.steps++
    $shop.trace += "before $Name"
    if ($shop.steps -eq $shop.cutAt) { Cut }
    if ($shop.steps -eq $shop.throwAt) { throw "one fault before $Name" }
    . $Action
    Watch
    if ($shop.fullAfter -eq $Name) { $shop.fault = 'state' }
    $shop.steps++
    $shop.trace += "after $Name"
    if ($shop.steps -eq $shop.cutAt) { Cut }
    if ($shop.steps -eq $shop.throwAt) { throw "one fault after $Name" }
}
function Test-OldPrints { $shop.desktop -and $shop.acl -eq 'cashier' }
function Test-NewPrints { $shop.running -and $shop.svc -and $shop.acl -eq 'service' -and ($shop.file -eq 'mid' -or ($shop.file -eq 'new' -and $shop.healthy)) }
function Get-Who { @(if (Test-OldPrints) { 'old' }; if (Test-NewPrints) { 'new' }) -join '+' }

# ---- Windows Installer ------------------------------------------------------
$disk = 'reg', 'file', 'svc', 'acl'
function Invoke-Package([string]$Operation) {
    Change "$Operation-begin" {
        $shop.undo = @{}; foreach ($key in $disk) { $shop.undo[$key] = $shop[$key] }
        $shop.inProgress = $true; $shop.msiexec = $true
    }
    try {
        switch ($Operation) {
            'install' {
                Change 'install-unregister' { $shop.reg = @() }
                Change 'install-delete' { $shop.file = '' }
                Change 'install-copy' { $shop.file = 'new' }
                Change 'install-service' { $shop.svc = $true }
                Change 'install-owner' { $shop.acl = 'service' }
                Change 'install-register' { $shop.reg = @('new') }
                Change 'install-start' { $shop.running = $true }
            }
            'remove' {
                Change 'remove-stop' { $shop.running = $false }
                Change 'remove-owner' { $shop.acl = 'cashier' }
                Change 'remove-service' { $shop.svc = $false }
                Change 'remove-delete' { $shop.file = '' }
                Change 'remove-unregister' { $shop.reg = @() }
            }
            'previous' {
                Change 'previous-copy' { $shop.file = $shop.saved }
                if ($shop.saved -eq 'mid') { Change 'previous-service' { $shop.svc = $true; $shop.acl = 'service'; $shop.running = $true } }
                Change 'previous-register' { $shop.reg = @($shop.saved) }
            }
        }
        Change "$Operation-commit" { $shop.inProgress = $false; $shop.undo = $null; $shop.msiexec = $false }
    } catch {
        if ($shop.dark) { throw }
        Undo-Package-Windows
        throw "Windows Installer: $Operation 1603"
    }
}
function Undo-Package-Windows {
    foreach ($key in $disk) { $shop[$key] = $shop.undo[$key] }
    $shop.running = $shop.svc -and $shop.file -ne ''
    $shop.inProgress = $false; $shop.undo = $null; $shop.msiexec = $false
}
function Invoke-Msi([string]$Operation, [switch]$Settle) {
    Light
    if ($Operation -eq 'install') {
        Check (!$shop.desktop) 'installed over an open program'
        if (!(Test-Path variable:fresh)) { Check $shop.task 'nobody would finish' }
    }
    if ($shop.stranger -eq 'working') { throw "Windows Installer: $Operation 1618" }
    if ($shop.inProgress) {
        # What Windows does with an interrupted installation is proved in the
        # lab. Here both answers must end well: it undoes it, or it refuses.
        if (!$shop.settles) { if ($Settle) { return }; throw "Windows Installer: $Operation 1603" }
        $listed = $shop.reg
        Change 'settle' { Undo-Package-Windows }
        # Windows looks for older versions before it undoes: this one is missed
        # and both end on its list (fifth run, 31 Dec 2026).
        if ($Operation -eq 'install' -and !$listed.Count) { $shop.missed = @($shop.reg | Where-Object { $_ -ne 'new' }) }
    }
    if ($Operation -eq 'previous' -and $shop.saved -in $shop.reg) { return }
    # A service that is not on Windows' list: the package would refuse it.
    if ($Operation -ne 'remove' -and $shop.svc -and !@($shop.reg | Where-Object { $_ -in 'new', 'mid' }).Count) { Change 'loose' { $shop.svc = $false; $shop.running = $false } }
    # Windows does nothing for a product that it already believes installed.
    if ($Operation -eq 'install' -and 'new' -in $shop.reg) { return }
    if ($Operation -eq 'remove' -and 'new' -notin $shop.reg) { throw 'Windows Installer: remove 1605' }
    try { Invoke-Package $Operation; $shop.reg = @(@($shop.missed) + $shop.reg | Select-Object -Unique) } catch { if ($shop.dark -or !$Settle) { throw } } finally { $shop.missed = @() }
}

# ---- machine.ps1, pretended -------------------------------------------------
function Write-SetupLog($Stage, $Failure) { $shop.log += "$Stage $(if ($Failure) { $Failure.Exception.Message })" }
function Get-KitVersion { '0.2.0' }
# By what is really there, not by what Windows has written down.
function Get-Edition {
    Light
    $versions = @{ old = $shop.version; mid = $shop.version; new = '0.2.0' }
    if ($shop.svc -and $shop.file) { return [pscustomobject]@{ Kind = 'service'; Version = $versions[$shop.file] } }
    if (!$shop.svc -and $shop.file -eq 'old') { return [pscustomobject]@{ Kind = 'legacy'; Version = $shop.version } }
    [pscustomobject]@{ Kind = $(if ($shop.svc -or $shop.file -or $shop.reg.Count) { 'broken' } else { 'absent' }); Version = '' }
}
function Get-Before {
    Light
    if ($shop.busy) { throw 'refused before any change' }
    $now = Get-Edition
    if ($now.Kind -eq 'broken') { $now.Kind = 'absent' }
    [pscustomobject]@{ Kind = $now.Kind; Version = $now.Version; File = $shop.file; Paired = $shop.paired; Running = $shop.desktop }
}
function New-SetupState($Version, $Before) { [pscustomobject]@{ Version = $Version; Before = $Before; Phase = ''; Later = $false; Since = ''; Tidy = $false } }
function Get-Stamp { 'now' }
function Save-State($State) { $copy = $State | ConvertTo-Json -Depth 5; Change 'state' { $shop.state = $copy } }
function Read-State { Light; if ($shop.state) { $shop.state | ConvertFrom-Json } }
function Save-Previous($Before) { Change 'copy' { $shop.saved = $shop.file; $shop.exeCopy = $shop.file } }
function Save-StationCopy($Before) { Change 'history-copy' { } }
function Assert-StationKept([switch]$Restored) { Light; if ($shop.fault -eq 'history') { throw 'station changed' } }
function Register-Resume([switch]$Watch) { $on = [bool]$Watch; Change 'task' { $shop.task = $true; $shop.watch = $on } }
function Unregister-Resume { Change 'untask' { $shop.task = $false; $shop.watch = $false } }
function Start-Notice($Before) { Change 'notice' { $shop.notice = 'instalando' } }
function Set-Notice($Text) { if (!$shop.dark) { $shop.notice = $Text } }
function Wait-PrintersQuiet { Light; if ($shop.fault -eq 'quiet') { throw 'Printers are busy.' } }
function Get-InstallerState { Light; if ($shop.msiexec -or $shop.stranger -eq 'working') { 'busy' } elseif ($shop.inProgress) { 'suspended' } else { 'idle' } }
$AfterCut = $false
function Set-AfterCut { $script:AfterCut = $true }
function Test-AfterCut { $script:AfterCut }
function Test-InstallerStuck { Light; $shop.stranger -eq 'working' }
function Clear-Installer([switch]$Now) { Light; if ($shop.stranger -eq 'working') { throw 'Left alone.' }; $shop.msiexec = $false }
function Stop-OldProgram($Before) { Change 'close' { $shop.desktop = $false } }
function Test-OldRunning { Light; $shop.desktop }
function Test-OldReady($Before) { Light; $shop.file -eq $Before.File -and !$shop.svc -and $shop.acl -eq 'cashier' }
function Test-NewRegistered($State) { Light; 'new' -in $shop.reg }
function Test-NewInstalled($State) { $now = Get-Edition; $now.Kind -eq 'service' -and $now.Version -eq $State.Version -and 'new' -in $shop.reg }
function Test-PreviousRegistered($Before) { Light; $Before.File -in $shop.reg }
# Ours only when it can be proved. The stranger's is never touched.
function Test-Leftover($State) { Light; $shop.inProgress -or $shop.strangerUndo }
function Test-StillRight($State) { if ($State.Phase -eq 'done') { return (Test-NewInstalled $State) }; $State.Before.Kind -ne 'legacy' -or (Test-OldReady $State.Before) }
function Remove-Rollback($State) { Light; if ($shop.inProgress -and $shop.provable) { Change 'hand-rollback' { $shop.inProgress = $false; $shop.undo = $null } } }
function Repair-OldProgram($State) {
    $Before = $State.Before
    Remove-Rollback $State
    Change 'hand-service' { $shop.svc = $false; $shop.running = $false }
    Change 'hand-file' { $shop.file = $shop.exeCopy }
    Change 'hand-owner' { $shop.acl = 'cashier' }
}
function Restore-Listing($State) { Light; if (($State.Before.File) -in $shop.reg) { return }; if ($shop.inProgress -or $shop.strangerUndo -or $shop.stranger -eq 'working' -or !$shop.windows) { throw 'pending' }; Change 'listing' { $shop.reg = @($shop.saved) + $shop.reg } }
function Remove-NewIcons { Light }
function Remove-OtherRegistration($State) { Light; if (@($shop.reg | Where-Object { $_ -ne 'new' }).Count) { Change 'other-registration' { $shop.reg = @('new') } } }
function Remove-NewRegistration { Change 'hand-registration' { $shop.reg = @($shop.reg | Where-Object { $_ -ne 'new' }) } }
function Assert-ServiceHealthy($Version, $Paired) {
    Light
    if (!(Test-NewPrints)) { throw 'unhealthy' }
    if ((Get-Edition).Version -ne $Version) { throw 'another version' }
}
function Remove-OldStart { Change 'old-start' { $shop.icons = 'new'; $shop.runCopy = $shop.runCopy -or $shop.run; $shop.run = $false } }
function Restore-OldStart { Change 'old-start-back' { $shop.icons = 'old'; if ($shop.runCopy) { $shop.run = $true } } }
function Restore-OldProgram($Before) {
    Light
    if (!$Before.Running -or $shop.desktop) { return }
    if (!$shop.signedIn) { return }
    Change 'open' { if ($shop.file -eq 'old') { $shop.desktop = $true } }
    if (!(Test-OldPrints)) { throw 'The previous program did not open.' }
}

# ---- the power comes back ---------------------------------------------------
# Windows starts the service, DAYANA signs in, and the task runs once: that is
# the first minute.
function Restart-Shop([int]$Minutes = 1) {
    $shop.dark = $false; $shop.cutAt = 0; $shop.throwAt = 0; $shop.steps = 0
    if ($shop.svc -and $shop.file) { $shop.running = $true }
    if ($shop.signedIn -and $shop.run -and $shop.file -eq 'old') { $shop.desktop = $true }
    Watch
    Step-Minutes $Minutes
}
function Step-Minutes([int]$Minutes) {
    for ($i = 0; $i -lt $Minutes -and $shop.task; $i++) { try { [void](Invoke-Resume) } catch { if ($shop.dark) { return } } }
}
# A day later Windows updates some other program. If our interrupted work was
# left behind, that installer undoes it now, with the shop open.
function Assert-Tomorrow([string]$Why) {
    $undone = $shop.inProgress
    if ($undone) { Undo-Package-Windows }
    $shop.stranger = ''; $shop.strangerUndo = $false
    # The watching task runs when that installer ends.
    if ($undone) { Step-Minutes 1 }
    [void](Assert-SomebodyPrints "$Why, and tomorrow another program is installed")
}
function Assert-SomebodyPrints([string]$Why) {
    Check (!$shop.two) "$Why`: two programs printed"
    $who = Get-Who
    if ($shop.signedIn) { Check ($who -in 'old', 'new') "$Why`: who prints? «$who» file=$($shop.file) svc=$($shop.svc) acl=$($shop.acl) desktop=$($shop.desktop) phase=$(if ($shop.state) { ($shop.state | ConvertFrom-Json).Phase }) log=$($shop.log -join ' / ')" }
    # Nobody signed in: the service, or the previous one opens at the next sign-in.
    else { Check ($who -eq 'new' -or ($shop.run -and $shop.file -eq 'old' -and $shop.acl -eq 'cashier' -and !$shop.svc)) "$Why`: nothing would open at the next sign-in, log=$($shop.log -join ' / ')" }
    $who
}

# ==== 1. The good day and the plain bad days ==================================
foreach ($version in '0.1.7', '0.1.8', '0.1.9') {
    New-Shop 'legacy' $version
    Check ((Invoke-Setup) -eq 'done')
    Check ((Assert-SomebodyPrints $version) -eq 'new' -and !$shop.run -and !$shop.task -and $shop.notice -eq 'listo' -and (Read-State).Phase -eq 'done')
    Check ((Invoke-Setup) -eq 'already')
}
New-Shop 'absent' '' $false
Check ((Invoke-Setup) -eq 'done' -and (Get-Who) -eq 'new')
New-Shop 'absent' '' $false; $shop.healthy = $false
Check ((Invoke-Setup) -eq 'returned' -and (Get-Edition).Kind -eq 'absent' -and !$shop.task)
New-Shop; $shop.busy = $true
try { Invoke-Setup; throw 'accepted' } catch { Check ($_.Exception.Message -like 'refused*') }
Check ($shop.desktop -and $shop.steps -eq 0 -and !$shop.task)
New-Shop; $shop.healthy = $false
Check ((Invoke-Setup) -eq 'returned' -and (Assert-SomebodyPrints 'unhealthy') -eq 'old' -and !$shop.task -and $shop.run -and $shop.notice -eq 'regreso')
New-Shop 'service' '0.1.99'; $shop.healthy = $false
Check ((Invoke-Setup) -eq 'returned' -and (Assert-SomebodyPrints 'earlier service') -eq 'new' -and $shop.version -eq '0.1.99' -and $shop.file -eq 'mid')

# ==== 2. If this throws, who prints? ==========================================
# Every named step fails for ever, forward and on the way back.
$faults = 'state', 'copy', 'history-copy', 'history', 'task', 'untask', 'notice', 'quiet', 'close', 'old-start', 'old-start-back', 'settle',
    'install-begin', 'install-copy', 'install-owner', 'install-start', 'install-commit',
    'remove-begin', 'remove-owner', 'remove-commit', 'previous-begin', 'previous-copy', 'previous-commit', 'hand-rollback', 'hand-service', 'hand-registration', 'listing', 'other-registration', 'loose'
foreach ($healthy in $true, $false) {
    foreach ($fault in $faults) {
        New-Shop; $shop.healthy = $healthy; $shop.fault = $fault
        try { [void](Invoke-Setup) } catch { }
        Step-Minutes 1
        [void](Assert-SomebodyPrints "$fault always fails, healthy=$healthy")
    }
}
# The disk fills up in the middle: nothing more can be written down.
foreach ($healthy in $true, $false) { foreach ($step in 'close', 'install-commit') {
    New-Shop; $shop.healthy = $healthy; $shop.fullAfter = $step
    try { [void](Invoke-Setup) } catch { }
    [void](Assert-SomebodyPrints "disk full after $step, healthy=$healthy")
} }
# One failure at each single point, whatever it is.
$single = 0
foreach ($healthy in $true, $false) {
    for ($at = 1; ; $at++) {
        New-Shop; $shop.healthy = $healthy; $shop.throwAt = $at
        try { [void](Invoke-Setup) } catch { }
        if ($shop.steps -lt $at) { break }
        $single++
        Step-Minutes 1
        [void](Assert-SomebodyPrints "one fault at $at ($($shop.trace[$at - 1])), healthy=$healthy")
    }
}

# ==== 3. One cut at every step, inside Windows Installer too ==================
$cuts = 0; $rows = @()
foreach ($healthy in $true, $false) { foreach ($settles in $true, $false) { foreach ($signedIn in $true, $false) {
    for ($at = 1; ; $at++) {
        New-Shop; $shop.healthy = $healthy; $shop.settles = $settles; $shop.cutAt = $at
        try { [void](Invoke-Setup) } catch { }
        if (!$shop.dark) { break }
        $where = $shop.trace[-1]
        $shop.signedIn = $signedIn
        Restart-Shop
        $cuts++
        $who = Assert-SomebodyPrints "cut $at ($where), healthy=$healthy settles=$settles signedIn=$signedIn"
        # Nobody signed in, and Windows was working: finish, do not wait for DAYANA.
        if ($healthy -and $settles -and !$signedIn -and $where -match '(before|after) install-') { Check ($who -eq 'new') "cut $at ($where): $who waits for a person" }
        if ($healthy -and $settles -and $signedIn) { $rows += [pscustomobject]@{ Cut = $where; Prints = $who } }
        # And it ends: no task that repeats for ever.
        Step-Minutes 3
        Check (!$shop.task) "cut $at ($where): the task never ends, log=$($shop.log -join ' / ')"
        $today = $shop.Clone()
        Assert-Tomorrow "cut $at ($where), healthy=$healthy settles=$settles signedIn=$signedIn"
        $script:shop = $today
        # What prints is also what Windows has on its list.
        if ($settles) { Check ((Get-Who) -ne 'new' -or 'new' -in $shop.reg) "cut $at ($where): a service that nobody could update" }
        # By every road the shop ends the same: on Windows' list, what prints.
        $listed = $shop.reg -join ','
        if ($signedIn) { Check ($listed -eq $(if ($shop.file -eq 'new') { 'new' } else { 'old' })) "cut $at ($where) settles=${settles}: Windows lists «$listed» and $($shop.file) prints, log=$($shop.log -join ' / ')" }
        # Nothing of the other version stays: how it starts, or its icons.
        if ($signedIn) { Check ($shop.icons -eq $shop.file -and $shop.run -eq ($shop.file -eq 'old')) "cut $at ($where) settles=${settles}: icons=$($shop.icons) logon entry=$($shop.run) and $($shop.file) prints, log=$($shop.log -join ' / ')" }
        # Running the installer again always works.
        if ($healthy -and $signedIn) {
            $shop.settles = $true
            Check ((Invoke-Setup) -in 'done', 'already') "cut $at ($where): the second run"
            Check ((Assert-SomebodyPrints "second run after $where") -eq 'new')
        }
    }
} } }

# ==== 4. The lights go out again while it recovers ============================
$double = 0
foreach ($healthy in $true, $false) { foreach ($settles in $true, $false) {
    for ($first = 1; ; $first += 3) {
        New-Shop; $shop.healthy = $healthy; $shop.settles = $settles; $shop.cutAt = $first
        try { [void](Invoke-Setup) } catch { }
        if (!$shop.dark) { break }
        $disk1 = $shop.Clone()
        for ($second = 1; ; $second++) {
            $script:shop = $disk1.Clone(); $shop.log = @(); $shop.trace = @()
            $shop.dark = $false; $shop.steps = 0; $shop.cutAt = $second
            if ($shop.svc -and $shop.file) { $shop.running = $true }
            if ($shop.run -and $shop.file -eq 'old') { $shop.desktop = $true }
            Step-Minutes 1
            if (!$shop.dark) { break }
            Restart-Shop
            $double++
            if ($settles) { Check ((Get-Who) -ne 'new' -or 'new' -in $shop.reg) "cut $first and again $second`: a service that nobody could update" }
            [void](Assert-SomebodyPrints "cut $first and again $second ($($shop.trace[-1])), healthy=$healthy settles=$settles")
        }
    }
} }

# ==== 5. Other programs are installed on the same computer ====================
# A stranger working at that moment, its interrupted work, ours and its own
# together, and ours when nothing proves whose it is.
$strangers = 0
foreach ($scene in 'working', 'leftover', 'both', 'unproved') {
    foreach ($healthy in $true, $false) { foreach ($signedIn in $true, $false) {
        for ($at = 1; ; $at++) {
            New-Shop; $shop.healthy = $healthy; $shop.cutAt = $at
            try { [void](Invoke-Setup) } catch { }
            if (!$shop.dark) { break }
            $where = $shop.trace[-1]
            $shop.signedIn = $signedIn
            $shop.provable = $scene -ne 'unproved'
            if ($scene -in 'working', 'both') { $shop.stranger = 'working' }
            if ($scene -in 'leftover', 'both') { $shop.strangerUndo = $true }
            $why = "$scene, cut $at ($where), healthy=$healthy signedIn=$signedIn"
            Restart-Shop
            $strangers++
            [void](Assert-SomebodyPrints $why)
            Check (($shop.stranger -eq 'working') -eq ($scene -in 'working', 'both')) "$why`: the stranger's installer was stopped"
            Check ($shop.strangerUndo -eq ($scene -in 'leftover', 'both')) "$why`: the stranger's undo was deleted"
            Step-Minutes 3
            # Somebody has to be there on the day on which it is undone.
            if ($shop.inProgress) { Check ($shop.task) "$why`: something is pending and nobody watches" }
            Assert-Tomorrow $why
            Step-Minutes 3
            Check (!$shop.task) "$why`: it never ends, log=$($shop.log -join ' / ')"
        }
    } }
}

# ==== 6. Weeks later somebody asks for the previous version ===================
foreach ($signedIn in $true, $false) {
    New-Shop; [void](Invoke-Setup); $shop.signedIn = $signedIn
    Check ((Invoke-GoBack) -eq 'returned' -and $shop.run -and !$shop.task -and $shop.file -eq 'old')
    [void](Assert-SomebodyPrints "go back signedIn=$signedIn")
    if ($signedIn) { try { Invoke-GoBack; throw 'twice' } catch { Check ($_.Exception.Message -like 'No hay una*') $_.Exception.Message } }
}
New-Shop; [void](Invoke-Setup); $shop.fault = 'quiet'
try { Invoke-GoBack; throw 'accepted' } catch { Check ($_.Exception.Message -eq 'Printers are busy.') }
Check ((Assert-SomebodyPrints 'go back while printing') -eq 'new' -and (Read-State).Phase -eq 'done')
# Windows Installer refuses everything: by hand, and later the installer works again.
New-Shop; [void](Invoke-Setup); $shop.fault = 'remove-begin'; $shop.windows = $false
Check ((Invoke-GoBack) -eq 'returned' -and (Assert-SomebodyPrints 'go back by hand') -eq 'old')
$shop.fault = ''; $shop.windows = $true
Check ((Invoke-Setup) -eq 'done' -and (Assert-SomebodyPrints 'again after by hand') -eq 'new')
$back = 0
foreach ($settles in $true, $false) {
    for ($at = 1; ; $at++) {
        New-Shop; [void](Invoke-Setup); $shop.settles = $settles; $shop.steps = 0; $shop.trace = @(); $shop.cutAt = $at
        try { [void](Invoke-GoBack) } catch { }
        if (!$shop.dark) { break }
        Restart-Shop
        $back++
        [void](Assert-SomebodyPrints "go back, cut $at ($($shop.trace[-1])), settles=$settles")
        Assert-Tomorrow "go back, cut $at ($($shop.trace[-1])), settles=$settles"
    }
}
if ($Table) { $rows | Format-Table -AutoSize | Out-String | Write-Host }
Write-Host "Setup flow passed; $cuts power cuts, $double double cuts, $back cuts going back, $strangers cuts next to another installer, $single single faults, $($faults.Count) steps that always fail"
