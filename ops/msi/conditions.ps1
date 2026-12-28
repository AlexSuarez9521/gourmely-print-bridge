# Evaluate the compiled LaunchCondition in the installer's own language.
# Options=1 ignores the host state. Never invoke an action or create a service.
param([Parameter(Mandatory)][string]$Path)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../lab-handover.ps1"
Assert-LabRunner ([Environment]::GetEnvironmentVariables()) $IsWindows

$installer = New-Object -ComObject WindowsInstaller.Installer
$session = $database = $view = $null
try {
    $session = $installer.OpenPackage($Path, 1)
    $database = $session.Database
    $view = $database.OpenView('SELECT `Condition` FROM `LaunchCondition`')
    $view.Execute()
    $guards = @(while ($row = $view.Fetch()) {
        $text = $row.StringData(1)
        if ($text -cmatch '\bSERVICEPRODUCT\b') { $text }
    })
    if ($guards.Count -ne 2) { throw 'Missing or ambiguous service guard' }
    $condition = '(' + ($guards -join ') AND (') + ')'
    $view.Close()
    [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($view)
    $view = $database.OpenView('SELECT `Action`, `Sequence` FROM `InstallExecuteSequence`')
    $view.Execute()
    $sequence = @{}
    while ($row = $view.Fetch()) { $sequence[$row.StringData(1)] = $row.IntegerData(2) }
    $view.Close()
    if ($sequence['SetSERVICEPRODUCT'] -le 0 -or $sequence['SetSERVICEPRODUCT'] -ge $sequence['AppSearch']) {
        throw 'Caller claim not cleared before the registry search'
    }
    foreach ($action in 'FindRelatedProducts','AppSearch','SetExpectedImage','SetExpandableImage') {
        if ($sequence[$action] -le 0 -or $sequence[$action] -ge $sequence['LaunchConditions']) {
            throw "Invalid launch sequence for $action"
        }
    }

    $owner = '{67D869C7-8866-4C3E-9FA5-21A001F364B8}'
    $account = 'NT SERVICE\GourmelyPrint'
    $image = '"C:\Program Files\GourmelyPrint Bridge\print-bridge.exe" --service'
    $session.Property('ExpectedImage') = $image
    $session.Property('ExpandableImage') = '#%' + $image
    function Check-Guard($label, $related, $product, $user, $command, $expected) {
        $session.Property('WIX_UPGRADE_DETECTED') = $related
        $session.Property('SERVICEPRODUCT') = $product
        $session.Property('SERVICEACCOUNT') = $user
        $session.Property('EXISTINGSERVICE') = $command
        if ($session.EvaluateCondition($condition) -ne $expected) { throw "Unexpected MSI guard: $label" }
        Write-Host "Linked MSI guard: $label = $expected"
    }
    Check-Guard fresh '' '' '' '' 1
    Check-Guard desktop $owner '' '' '' 1
    Check-Guard service $owner $owner $account $image 1
    Check-Guard expandable $owner $owner $account ('#%' + $image) 1
    Check-Guard foreign-account $owner $owner 'LocalSystem' $image 0
    Check-Guard foreign-image $owner $owner $account '"C:\Other\print-bridge.exe" --service' 0
    Check-Guard wrong-product $owner 'other' $account $image 0
    Check-Guard unmarked $owner '' $account $image 0
    Check-Guard unrelated '' $owner $account $image 0
    Check-Guard broken $owner $owner '' '' 0
} finally {
    foreach ($obj in $view,$database,$session,$installer) {
        if ($null -ne $obj) { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($obj) }
    }
}
