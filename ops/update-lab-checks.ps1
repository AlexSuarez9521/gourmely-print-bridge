# Mirrors the hosted-only boundary in lab-handover.ps1, but the exact branch
# is different. Do not weaken the executable-only rehearsal's guard.
function Assert-UpdateRunner($Runner, [bool]$Windows) {
    if (!$Windows -or $PSVersionTable.PSVersion.Major -lt 7 -or
        $Runner['GITHUB_ACTIONS'] -cne 'true' -or $Runner['LAB_ENVIRONMENT'] -cne 'github-hosted' -or
        $Runner['GITHUB_REPOSITORY'] -cne 'AlexSuarez9521/gourmely-print-bridge' -or
        $Runner['GITHUB_REF'] -cne 'refs/heads/lab/m649-updater-020' -or
        $Runner['GITHUB_EVENT_NAME'] -cne 'push' -or $Runner['RUNNER_OS'] -cne 'Windows') {
        throw 'Disposable hosted updater runner required'
    }
}

# Process only. Passing PowerShell null to the .NET string overload can
# leave an empty option present; the CLI then rejects a separate key file.
function Clear-LabSignerEnvironment {
    foreach ($name in 'TAURI_SIGNING_PRIVATE_KEY','TAURI_SIGNING_PRIVATE_KEY_PATH','TAURI_SIGNING_PRIVATE_KEY_PASSWORD','GOURMELY_LAB_FAIL') {
        if (Test-Path -LiteralPath "Env:$name") { Remove-Item -LiteralPath "Env:$name" -ErrorAction Stop }
        if (Test-Path -LiteralPath "Env:$name") { throw 'Could not isolate disposable signer' }
    }
}

function Assert-UpdateRecord($Record, $Sequence, $Digest, $Version, $Blocked) {
    if ($Record.feed -isnot [array] -or $Record.feed.Count -ne 2 -or
        $Record.feed[0] -isnot [long] -or $Record.feed[0] -ne $Sequence -or
        $Record.feed[1] -cne $Digest -or $Record.blocked_through -cne $Blocked) {
        throw "Unexpected feed or trial floor at sequence $Sequence"
    }
    if ($Version -ceq '0.2.0') {
        if ($null -ne $Record.active) { throw 'Bootstrap is not active' }
    } elseif ($Record.active.version -cne $Version -or $Record.active.alternate -isnot [bool] -or $Record.active.alternate) {
        throw 'Expected the verified first slot'
    }
}

function Assert-Engine($Worker, $Expected, $Service, $Supervisor) {
    if ($Worker -le 0 -or $Service -le 0 -or $Worker -eq $Service -or
        $Worker -ne $Expected -or $Service -ne $Supervisor) {
        throw 'Engine or supervisor changed unexpectedly'
    }
}
