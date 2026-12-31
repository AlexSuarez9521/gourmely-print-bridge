# The program's own version and the three that follow it.
$v0 = (Get-Content "$PSScriptRoot/../src-tauri/tauri.conf.json" -Raw | ConvertFrom-Json).version
$major, $minor, $patch = $v0.Split('.')
$v1, $v2, $v3 = 1..3 | ForEach-Object { "$major.$minor.$([int]$patch + $_)" }
# Only the combined lab push. Never run on the former updater-only branch.
function Assert-UpdateRunner($Runner, [bool]$Windows) {
    if (!$Windows -or $PSVersionTable.PSVersion.Major -lt 7 -or
        $Runner['GITHUB_ACTIONS'] -cne 'true' -or $Runner['LAB_ENVIRONMENT'] -cne 'github-hosted' -or
        $Runner['GITHUB_REPOSITORY'] -cne 'AlexSuarez9521/gourmely-print-bridge' -or
        $Runner['GITHUB_REF'] -cnotin @('refs/heads/lab/m649-combined', 'refs/heads/lab/m649-scripts', 'refs/heads/main') -or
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

# Classic event IDs and numeric categories only. Never print event text,
# native exception messages or any string from the station's update record.
function Format-LabStage($Event) {
    $names = @{
        6490='supervisor-start'
        6491='registry-open'
        6492='machine-folder'
        6493='directory-pin'
        6494='registry-read'
        6495='directory-check'
        6496='public-key'
        6497='store-open'
        6498='baseline-fallback'
        6499='poll-start'
        6500='station-lookup'
        6501='heartbeat-write'
        6502='poll-runtime'
        6503='offer-read'
        6504='manifest-rejected'
        6505='floor-write'
        6506='image-rejected'
        6507='engine-switch'
        6508='station-read'
        6509='station-acl'
        6510='create-temp'
        6511='write-temp'
        6512='flush-temp'
        6513='replace'
        6514='replay-rejected'
        6515='manifest-signature'
        6516='image-signature'
    }
    if ($Event.ProviderName -cne 'GourmelyUpdaterLab' -or !$names.ContainsKey($Event.Id)) { return }
    if ($null -eq $Event.Task) { return "$($names[$Event.Id]):0" }
    if ($Event.Task -isnot [int] -and $Event.Task -isnot [uint16]) { return }
    if ($Event.Task -lt 0 -or $Event.Task -gt 65535) { return }
    return "$($names[$Event.Id]):$($Event.Task)"
}

function Assert-UpdateRecord($Record, $Sequence, $Digest, $Version, $Blocked) {
    if ($Record.feed -isnot [array] -or $Record.feed.Count -ne 2 -or
        $Record.feed[0] -isnot [long] -or $Record.feed[0] -ne $Sequence -or
        $Record.feed[1] -cne $Digest -or $Record.blocked_through -cne $Blocked) {
        throw "Unexpected feed or trial floor at sequence $Sequence"
    }
    if ($Version -ceq $v0) {
        if ($null -ne $Record.active) { throw 'Bootstrap is not active' }
    } elseif ($Record.active.version -cne $Version -or $Record.active.alternate -isnot [bool] -or
        $Record.active.alternate -ne ($Version -ceq $v3)) {
        throw 'Unexpected verified engine slot'
    }
}

function Assert-Engine($Worker, $Expected, $Service, $Supervisor) {
    if ($Worker -le 0 -or $Service -le 0 -or $Worker -eq $Service -or
        $Worker -ne $Expected -or $Service -ne $Supervisor) {
        throw 'Engine or supervisor changed unexpectedly'
    }
}

# Filter on provider and record number, not rendered event text or locale.
function Get-QueueNotices($Events, $Cursor) {
    $Events | Where-Object {
        $_.ProviderName -ceq 'GourmelyPrint' -and $_.RecordId -gt $Cursor -and $_.Id -in @(6520,6521)
    } | Sort-Object RecordId
}

function Assert-QueueHistory($Events, $Cursor, [datetime]$Started) {
    $rows = @(Get-QueueNotices $Events $Cursor)
    if ($rows.Count -ne 2 -or $rows[0].Id -ne 6520 -or $rows[1].Id -ne 6521 -or
        $rows[0].RecordId -ge $rows[1].RecordId -or $null -eq $rows[1].TimeCreated -or
        $rows[1].TimeCreated.ToUniversalTime() -gt $Started.ToUniversalTime()) {
        throw 'Expected one postponement and one warning before the next worker started'
    }
}
