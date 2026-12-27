$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../ops/lab-handover.ps1"

$runner = @{
    GITHUB_ACTIONS = 'true'; LAB_ENVIRONMENT = 'github-hosted'; RUNNER_OS = 'Windows'
    GITHUB_REPOSITORY = 'AlexSuarez9521/gourmely-print-bridge'; GITHUB_EVENT_NAME = 'push'
    GITHUB_REF = 'refs/heads/feat/m649-service-020'
}
Assert-LabRunner $runner $true
foreach ($key in $runner.Keys + @('platform')) {
    $bad = $runner.Clone()
    $bad[$key] = 'unexpected'
    try { Assert-LabRunner $bad ($key -ne 'platform'); throw "Accepted $key" }
    catch { if ($_.Exception.Message -ne 'Disposable hosted Windows runner required') { throw } }
}

function Exercise($failAt, $expected, $message) {
    $events = [Collections.Generic.List[string]]::new()
    function Record($event) {
        $events.Add($event)
        if ($failAt -eq $event) { throw "Failed $event" }
    }
    $actual = ''
    try {
        Invoke-LabHandover -Park { Record park } -Activate { Record activate } -Exercise { Record exercise } `
            -Inject { Record inject } -Healthy { Record check; $failAt -eq 'stillAlive' } `
            -Retire { Record retire } -Restore { Record restore }
    } catch { $actual = $_.Exception.Message }
    if (($events -join ',') -cne $expected -or $actual -cne $message) {
        throw "At '$failAt': $events / $actual"
    }
}
$full = 'park,activate,exercise,inject,check,retire,restore'
Exercise '' $full ''
Exercise 'park' 'park' 'Failed park'
Exercise 'activate' 'park,activate,retire,restore' 'Failed activate'
Exercise 'exercise' 'park,activate,exercise,retire,restore' 'Failed exercise'
Exercise 'stillAlive' $full 'Fault did not break health'
Exercise 'retire' 'park,activate,exercise,inject,check,retire' 'Failed retire'
Exercise 'restore' $full 'Failed restore'
Write-Host 'handover probes passed'

# A refusal before shutdown must not trigger a second legacy instance; a
# failure after shutdown must pass retirement checks and restore it.
$events = [Collections.Generic.List[string]]::new()
try {
    Invoke-LabHandover -Park { param($released)
        $events.Add('stopped')
        if ($null -ne $released) { $released.Value = $true }
        throw 'Move failed'
    } -Activate { throw 'must not activate' } -Exercise {} -Inject {} -Healthy {} `
      -Retire { $events.Add('checked') } -Restore { $events.Add('restored') }
} catch { if ($_.Exception.Message -ne 'Move failed') { throw } }
if (($events -join ',') -cne 'stopped,checked,restored') { throw "No recovery after stop: $events" }
