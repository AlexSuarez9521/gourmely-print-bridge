# No actions or installs: check the linked sequence and evaluate both guards together.
function Assert-LinkedService($session) {
    $guards = @(foreach ($text in $session.ReadConditions()) {
        if ([string]::IsNullOrEmpty($text) -or $text.Length -gt 255) { throw 'Invalid LaunchCondition length' }
        if ($text -cmatch '\bSERVICEPRODUCT\b') { $text }
    })
    if ($guards.Count -ne 2) { throw 'Missing or ambiguous service guard' }
    $condition = '(' + ($guards -join ') AND (') + ')'
    $sequence = $session.ReadSequence()
    if ($sequence['CheckServiceIdle'] -le $sequence['LaunchConditions'] -or
        $sequence['CheckServiceIdle'] -ge $sequence['InstallValidate']) {
        throw 'Service preflight must run after ownership checks and before validation'
    }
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
    $session.SetProperty('ExpectedImage', $image)
    $session.SetProperty('ExpandableImage', '#%' + $image)
    function Check-Guard($label, $related, $product, $user, $command, $expected) {
        $session.SetProperty('WIX_UPGRADE_DETECTED', $related)
        $session.SetProperty('SERVICEPRODUCT', $product)
        $session.SetProperty('SERVICEACCOUNT', $user)
        $session.SetProperty('EXISTINGSERVICE', $command)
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
}
