# A generic 1603 is not proof of the busy-process interlock.
function Assert-Transaction($Code, $ExpectBusy, $Log) {
    if ($ExpectBusy) {
        if ($Code -ne 1603 -or $Log -notmatch 'BlockBusy\. Return value 3\.') {
            throw "Expected BlockBusy refusal, got MSI status $Code"
        }
    } elseif ($Code -ne 0) {
        throw "MSI failed or requested reboot: $Code"
    }
}
