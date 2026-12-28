#requires -Version 5.1
Set-StrictMode -Version 2.0
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'DryRun.ps1')
. (Join-Path $PSScriptRoot 'ActivePolicy.ps1')
$cfg=Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Config.example.json') -Raw | ConvertFrom-Json
function Check($Name,$Condition) {
    if (-not $Condition) { throw "FAIL: $Name" }
    Write-Host "PASS: $Name"
}
function C($Name,$Short,$Long,$Instant,$Weight=100,$Eligible=$true) {
    [pscustomobject]@{Host=$Name;Cpu=$Instant;CpuAvgShort=$Short;CpuAvgLong=$Long;CurrentWeight=$Weight;Eligible=$Eligible}
}
function Apply-Model($Rows,$Plan,$Memory,$Time) {
    Complete-WeightPolicy -Memory $Memory -Plan $Plan -Candidates $Rows -Now $Time
    foreach ($r in $Rows) { $r.CurrentWeight=$Plan.Weights[$r.Host] }
}
$t=[datetimeoffset]::UtcNow
$mem=New-WeightPolicyMemory
$r=@((C A 20 20 20),(C B 32 30 30),(C C 48 45 55),(C D 65 60 80))
$p=Get-WeightPolicy $r $cfg $mem $t
Check 'Normal: two healthy 100s, hot floor' ($p.Mode -eq 'NORMAL' -and $p.Weights.A -eq 100 -and $p.Weights.B -eq 100 -and $p.Weights.D -eq 30)
$r=@((C A 53.5 52.2 60 30),(C B 56 54.62 52 75),(C C 50.92 53.9 75 30),(C D 50.25 49.75 53 30),(C E 44 47.65 41 30),(C F 62 52 37 100),(C G 53.83 50.6 46 30),(C H 44.5 45.5 55 30),(C I 51.25 52.4 49 30),(C J 62.25 58.8 47 30))
$p=Get-WeightPolicy $r $cfg $mem $t
Check 'Real 18 Dec snapshot: degraded, hot sole 100 demoted' ($p.Mode -eq 'DEGRADED_RESERVE' -and $p.Weights.F -eq 30 -and $p.Weights.J -eq 30)
Check 'Real snapshot: both cooler E/H preferred' ($p.Weights.E -eq 75 -and $p.Weights.H -eq 75 -and $p.PreferredCount -ge 2)
Check 'No weight 100 in degraded mode' (@($p.Weights.Values | Where-Object {$_ -eq 100}).Count -eq 0)
$r=@((C A 35 38 40 100),(C B 65 65 90 75),(C C 61 55 70 30),(C D 50 50 82 100),(C E 10 10 10 100 $false))
$p=Get-WeightPolicy $r $cfg $mem $t
Check 'Only one safe candidate: equal floor, external untouched' ($p.PreferredCount -eq 0 -and $p.Weights.A -eq 30 -and $p.Weights.B -eq 30 -and $p.Weights.C -eq 30 -and $p.Weights.D -eq 30 -and $p.Weights.E -eq 100)
$r=@((C A 45 46 50 30),(C B 46 46 50 30),(C C 47 47 50 75),(C D 49 49 50 75),(C E 65 64 67 100))
$p=Get-WeightPolicy $r $cfg $mem $t
Check 'Degraded retains comparable preferred peers' ($p.Weights.C -eq 75 -and $p.Weights.D -eq 75 -and $p.Weights.E -eq 30)
Apply-Model $r $p $mem $t
# Stable recovery: three consecutive valid plans; cooldown before ordinary increase.
foreach ($x in $r) { $x.Cpu=20; $x.CpuAvgShort=20; $x.CpuAvgLong=20 }
for ($i=1;$i -le 3;$i++) {
    $time=$t.AddSeconds(180+60*$i)
    $p=Get-WeightPolicy $r $cfg $mem $time
    if ($i -lt 3) { Check "Exit confirmation $i" ($p.Mode -eq 'DEGRADED_RESERVE') }
    else { Check 'Exit only after three confirmations' ($p.Mode -eq 'NORMAL') }
    Apply-Model $r $p $mem $time
}
$mem=New-WeightPolicyMemory
$r=@((C A 20 20 20),(C B 20 20 20),(C C 24 24 24 75),(C D 35 44 35 30))
$mem.Changed.C=$t; $mem.Changed.D=$t.AddSeconds(-500)
$p=Get-WeightPolicy $r $cfg $mem $t.AddSeconds(60)
Check 'Ordinary upgrade held by cooldown' ($p.Weights.C -eq 75)
Check 'Ordinary upgrade held by long mean' ($p.Weights.D -eq 30)
$p=Get-WeightPolicy $r $cfg $mem $t.AddSeconds(181)
Check 'Ordinary upgrade after cooldown' ($p.Weights.C -eq 100)
$r[2].CpuAvgShort=49; $r[2].CpuAvgLong=49
$p=Get-WeightPolicy $r $cfg $mem $t.AddSeconds(10)
Check 'Downward change is not delayed' ($p.Weights.C -eq 30)
Write-Host 'ALL ACTIVE POLICY TESTS PASSED (NO RDS CALLS)'

# Exercise the real active-plan wrapper with fake broker and writer functions.
# No RDS module is imported; every external entry point is overridden.
. (Join-Path $PSScriptRoot 'ActiveWeights.ps1')
$runId=[guid]::NewGuid().ToString('N'); $cycle=1
$logDir=Join-Path ([IO.Path]::GetTempPath()) ("RdsPolicyTest-"+$runId)
$activeStopPath=Join-Path $logDir 'STOP'
$script:writes=0
function Assert-LegacyTaskDisabled {}
function Write-Event { param($Level,$Message) }
function Get-ActiveSnapshot { [pscustomobject]@{Records=$script:fakeRecords} }
function Invoke-VerifiedWeightWrite {
    param($State,$Snapshot,[object[]]$Desired,[string]$Purpose,[object[]]$VerifyWmi)
    $script:writes++
    $script:fakeRecords=@($Desired)
    $State.Expected=@($Desired)
}
try {
    [void](New-Item -ItemType Directory -Path $logDir -Force)
    $r=@((C A 44 45 45 30),(C B 46 47 50 30),(C C 62 60 55 100))
    $script:fakeRecords=@(foreach ($x in $r) {
        [pscustomobject]@{Host=$x.Host;Weight=$x.CurrentWeight;SessionLimit=999999;Allowed='Yes'}
    })
    $state=[pscustomobject]@{Expected=$script:fakeRecords}
    $now=[datetimeoffset]::UtcNow
    $rows=@(foreach ($x in $r) {
        [pscustomobject]@{Host=$x.Host;Cpu=$x.Cpu;CpuAvgShort=$x.CpuAvgShort;CpuAvgLong=$x.CpuAvgLong
            Status='OK';ReadyShort=$true;ReadyLong=$true;BrokerFresh=$true;BrokerAgeSeconds=1;CpuSampleUtc=$now.ToString('o')}
    })
    $outcome=Invoke-ActiveWeightPlan -Rows $rows -State $state -Now $now
    Check 'Active wrapper writes verified degraded plan' ($outcome -eq 'VERIFIED' -and $script:writes -eq 1)
    Check 'Active wrapper preserves session limits and admission' (@($script:fakeRecords | Where-Object {$_.Allowed -ne 'Yes' -or $_.SessionLimit -ne 999999}).Count -eq 0)
    $cycle=2; $rows[0].ReadyLong=$false
    $outcome=Invoke-ActiveWeightPlan -Rows $rows -State $state -Now $now
    Check 'Missing long telemetry freezes active writes' ($outcome -eq 'NO_WRITE' -and $script:writes -eq 1)
    $cycle=3; $rows[0].ReadyLong=$true
    $rows[0].CpuSampleUtc=$now.AddMinutes(-5).ToString('o')
    $outcome=Invoke-ActiveWeightPlan -Rows $rows -State $state -Now $now
    Check 'Stale data freezes active writes' ($outcome -eq 'NO_WRITE' -and $script:writes -eq 1)
    $cycle=4; $rows[0].CpuSampleUtc=([datetimeoffset]::UtcNow).ToString('o')
    $rows[0].CpuAvgShort=70; $rows[0].CpuAvgLong=70; $rows[0].Cpu=70
    [void](New-Item -ItemType File -Path $activeStopPath -Force)
    $outcome=Invoke-ActiveWeightPlan -Rows $rows -State $state -Now ([datetimeoffset]::UtcNow)
    Check 'STOP skips impending degraded write' ($outcome -eq 'STOP_SKIPPED' -and $script:writes -eq 1)
    Write-Host 'ALL ACTIVE POLICY AND WRAPPER TESTS PASSED (NO RDS CALLS)'
} finally {
    Remove-Variable -Name RdsWeightPolicyMemory,RdsWeightPolicyRun -Scope Global -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $logDir) { Remove-Item -LiteralPath $logDir -Recurse -Force }
}
