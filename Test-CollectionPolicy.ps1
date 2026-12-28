#requires -Version 5.1
Set-StrictMode -Version 2.0
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'DryRun.ps1')
$cfg=Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Config.example.json') -Raw | ConvertFrom-Json
function Assert-Test($Name,$Condition) {
    if (-not $Condition) { throw "FAIL: $Name" }
    Write-Host "PASS: $Name" -ForegroundColor Green
}
function Candidate($Name,$Avg,$Instant,$Current,$Planned,$Eligible=$true) {
    [pscustomobject]@{
        Host=$Name; Cpu=$Instant; CpuAvgShort=$Avg; CurrentWeight=$Current
        PlannedWeight=$Planned; Eligible=$Eligible
    }
}
$r=Get-FullWeightReserve -Config $cfg -Candidates @(
    (Candidate A 20 25 100 100), (Candidate B 22 22 100 100), (Candidate C 26 26 75 75), (Candidate D 24 24 100 100)
)
Assert-Test 'No changes when enough full-weight hosts' ($r.HealthyFullWeight -eq 3 -and $r.Selected.Count -eq 0)
$r=Get-FullWeightReserve -Config $cfg -Candidates @(
    (Candidate A 20 25 100 100), (Candidate B 31 30 75 75), (Candidate C 33 32 75 75)
)
Assert-Test 'Fill missing reserve with coolest eligible' ($r.HealthyFullWeight -eq 2 -and $r.Selected.Count -eq 1 -and $r.Selected[0] -eq 'B')
$r=Get-FullWeightReserve -Config $cfg -Candidates @(
    (Candidate A 20 25 100 100), (Candidate B 31 30 75 75), (Candidate C 35 32 100 75)
)
Assert-Test 'Retain existing full weight inside preference margin' ($r.Selected.Count -eq 1 -and $r.Selected[0] -eq 'C')
$r=Get-FullWeightReserve -Config $cfg -Candidates @(
    (Candidate A 20 25 100 100), (Candidate B 31 30 75 75), (Candidate C 37 32 100 75)
)
Assert-Test 'Choose cooler node outside preference margin' ($r.Selected.Count -eq 1 -and $r.Selected[0] -eq 'B')
$r=Get-FullWeightReserve -Config $cfg -Candidates @(
    (Candidate A 20 25 100 100), (Candidate B 41 35 75 75), (Candidate C 21 60 75 75),
    (Candidate D 19 20 75 75 $false), (Candidate E 20 20 30 30)
)
Assert-Test 'Hot, spiking, closed and recovery-tier hosts not promoted' ($r.HealthyFullWeight -eq 1 -and $r.Shortfall -eq 1 -and $r.Selected.Count -eq 0)
$r=Get-FullWeightReserve -Config $cfg -Candidates @(
    (Candidate A 20 60 100 100), (Candidate B 40 59 75 75), (Candidate C 35 35 75 75)
)
Assert-Test 'Spiking full-weight host not counted as healthy reserve' ($r.Selected.Count -eq 2 -and $r.HealthyFullWeight -eq 2)
$r=Get-FullWeightReserve -Config $cfg -Candidates @(
    (Candidate B 31 30 75 75), (Candidate A 31 30 75 75), (Candidate C 35 35 75 75)
)
Assert-Test 'Deterministic selection on ties' ($r.Selected[0] -eq 'A' -and $r.Selected[1] -eq 'B')
function Row($Name,$Cpu,$Now,$Allowed='Yes',$Weight=100) {
    [pscustomobject]@{
        Host=$Name; Status='OK'; Cpu=$Cpu; CpuAvgShort=$Cpu; CpuAvgLong=$Cpu
        ReadyShort=$true; ReadyLong=$true; CpuSampleUtc=$Now.ToString('o')
        BrokerFresh=$true; BrokerAgeSeconds=10; Weight=$Weight; NewConnectionAllowed=$Allowed
    }
}
$t=[datetimeoffset]::UtcNow
$state=@{}
$rows=@((Row A 20 $t),(Row B 32 $t),(Row C 35 $t),(Row D 45 $t))
$r=@(Get-DryRunPlan -Rows $rows -Shadow $state -Config $cfg -Now $t)
Assert-Test 'DryRun applies collection reserve' (@($r | Where-Object ShadowWeightAfter -eq 100).Count -eq 2 -and ($r|Where-Object Host -eq B).Reason -eq 'FULL_WEIGHT_RESERVE')
Assert-Test 'Retained weight does not generate redundant action' (($r|Where-Object Host -eq B).Action -eq 'HOLD')
$state=@{}
$rows=@((Row A 90 $t),(Row B 85 $t),(Row C 20 $t),(Row D 20 $t),(Row E 20 $t 'No'),(Row F 20 $t 'NotUntilReboot'))
$r=@(Get-DryRunPlan -Rows $rows -Shadow $state -Config $cfg -Now $t)
Assert-Test 'Two external drains block all new drains' (@($r|Where-Object Action -eq 'WOULD_DRAIN').Count -eq 0 -and $r[0].ClosedHosts -eq 2)
Assert-Test 'External admission preserved' (($r|Where-Object Host -eq F).ShadowAllowedAfter -eq 'NotUntilReboot')
$state=@{}
$rows=@((Row A 90 $t),(Row B 85 $t),(Row C 80 $t),(Row D 20 $t),(Row E 20 $t))
$r=@(Get-DryRunPlan -Rows $rows -Shadow $state -Config $cfg -Now $t)
Assert-Test 'First plan closes at most one' ($r[0].ClosedHosts -eq 1)
$t1=$t.AddSeconds(60)
$rows=@((Row A 90 $t1),(Row B 85 $t1),(Row C 80 $t1),(Row D 20 $t1),(Row E 20 $t1))
$r=@(Get-DryRunPlan -Rows $rows -Shadow $state -Config $cfg -Now $t1)
Assert-Test 'Second plan can close second host' ($r[0].ClosedHosts -eq 2 -and ($r|Where-Object Host -eq B).Action -eq 'WOULD_DRAIN')
$t2=$t.AddSeconds(120)
$rows=@((Row A 90 $t2),(Row B 85 $t2),(Row C 80 $t2),(Row D 20 $t2),(Row E 20 $t2))
$r=@(Get-DryRunPlan -Rows $rows -Shadow $state -Config $cfg -Now $t2)
Assert-Test 'Third hot host remains open at total drain limit' ($r[0].ClosedHosts -eq 2 -and ($r|Where-Object Host -eq C).ShadowAllowedAfter -eq 'Yes')
$state=@{}
$rows=@((Row A 90 $t),(Row B 20 $t),(Row C 20 $t),(Row D 20 $t 'No'),(Row E 20 $t 'No'),(Row F 20 $t 'NotUntilReboot'))
$r=@(Get-DryRunPlan -Rows $rows -Shadow $state -Config $cfg -Now $t)
Assert-Test 'Pre-existing excess drains are not forcibly reopened' ($r[0].ClosedHosts -eq 3 -and @($r|Where-Object Action -in @('WOULD_DRAIN','WOULD_REOPEN')).Count -eq 0)
Write-Host 'ALL COLLECTION POLICY TESTS PASSED (NO RDS CALLS)' -ForegroundColor Green
