#requires -Version 5.1
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'DryRun.ps1')
$cfg = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Config.example.json') -Raw | ConvertFrom-Json
$t0 = [datetimeoffset]::UtcNow

function New-TestRow {
    param([string]$Name,[double]$Cpu,[datetimeoffset]$Now,[string]$Allowed='Yes',
          [bool]$Ready=$true,[int]$Weight=100)
    [pscustomobject]@{
        Host=$Name; Status='OK'; Cpu=$Cpu; CpuAvgShort=$Cpu; CpuAvgLong=$Cpu
        ReadyShort=$Ready; ReadyLong=$Ready; CpuSampleUtc=$Now.ToString('o')
        BrokerFresh=$true; BrokerAgeSeconds=10; Weight=$Weight; NewConnectionAllowed=$Allowed
    }
}
function Assert-Test {
    param([bool]$Condition,[string]$Name)
    if (-not $Condition) { throw "FAIL: $Name" }
    Write-Host "PASS: $Name" -ForegroundColor Green
}
$state=@{}
$rows=@(
    (New-TestRow A 90 $t0), (New-TestRow B 80 $t0),
    (New-TestRow C 20 $t0), (New-TestRow D 25 $t0),
    (New-TestRow E 20 $t0 'No')
)
$r=@(Get-DryRunPlan -Rows $rows -Shadow $state -Config $cfg -Now $t0)
Assert-Test (@($r | Where-Object Action -eq 'WOULD_DRAIN').Count -eq 1) 'At most one drain per plan'
Assert-Test (($r | Where-Object Host -eq A).Action -eq 'WOULD_DRAIN') 'Hottest eligible host first'
Assert-Test (($r | Where-Object Host -eq E).ShadowAllowedAfter -eq 'No') 'External drain never reopened'
$t1=$t0.AddSeconds(60)
$rows=@(
    (New-TestRow A 30 $t1), (New-TestRow B 20 $t1),
    (New-TestRow C 20 $t1), (New-TestRow D 25 $t1),
    (New-TestRow E 20 $t1 'No')
)
$r=@(Get-DryRunPlan -Rows $rows -Shadow $state -Config $cfg -Now $t1)
Assert-Test (($r | Where-Object Host -eq A).ShadowAllowedAfter -eq 'No') 'Minimum drain duration enforced'
$t2=$t0.AddSeconds(301)
$rows=@(
    (New-TestRow A 30 $t2), (New-TestRow B 20 $t2),
    (New-TestRow C 20 $t2), (New-TestRow D 25 $t2),
    (New-TestRow E 20 $t2 'No')
)
$r=@(Get-DryRunPlan -Rows $rows -Shadow $state -Config $cfg -Now $t2)
Assert-Test (($r | Where-Object Host -eq A).Action -eq 'WOULD_REOPEN') 'Owned drain can recover'
Assert-Test (($r | Where-Object Host -eq A).ShadowWeightAfter -eq 30) 'Recovery weight limited'
$state=@{}
$rows=@((New-TestRow A 95 $t0),(New-TestRow B 90 $t0),(New-TestRow C 85 $t0))
$r=@(Get-DryRunPlan -Rows $rows -Shadow $state -Config $cfg -Now $t0)
Assert-Test (@($r | Where-Object Action -ne 'HOLD').Count -eq 0) 'All-hot farm: no drain or weight changes'
$state=@{}
$rows=@((New-TestRow A 90 $t0),(New-TestRow B 20 $t0 'Yes' $false),(New-TestRow C 20 $t0))
$r=@(Get-DryRunPlan -Rows $rows -Shadow $state -Config $cfg -Now $t0)
Assert-Test (@($r | Where-Object Action -ne 'HOLD').Count -eq 0) 'Incomplete telemetry: freeze'
Assert-Test ((Get-DesiredWeight -Cpu 29 -Current 75 -Config $cfg) -eq 75) 'Hysteresis prevents flip-flop'
Assert-Test ((Get-DesiredWeight -Cpu 24 -Current 75 -Config $cfg) -eq 100) 'Weight recovery'
$state=@{}
$rows=@((New-TestRow A 90 $t0 'Yes' $true 75),(New-TestRow B 20 $t0),(New-TestRow C 20 $t0))
$r=@(Get-DryRunPlan -Rows $rows -Shadow $state -Config $cfg -Now $t0)
Assert-Test (($r | Where-Object Host -eq A).Reason -eq 'EXTERNAL_CONFIGURATION') 'Non-baseline weight not claimed'
Write-Host 'ALL DRYRUN POLICY TESTS PASSED' -ForegroundColor Green
