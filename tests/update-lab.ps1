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
    GITHUB_REF = 'refs/heads/lab/m649-combined'; GITHUB_EVENT_NAME = 'push'
    GITHUB_REPOSITORY = 'AlexSuarez9521/gourmely-print-bridge'
}
Assert-UpdateRunner $hosted $true
$split = $hosted.Clone()
$split.GITHUB_REF = 'refs/heads/lab/m649-updater-020'
Reject { Assert-UpdateRunner $split $true }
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
# Exercise only the signer and feed builders, never the Windows machine boundary.
# Extract the functions from the hosted file so this probe cannot drift to a copy.
$tree = [Management.Automation.Language.Parser]::ParseFile(
    (Resolve-Path 'ops/update-lab.ps1').Path, [ref]$null, [ref]$issues)
foreach ($fn in 'Signer','Write-LabSignature','Prepare-Feed','Get-LabProgress','Get-LabStages') {
    $definition = $tree.Find({param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $fn
    }, $false)
    if ($definition) { . ([scriptblock]::Create($definition.Extent.Text)) }
}
function Test-LabDiagnostics {
    # Only fixed stages and bounded numeric codes may reach the hosted log.
    $leak = 'do-not-log-this-fixture'
    $event = [pscustomobject]@{ProviderName='GourmelyUpdaterLab';Id=6491;Task=5;Message=$leak}
    if ((Format-LabStage $event) -cne 'registry-open:5') { throw 'Missing service error' }
    $event.ProviderName = $leak
    if (Format-LabStage $event) { throw 'Unexpected provider accepted' }
    $event.ProviderName = 'GourmelyUpdaterLab'
    $event.Id = 142
    if (Format-LabStage $event) { throw 'Unexpected event accepted' }
    $event.Id = 6490
    $event.Task = $leak
    if (Format-LabStage $event) { throw 'Unexpected category accepted' }

    $probe = @{ record=$null; worker=0; listening=$false; fail=$false }
    function Read-Record { if ($probe.fail) { throw $leak }; $probe.record }
    function Get-HealthyEngine { if ($probe.fail) { throw $leak }; $probe.worker }
    function Get-NetTCPConnection {
        if ($probe.fail) { throw $leak }
        if ($probe.listening) { [pscustomobject]@{ LocalPort=8181; LocalAddress='127.0.0.1' } }
    }
    function Service { if ($probe.fail) { throw $leak }; [pscustomobject]@{State='Running'; ProcessId=18} }
    function Get-WinEvent {
        if ($probe.fail) { throw $leak }
        [pscustomobject]@{ProviderName='GourmelyUpdaterLab';Id=6501;Task=5;Message=$leak}
        [pscustomobject]@{ProviderName='GourmelyUpdaterLab';Id=6501;Task=5;Message=$leak}
        [pscustomobject]@{ProviderName='GourmelyUpdaterLab';Id=6513;Task=32;Message=$leak}
        [pscustomobject]@{ProviderName=$leak;Id=6490;Task=0;Message=$leak}
        [pscustomobject]@{ProviderName='GourmelyUpdaterLab';Id=6490;Task=$null;Message=$leak}
    }
    $traceStart = Get-Date
    $supervisor = 18
    $digests = @{1='HASH'}
    function Expect-Diagnostic($expected) {
        $observed = Get-LabProgress '0.2.0' 1
        if ($observed -cne $expected) { throw 'Timeout evidence was incorrect' }
    }
    Expect-Diagnostic 'supervisor=True listener=False health=False record=False heartbeat=False floor=False'
    $probe.record = '{"last_alive":1,"feed":null,"active":null}' | ConvertFrom-Json
    $probe.worker = 23
    $probe.listening = $true
    Expect-Diagnostic 'supervisor=True listener=True health=True record=True heartbeat=True floor=False'
    $probe.record.feed = @(1L,$leak)
    Expect-Diagnostic 'supervisor=True listener=True health=True record=True heartbeat=True floor=False'
    $probe.record.feed = @(1L,'HASH')
    Expect-Diagnostic 'supervisor=True listener=True health=True record=True heartbeat=True floor=True'
    if ((Get-LabStages) -cne 'heartbeat-write:5,replace:32,supervisor-start:0') { throw 'Event selection failed' }
    $probe.fail = $true
    Expect-Diagnostic 'supervisor=unknown listener=unknown health=unknown record=unknown heartbeat=unknown floor=unknown'
    if ((Get-LabStages) -cne 'unavailable') { throw 'Unexpected event error disclosure' }
}
Test-LabDiagnostics
$names = @('TAURI_SIGNING_PRIVATE_KEY','TAURI_SIGNING_PRIVATE_KEY_PATH','TAURI_SIGNING_PRIVATE_KEY_PASSWORD','GOURMELY_LAB_FAIL')
foreach ($name in $names) { Set-Item -LiteralPath "Env:$name" -Value 'synthetic' }
Clear-LabSignerEnvironment
foreach ($name in $names) {
    if (Test-Path -LiteralPath "Env:$name") { throw 'Inherited variable still present' }
}
$cli = (Resolve-Path 'node_modules/@tauri-apps/cli/tauri.js').Path
$work = Join-Path ([IO.Path]::GetTempPath()) "signing test $([guid]::NewGuid())"
$feed = Join-Path $work 'feed'
$station = [guid]::NewGuid().ToString()
$script:digests = @{}
$PSNativeCommandUseErrorActionPreference = $true
New-Item -ItemType Directory -Path $work | Out-Null
try {
    New-Item -ItemType Directory -Path $feed | Out-Null
    foreach ($name in 'trusted','foreign') { Signer generate --ci '--password=' -w "$work/$name.key" }
    'synthetic image' | Set-Content "$work/0.2.1.exe" -Encoding utf8NoBOM
    $n = 0
    foreach ($mode in 'Legacy','Windows','Standard') {
        $PSNativeCommandArgumentPassing = $mode
        $n++
        Prepare-Feed $n $null
        if (!(Get-Item "$feed/service.json.sig").Length) { throw "Missing stop signature: $mode" }
        $n++
        Prepare-Feed $n '0.2.1' -WrongImage
        $candidate = Get-Content "$feed/service.json" -Raw | ConvertFrom-Json
        if (!$candidate.signature -or $candidate.sequence -ne $n -or
            $candidate.signature -cne (Get-Content "$work/0.2.1.exe.sig" -Raw).Trim()) { throw "Wrong image: $mode" }
    }
    $diagnostic = ''
    try { Signer sign -f "$work/missing.key" '--password=' "$work/1.json" }
    catch { $diagnostic = $_.Exception.Message }
    if ($diagnostic -cne 'Disposable signer failed') { throw 'Unexpected signer diagnostic' }
} finally {
    [IO.Directory]::Delete($work, $true)
}
Write-Host 'Update lab probes passed'
