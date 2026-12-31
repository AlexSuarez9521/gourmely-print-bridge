$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$path = Join-Path $PSScriptRoot '../ops/trial/history.ps1'
$tokens = $issues = $null
$null = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$issues)
if ($issues.Count) { throw 'PowerShell syntax error' }
$code = [IO.File]::ReadAllText($path)
# No file, ACL or DPAPI call is available to the policy exercised here.
$fake = @'
public static class Native {
    public static string Config, Relay, Local, RootAcl, ConfigAcl;
    public static byte[] Archive;
    public static string Directory;
    public static bool Unsafe, Missing;
    public static long Now() { return 100000; }
    static byte[] Bytes(string s) { return s == null ? null : Encoding.UTF8.GetBytes(s); }
    internal static Snapshot Read() {
        if (Unsafe) throw new IOException("PRIVATE");
        return new Snapshot { Config=Bytes(Config), Relay=Missing ? null : Bytes(Relay), Local=Missing ? null : Bytes(Local), RootAcl=RootAcl, ConfigAcl=ConfigAcl };
    }
    internal static void Save(string kit, byte[] data) {
        if (Archive != null) throw new IOException();
        Directory = kit;
        Archive = (byte[])data.Clone();
    }
    internal static byte[] Load(string kit) {
        if (Directory != kit) throw new IOException();
        return (byte[])Archive.Clone();
    }
}
'@
$mock = [regex]::Replace($code, '(?s)// BEGIN WINDOWS.*?// END WINDOWS', $fake)
if ($code -eq $mock -or $mock.Contains('CreateFileW')) { throw 'Missing mock' }
. ([scriptblock]::Create($mock))
Initialize-TrialHistory
function Reject($action) {
    try { & $action | Out-Null } catch {
        if ($_.Exception.ToString().Contains('PRIVATE')) { throw 'Unsafe diagnostic' }
        return
    }
    throw "Unexpected acceptance: $($MyInvocation.ScriptLineNumber)"
}
function Silent($action) {
    if (@(& $action *>&1).Count) { throw 'Unexpected output' }
}
$config = '{"stationId":"One","stationToken":"PRIVATE","localSecret":"ADMIN"}'
$claim = '{"jobId":"A","state":"claimed","at":20000}'
$recent = '{"jobId":"A","state":"printed","at":20001}'
$boundary = '{"jobId":"a","state":"failed","at":13600,"error":"PRIVATE"}'
$stale = '{"jobId":"old","state":"printed","at":13599}'
$local = '{"version":1,"printIntentId":"id","fingerprint":"ABC","outcome":{"job_id":9,"error":null}}'
$pending = '{"version":1,"printIntentId":"id","fingerprint":"ABC","outcome":null}'
[Native]::RootAcl = 'root'; [Native]::ConfigAcl = 'config'
[Native]::Relay = "$claim`n$recent`n$boundary`n$stale`n"
[Native]::Local = "$pending`n$local`n"
foreach ($field in 'One','PRIVATE','ADMIN') {
    [Native]::Config = $config.Replace($field, ' ')
    Reject { Save-TrialHistory }
}
[Native]::Config = $config
[Native]::Unsafe = $true
Reject { Save-TrialHistory }
[Native]::Unsafe = $false
Silent { Save-TrialHistory }
Reject { Save-TrialHistory }
Silent { Assert-TrialHistory -Restored -Unchanged }
[Native]::Missing = $true
Reject { Assert-TrialHistory }
[Native]::Missing = $false
[Native]::RootAcl = 'service'
Silent { Assert-TrialHistory }
Reject { Assert-TrialHistory -Restored }
[Native]::RootAcl = 'root'; [Native]::ConfigAcl = 'altered'
Reject { Assert-TrialHistory -Restored }
[Native]::ConfigAcl = 'config'
[Native]::Config = $config.Replace('PRIVATE','private')
Reject { Assert-TrialHistory }
[Native]::Config = $config
$extra = '{"jobId":"new","state":"claimed","at":30000}'
$ok = "$boundary`n$recent`n$extra`n"
foreach ($bad in @("$recent`n", "$boundary`n", $ok.Replace('printed','failed'), $ok.Replace('PRIVATE','private'), '{PRIVATE', '')) {
    [Native]::Relay = $bad
    Reject { Assert-TrialHistory }
}
# A ticket that was being printed during the copy finishes a moment later.
[Native]::Archive = $null; [Native]::Relay = "$extra`n$boundary`n"; [Native]::Local = "$pending`n"
Silent { Save-TrialHistory }
foreach ($end in 'printed','failed') {
    [Native]::Relay = $extra.Replace('claimed',$end).Replace('30000','30002') + "`n$boundary`n"
    Silent { Assert-TrialHistory }
}
[Native]::Relay = $extra.Replace('claimed','printed').Replace('30000','29999') + "`n$boundary`n"
Reject { Assert-TrialHistory }
[Native]::Relay = "$extra`n" + $boundary.Replace('failed','claimed') + "`n"
Reject { Assert-TrialHistory }
[Native]::Relay = "$extra`n$boundary`n"; [Native]::Local = "$local`n"
Silent { Assert-TrialHistory }
[Native]::Local = $local.Replace('ABC','abc') + "`n"
Reject { Assert-TrialHistory }
[Native]::Archive = $null; [Native]::Relay = "$claim`n$recent`n$boundary`n$stale`n"; [Native]::Local = "$pending`n$local`n"
Silent { Save-TrialHistory }
[Native]::Relay = $ok
foreach ($bad in @('', $local, "$pending`n", $local.Replace('ABC','abc')+"`n", $local.Replace('9','8')+"`n")) {
    [Native]::Local = $bad
    Reject { Assert-TrialHistory }
}
[Native]::Local = "$local`n" + $local.Replace('"id"','"new"') + "`n"
Silent { Assert-TrialHistory -Restored }
Reject { Assert-TrialHistory -Restored -Unchanged }
[Native]::Archive = [byte[]]@(1,2,3)
Reject { Assert-TrialHistory }
[Native]::Archive = $null
[Native]::Missing = $true
Silent { Save-TrialHistory }
[Native]::Missing = $false
[Native]::Relay = "$extra`n"; [Native]::Local = "$local`n"
Silent { Assert-TrialHistory -Restored }
# Reuse the same loaded C# type with a second dot-sourced kit.
. ([scriptblock]::Create($mock.Replace('$PSScriptRoot',"'second-kit'")))
Reject { Assert-TrialHistory }
[Native]::Archive = $null
Silent { Save-TrialHistory }
if ([Native]::Directory -cne 'second-kit') { throw 'Saved to a stale path' }
. ([scriptblock]::Create($mock))
Reject { Assert-TrialHistory }
Write-Output 'Trial history checks passed'
