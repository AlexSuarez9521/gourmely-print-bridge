# No Windows side effects here: the lab and the portable probes share these transitions.
function Assert-LabRunner($Runner, [bool]$Windows) {
    if (!$Windows -or $PSVersionTable.PSVersion.Major -lt 7 -or
        $Runner['GITHUB_ACTIONS'] -cne 'true' -or $Runner['LAB_ENVIRONMENT'] -cne 'github-hosted' -or
        $Runner['GITHUB_REPOSITORY'] -cne 'AlexSuarez9521/gourmely-print-bridge' -or
        $Runner['GITHUB_REF'] -cnotin @('refs/heads/feat/m649-service-020', 'refs/heads/lab/m649-combined', 'refs/heads/lab/m649-scripts', 'refs/heads/main') -or
        $Runner['GITHUB_EVENT_NAME'] -cne 'push' -or $Runner['RUNNER_OS'] -cne 'Windows') {
        throw 'Disposable hosted Windows runner required'
    }
}

function Invoke-LabHandover($Park, $Activate, $Exercise, $Inject, $Healthy, $Retire, $Restore) {
    $released = $false
    $faultObserved = $false
    try {
        & $Park ([ref]$released)
        $released = $true
        & $Activate
        & $Exercise
        & $Inject
        $health = & $Healthy
        if ($health -isnot [bool] -or $health) { throw 'Fault did not break health' }
        $faultObserved = $true
        throw 'Candidate no longer answering'
    } catch {
        if (!$released) { throw }
        $timer = [Diagnostics.Stopwatch]::StartNew()
        # Never put the old executable back until shutdown and ACL restoration succeed.
        & $Retire
        & $Restore
        Write-Host "Rollback to healthy 0.1.9 took $($timer.ElapsedMilliseconds) ms"
        if (!$faultObserved) { throw }
    }
}
