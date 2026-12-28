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
# Exercise only the signer and feed builders, never the Windows machine boundary.
# Extract the functions from the hosted file so this probe cannot drift to a copy.
$tree = [Management.Automation.Language.Parser]::ParseFile(
    (Resolve-Path 'ops/update-lab.ps1').Path, [ref]$null, [ref]$issues)
foreach ($fn in 'Signer','Write-LabSignature','Prepare-Feed') {
    $definition = $tree.Find({param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $fn
    }, $false)
    if ($definition) { . ([scriptblock]::Create($definition.Extent.Text)) }
}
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
