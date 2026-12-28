$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
function Reject($code) {
    try { & $code } catch { return }
    throw "Unexpected acceptance at line $($MyInvocation.ScriptLineNumber)"
}
foreach ($path in 'ops/update-lab.ps1', 'ops/update-lab-checks.ps1') {
    $issues = $null
    [void][Management.Automation.Language.Parser]::ParseFile((Resolve-Path $path).Path, [ref]$null, [ref]$issues)
    if ($issues.Count) { throw "$path contains parser errors" }
}
. ./ops/update-lab-checks.ps1
$hosted = @{
    GITHUB_ACTIONS = 'true'; LAB_ENVIRONMENT = 'github-hosted'; RUNNER_OS = 'Windows'
    GITHUB_REF = 'refs/heads/lab/m649-updater-020'; GITHUB_EVENT_NAME = 'push'
    GITHUB_REPOSITORY = 'AlexSuarez9521/gourmely-print-bridge'
}
Assert-UpdateRunner $hosted $true
Reject { Assert-UpdateRunner $hosted $false }
foreach ($field in $hosted.Keys) {
    $bad = $hosted.Clone()
    $bad[$field] = 'other'
    Reject { Assert-UpdateRunner $bad $true }
    $bad.Remove($field)
    Reject { Assert-UpdateRunner $bad $true }
}
$sample = '{"feed":[7,"HASH"],"blocked_through":"0.2.2","active":{"version":"0.2.1","alternate":false}}'
Assert-UpdateRecord ($sample | ConvertFrom-Json) 7 'HASH' '0.2.1' '0.2.2'
foreach ($bad in @($sample.Replace('HASH','OTHER'), $sample.Replace('[7','[6'), $sample.Replace('0.2.2','0.2.1'),
                   $sample.Replace('0.2.1','0.2.2'), $sample.Replace('false','true'), '{}')) {
    Reject { Assert-UpdateRecord ($bad | ConvertFrom-Json) 7 'HASH' '0.2.1' '0.2.2' }
}
$initial = '{"feed":[1,"STOP"],"blocked_through":null,"active":null}' | ConvertFrom-Json
Assert-UpdateRecord $initial 1 'STOP' '0.2.0' $null
Reject { Assert-UpdateRecord $initial 1 'STOP' '0.2.1' $null }
Assert-Engine 93 93 81 81
Reject { Assert-Engine 94 93 81 81 }
Reject { Assert-Engine 93 93 82 81 }
Reject { Assert-Engine 81 81 81 81 }
Write-Host 'Update lab probes passed'
