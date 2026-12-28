# Run only against a restricted preflight session. Evaluate the outgoing
# product's linked condition without executing an installer action.
function Assert-LinkedRollback($session) {
    $sequence = $session.ReadSequence()
    $previous = 0
    foreach ($action in 'InstallInitialize','RemoveExistingProducts','RestartPreviousService','StopServices','DeleteServices') {
        if ($sequence[$action] -le $previous) { throw "Invalid rollback sequence for $action" }
        $previous = $sequence[$action]
    }

    $condition = $session.ReadRollbackCondition()
    $owner = $session.ReadProductCode()
    $upgrade = '{752438E2-B798-4054-9D78-A16DAF65CC9F2}'
    $account = 'NT SERVICE\GourmelyPrint'
    $image = '"C:\Program Files\GourmelyPrint Bridge\print-bridge.exe" --service'
    $session.SetProperty('ExpectedImage', $image)
    $session.SetProperty('ExpandableImage', '#%' + $image)
    function Check-Restart($label, $installed, $upgrading, $remove, $product, $user, $command, $expected) {
        $session.SetProperty('Installed', $installed)
        $session.SetProperty('UPGRADINGPRODUCTCODE', $upgrading)
        $session.SetProperty('REMOVE', $remove)
        $session.SetProperty('SERVICEPRODUCT', $product)
        $session.SetProperty('SERVICEACCOUNT', $user)
        $session.SetProperty('EXISTINGSERVICE', $command)
        if ($session.EvaluateCondition($condition) -ne $expected) { throw "Unexpected rollback guard: $label" }
    }
    Check-Restart outgoing 1 $upgrade ALL $owner $account $image 1
    Check-Restart expandable 1 $upgrade ALL $owner $account ('#%' + $image) 1
    Check-Restart incoming '' $upgrade ALL $owner $account $image 0
    Check-Restart uninstall 1 '' ALL $owner $account $image 0
    Check-Restart maintenance 1 $upgrade '' $owner $account $image 0
    Check-Restart unmarked 1 $upgrade ALL '' $account $image 0
    Check-Restart other-product 1 $upgrade ALL $upgrade $account $image 0
    Check-Restart other-account 1 $upgrade ALL $owner 'LocalSystem' $image 0
    Check-Restart other-image 1 $upgrade ALL $owner $account '"C:\Other\print-bridge.exe" --service' 0
}

# Logs are private. Never send a line, property value or exception containing one to CI.
function Read-LabLog([string]$Path, [int]$Attempts = 40) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    for ($i = 1; $i -le $Attempts; $i++) {
        try {
            $stream = [IO.File]::Open($Path, 'Open', 'Read', 'None')
            try {
                if ($stream.Length -gt 0) {
                    $bytes = [byte[]]::new($stream.Length)
                    $stream.ReadExactly($bytes, 0, $bytes.Length)
                    break
                }
            } finally { $stream.Dispose() }
        } catch [IO.IOException] { }
        Start-Sleep -Milliseconds 50
    }
    if ($i -gt $Attempts) { throw "MSI log unavailable, locked or empty after $Attempts attempts" }
    $encoding = [Text.UTF8Encoding]::new($false, $true)
    if ($bytes.Length -ge 4) {
        if (($bytes[0] -eq 255 -and $bytes[1] -eq 254) -or ($bytes[1] -eq 0 -and $bytes[3] -eq 0)) {
            $encoding = [Text.Encoding]::Unicode
        } elseif (($bytes[0] -eq 254 -and $bytes[1] -eq 255) -or ($bytes[0] -eq 0 -and $bytes[2] -eq 0)) {
            $encoding = [Text.Encoding]::BigEndianUnicode
        }
    }
    try { $text = $encoding.GetString($bytes) }
    catch [Text.DecoderFallbackException] {
        $encoding = [Text.Encoding]::GetEncoding(1252)
        $text = $encoding.GetString($bytes)
    }
    Write-Host "MSI log exclusive read: attempt=$i ms=$($timer.ElapsedMilliseconds) bytes=$($bytes.Length) encoding=$($encoding.WebName)"
    return $text.TrimStart([char]0xfeff)
}

# The localized labels vary. Require the complete timestamped action record,
# exact case-sensitive action identifier, and the numeric MSI return value.
function Get-LabResults([string]$Log) {
    $pattern = '(?m)^(?<prefix>[\p{L}\p{M} .''-]{1,64})[\t ]+\d{1,2}:\d{2}:\d{2}(?:[.,]\d+)?[\t ]*:[\t ]*(?<action>[A-Za-z_][A-Za-z0-9_.]{0,71})\.[\t ]+(?<label>[\p{L}\p{M} ''-]{1,80})[: ]*[\t ]+(?<code>[0-9])\.?[\t ]*\r?$'
    [regex]::Matches($Log, $pattern)
}

function Get-LabDiagnostics([string]$Log) {
    $known = 'BlockBusy CheckServiceIdle WixCloseApplications FindRelatedProducts AppSearch LaunchConditions CostInitialize FileCost CostFinalize ValidateProductID InstallValidate InstallInitialize RemoveExistingProducts InstallFiles InstallServices StartServices RestartPreviousService StopServices DeleteServices RemoveFiles UndoTransfer Transfer Provision UndoRestore Restore RegisterProduct PublishProduct InstallFinalize ExecuteAction INSTALL'
    $failed = @(Get-LabResults $Log | Where-Object { $_.Groups['code'].Value -eq '3' } | Select-Object -Last 8 | ForEach-Object {
        $name = $_.Groups['action'].Value
        if ($name -cin $known.Split(' ')) { $name } else { 'other' }
    })
    $numbers = @([regex]::Matches($Log, '(?im)(?:^|:\s*)(?:(?:Note|Nota):\s*1:|Error|Info|Mensaje)\s+(\d{3,5})\b') |
        ForEach-Object { $_.Groups[1].Value } | Select-Object -Last 12)
    $props = foreach ($key in @('WIX_UPGRADE_DETECTED','LegacyBusy','EXISTINGSERVICE')) {
        $state = 'absent'
        $rows = [regex]::Matches($Log, "(?m)^[^\r\n:]{1,40}:\s*$key[ \t]*=[ \t]*([^\r\n]*)")
        if ($rows.Count) {
            $value = $rows[-1].Groups[1].Value.Trim()
            $state = if (!$value) { 'empty' } elseif ($key -ceq 'LegacyBusy' -and $value -cmatch '^[0-9]{1,3}$') { $value } else { 'set' }
        } elseif ($Log -cmatch "\b$key\b") { $state = 'mentioned' }
        "$key=$state"
    }
    $seen = $Log -cmatch '\bBlockBusy\b'
    $message = $Log.Contains('Cierra GourmelyPrint Bridge antes de instalar el servicio.')
    $english = $Log.Contains('BlockBusy. Return value 3.')
    return "failed=[$($failed -join ',')] messages=[$($numbers -join ',')] $props BlockBusySeen=$seen busyMessage=$message englishMatch=$english"
}

# A generic 1603, or a failure in a different action, is never enough.
function Assert-Transaction($Code, $ExpectBusy, $Log) {
    if ($ExpectBusy) {
        $proven = $false
        $completed = $null
        foreach ($record in Get-LabResults $Log) {
            $fields = $record.Groups
            $format = $fields['prefix'].Value.Trim() + '|' + $fields['label'].Value.Trim()
            if ($fields['action'].Value -ceq 'WixCloseApplications' -and $fields['code'].Value -eq '1') {
                $completed = $format
            }
            if ($fields['code'].Value -ne '3') { continue }
            # A localized completion must have the same labels as the
            # preceding successful detector, not just a trailing number.
            $proven = $fields['action'].Value -ceq 'BlockBusy' -and
                ($format -ceq 'Action ended|Return value' -or ($completed -and $completed -ceq $format))
            break
        }
        if ($Code -ne 1603 -or !$proven) {
            throw "Expected BlockBusy refusal, got MSI status $Code"
        }
    } elseif ($Code -ne 0) {
        throw "MSI failed or requested reboot: $Code"
    }
}

function Get-LabFileVersion([string]$Path) {
    $v = [Diagnostics.FileVersionInfo]::GetVersionInfo($Path)
    return "$($v.FileMajorPart).$($v.FileMinorPart).$($v.FileBuildPart).$($v.FilePrivatePart)"
}

function Resolve-LabWix([string]$ToolsRoot) {
    $found = @(Get-ChildItem -LiteralPath $ToolsRoot -Recurse -File -Filter candle.exe -ErrorAction Stop)
    Write-Host "WiX search: $ToolsRoot; compiler count=$($found.Count)"
    foreach ($match in $found) { Write-Host "Compiler path: $($match.FullName)" }
    if ($found.Count -ne 1) { throw "Expected one WiX compiler in the Tauri cache, found $($found.Count)" }
    $directory = $found[0].DirectoryName
    foreach ($file in @('light.exe', 'WixUtilExtension.dll')) {
        if (!(Test-Path -LiteralPath (Join-Path $directory $file) -PathType Leaf)) {
            throw "Incomplete WiX cache: missing $file"
        }
    }
    $candle = Get-LabFileVersion (Join-Path $directory 'candle.exe')
    $light = Get-LabFileVersion (Join-Path $directory 'light.exe')
    Write-Host "File versions: candle.exe=$candle light.exe=$light; expected=3.14.8722.0"
    if ($candle -cne '3.14.8722.0' -or $light -cne '3.14.8722.0') {
        throw 'Unexpected WiX file version'
    }
    return $directory
}
