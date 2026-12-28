# Functions only. lab.ps1 owns the hosted-runner boundary and the single
# controlled service. Do not start or stop any printer or submit a document.
function Assert-LateFailure($Code, [string]$Log) {
    $removed = @(Get-LabResults $Log | Where-Object {
        $_.Groups['action'].Value -ceq 'RemoveExistingProducts' -and $_.Groups['code'].Value -eq '1'
    })
    $fault = [regex]::Match($Log, '(?m)^CustomAction WixFailWhenDeferred returned actual error code 1603\b')
    if ($Code -ne 1603 -or $removed.Count -ne 1 -or !$fault.Success -or $fault.Index -le $removed[0].Index) {
        throw "Late failure not proved: status=$Code removal=$($removed.Count) injector=$($fault.Success)"
    }
}

function Assert-UpgradeSnapshot($Before, $After) {
    foreach ($key in 'image','settings','acl','principal','fresh','files','updateId','updateAcl','updateFiles') {
        if ($Before[$key] -cne $After[$key]) { throw "Upgrade changed $key" }
    }
}

function Get-ServiceProduct {
    $key = Get-Item 'HKLM:\SOFTWARE\GourmelyPrint\Installer'
    $id = $key.GetValue('ServiceProduct')
    if ($id -notmatch '^\{[0-9A-Fa-f-]{36}\}$' -or
        !(Test-Path -LiteralPath "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\$id")) {
        throw 'Missing service package registration'
    }
    return $id
}

function Stop-ProbeService {
    $svc = Service
    if ($svc.StartName -ne $account -or $svc.PathName -ne ('"' + $exe + '" --service')) {
        throw 'Not the disposable test service'
    }
    if ($svc.State -ne 'Stopped') { Stop-Service -Name 'GourmelyPrint' -ErrorAction Stop }
    if ((Service).State -ne 'Stopped' -or (Get-Process print-bridge,engine-a,engine-b -ErrorAction SilentlyContinue)) {
        throw 'Expected one stopped engine and no open viewer'
    }
}

function Get-UpgradeSnapshot {
    $files = foreach ($name in 'local-print-intents.jsonl','print-jobs.jsonl') {
        $path = Join-Path $data $name
        if (Test-Path -LiteralPath $path) {
            $name + ':' + (Get-FileHash -LiteralPath $path).Hash + ':' + (Get-Acl -LiteralPath $path).Sddl
        }
    }
    $updateId = (Get-Item $checkpoint).GetValue('UpdateDirectory')
    if (!$updateId) { throw 'Missing private update directory identity' }
    # Egress is blocked for this image, so only the heartbeat may change.
    # A partially written file, unexpected engine or lost state is not benign.
    $updateFiles = foreach ($file in Get-ChildItem -LiteralPath $updates -Force) {
        if ($file.Name -cne 'update.json' -or $file.PSIsContainer -or
            ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unexpected update file' }
        $record = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json
        if (!$record.last_alive) { throw 'Missing heartbeat' }
        $record.PSObject.Properties.Remove('last_alive')
        (Get-Acl -LiteralPath $file.FullName).Sddl + ':' + ($record | ConvertTo-Json -Depth 8 -Compress)
    }
    return [ordered]@{
        updateId = $updateId
        updateAcl = (Get-Acl -LiteralPath $updates).Sddl
        updateFiles = $updateFiles -join '|'
        image = (Get-FileHash $exe).Hash
        settings = (Get-FileHash $config).Hash
        acl = AclSnapshot
        principal = Previous
        fresh = (Get-Item $checkpoint).GetValue('ProvisionedDirectory')
        files = $files -join '|'
    }
}

function Invoke-UpgradeProbe([bool]$Paired) {
    # No concurrent desktop, no pending work and a controlled stop by the
    # lab. Keep BlockBusy enabled throughout, including service upgrades.
    Stop-ProbeService
    $id = Get-ServiceProduct
    $before = Get-UpgradeSnapshot
    if ($Paired -and !$before.updateFiles) { throw 'Paired supervisor did not persist its heartbeat' }
    if (($Paired -and $before.principal -cne $sid) -or
        (!$Paired -and (!$before.fresh -or $before.principal))) { throw 'Unexpected starting ownership' }

    Transaction next -InjectFailure
    Assert-Version '0.2.0'
    if ((Get-ServiceProduct) -cne $id) { throw 'Rollback lost the original product' }
    # The original service was deliberately stopped. Distinguish MSI
    # rollback from the supervisor step needed to restore availability.
    if ((Service).State -eq 'Stopped') {
        Write-Host 'Restored registration stopped; lab starting the original service.'
        Start-Service -Name GourmelyPrint -ErrorAction Stop
    }
    Healthy '0.2.0' $Paired | Out-Null
    Stop-ProbeService
    Assert-UpgradeSnapshot $before (Get-UpgradeSnapshot)
    Write-Host "Late MSI failure rolled back to 0.2.0; identity, data and ACL unchanged; paired=$Paired."

    Transaction next
    # The package version changes. The fixture deliberately embeds the very
    # same executable and must NOT identify itself as a new build on /health.
    Healthy '0.2.0' $Paired -Registration '0.2.1' | Out-Null
    if ((Get-ServiceProduct) -ceq $id) { throw 'The product code did not change' }
    Stop-ProbeService
    Assert-UpgradeSnapshot $before (Get-UpgradeSnapshot)
    Write-Host "0.2.1 package with 0.2.0 engine: ownership, data and ACL unchanged; paired=$Paired."
    Transaction next -Remove
    Assert-Absent
    if (Test-Path 'HKLM:\SOFTWARE\GourmelyPrint\Installer') {
        if ((Get-Item 'HKLM:\SOFTWARE\GourmelyPrint\Installer').GetValue('ServiceProduct')) {
            throw 'Service marker persisted after removal'
        }
    }
}
