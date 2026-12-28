#requires -Version 5.1
Set-StrictMode -Version 2.0
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'ActiveWeights.ps1')
. (Join-Path $PSScriptRoot 'DryRun.ps1')
$cfg=Get-Content (Join-Path $PSScriptRoot 'Config.example.json') -Raw | ConvertFrom-Json
function Check($Name,$Condition) {
    if (-not $Condition) { throw "FAIL: $Name" }
    Write-Host "PASS: $Name"
}
function Record($Name,$Weight=100,$Allowed='Yes') {
    [pscustomobject]@{Host=$Name;Weight=$Weight;SessionLimit=999999;Allowed=$Allowed}
}
$now=[datetimeoffset]::UtcNow
$base=@(1..10 | ForEach-Object {Record "H$_"})
$base[9].Allowed='NotUntilReboot'
$records=@($base | ForEach-Object {Record $_.Host $_.Weight $_.Allowed})
$map=@{}
foreach ($r in $records) { $map[$r.Host]=[pscustomobject]@{Cpu=90;CpuAvgShort=81;CpuAvgLong=83} }
$map.H1.CpuAvgShort=80
$map.H2.CpuAvgShort=95
$stamp=[pscustomobject]@{}
$p=Get-ActiveDrainPlan $records $base $map $stamp $cfg $now
Check 'Close hottest, one per plan, strict >80' ($p.Closed.Count -eq 1 -and $p.Closed[0] -eq 'H2' -and $p.Allowed.H1 -eq 'Yes')
for ($i=0;$i -lt 6;$i++) {
    $p=Get-ActiveDrainPlan $records $base $map $stamp $cfg $now
    foreach ($n in $p.Closed) {
        ($records | Where-Object Host -eq $n).Allowed='No'
        $stamp | Add-Member -NotePropertyName $n -NotePropertyValue ($now.ToString('o')) -Force
    }
}
Check 'All closures including external capped at 5' (@($records | Where-Object Allowed -ne 'Yes').Count -eq 5)
Check 'One external remains untouched' ($p.Allowed.H10 -eq 'NotUntilReboot')
$map.H2.CpuAvgShort=55;$map.H2.Cpu=59
$p=Get-ActiveDrainPlan $records $base $map $stamp $cfg $now.AddSeconds(299)
Check 'No early recovery' ($p.Opened.Count -eq 0)
$p=Get-ActiveDrainPlan $records $base $map $stamp $cfg $now.AddSeconds(301)
Check 'Recover owned drain; close at most one replacement' ($p.Opened -contains 'H2' -and $p.ClosedCount -le 5 -and $p.Closed.Count -le 1)
$map.H2.Cpu=80
$p=Get-ActiveDrainPlan $records $base $map $stamp $cfg $now.AddSeconds(301)
Check 'Spike prevents reopening' ($p.Opened.Count -eq 0)
$pre=@((Record A 100),(Record B 75))
$post=@((Record A 30 No),(Record B 75))
Check 'Journal allows weight applied before admission' (Test-ActiveSnapshot @((Record A 30 Yes),(Record B 75)) $pre $post)
Check 'Journal allows admission applied' (Test-ActiveSnapshot $post $pre $post)
Check 'Journal rejects foreign admission' (-not (Test-ActiveSnapshot @((Record A 30 NotUntilReboot),(Record B 75)) $pre $post))
Check 'Journal rejects foreign host closure' (-not (Test-ActiveSnapshot @((Record A 30 No),(Record B 75 No)) $pre $post))
Write-Host 'ALL ACTIVE DRAIN TESTS PASSED (NO RDS CALLS)'

# Real transaction wrapper with fake I/O: partial failure between weight and
# admission must be recoverable; no actual RDS calls.
$script:fake=@((Record A 100),(Record B 100))
$script:steps=New-Object 'System.Collections.Generic.List[string]'
$script:failAdmission=$true
$script:RdsLogUnavailable=$false
function Assert-LegacyTaskDisabled {}
function Write-Event { param($Level,$Message) }
function Save-ActiveState { param($State) $script:steps.Add("SAVE:$($State.Phase)") }
function Get-ActiveSnapshot { [pscustomobject]@{Records=@($script:fake)} }
function Set-ActiveSnapshotWeights {
    param($Snapshot,$Desired)
    $script:steps.Add('WEIGHT')
    $script:fake=@(foreach ($r in $Desired) { Record $r.Host $r.Weight (($Snapshot.Records | Where-Object Host -eq $r.Host).Allowed) })
}
function Set-ActiveAdmission {
    param($Before,$Desired)
    $script:steps.Add('ADMISSION')
    if ($script:failAdmission) { throw 'Simulated admission failure' }
    $script:fake=@($Desired)
}
function Assert-WmiWeights { param($Records) }
function Assert-WmiAdmission { param($Records) }
$baseline=@((Record A 100),(Record B 100))
$state=[pscustomobject]@{Version='0.09';Broker=$cfg.Broker;Collection=$cfg.Collection;Phase='Prepared';Baseline=$baseline;Expected=$baseline;Pending=@();DrainSince=[pscustomobject]@{};UpdatedUtc=$now.ToString('o')}
$desired=@((Record A 30 No),(Record B 100))
$thrown=$false
try { Invoke-VerifiedWeightWrite $state (Get-ActiveSnapshot) $desired POLICY $desired } catch { $thrown=$true }
Check 'Partial write leaves pending journal before mutation' ($thrown -and $state.Phase -eq 'Pending' -and $script:steps[0] -eq 'SAVE:Pending')
Check 'Mixed observed state recognized' (Test-ActiveSnapshot $script:fake $state.Expected $state.Pending)
$script:failAdmission=$false
Invoke-ActiveRollback $state
Check 'Partial transaction restored' ($state.Phase -eq 'Restored' -and (Test-ActiveSnapshot $script:fake $baseline))
$state.Phase='Prepared'
Invoke-VerifiedWeightWrite $state (Get-ActiveSnapshot) $desired POLICY $desired
Check 'Drain timestamp committed with verified state' ($state.Phase -eq 'Applied' -and $state.DrainSince.PSObject.Properties['A'] -and $script:fake[0].Allowed -eq 'No')
Invoke-ActiveRollback $state
Check 'Rollback reopens owned drain and restores weight' ($state.Phase -eq 'Restored' -and (Test-ActiveSnapshot $script:fake $baseline))
Write-Host 'ALL ACTIVE DRAIN TRANSACTION TESTS PASSED (NO RDS CALLS)'

# Real planning wrapper (fake verified transaction) to test activation,
# admission proposal, floor on reopening, and telemetry guard.
$runId=[guid]::NewGuid().ToString('N'); $cycle=1
$logDir=Join-Path ([IO.Path]::GetTempPath()) ('RdsDrainTest-'+$runId)
$activeStopPath=Join-Path $logDir 'STOP'
$cfg | Add-Member -NotePropertyName EnableActiveDrain -NotePropertyValue $true -Force
$script:writes=0
function Invoke-VerifiedWeightWrite {
    param($State,$Snapshot,[object[]]$Desired,[string]$Purpose,[object[]]$VerifyWmi)
    $script:writes++
    $script:fake=@($Desired); $State.Expected=@($Desired)
}
try {
    [void](New-Item -ItemType Directory -Path $logDir)
    $script:fake=@(1..10 | ForEach-Object {Record "H$_"})
    $state=[pscustomobject]@{Baseline=@($script:fake);Expected=@($script:fake);DrainSince=[pscustomobject]@{}}
    $t=[datetimeoffset]::UtcNow
    $rows=@(foreach ($r in $script:fake) {
        $cpu=if ($r.Host -eq 'H1') {90} else {20}
        [pscustomobject]@{Host=$r.Host;Cpu=$cpu;CpuAvgShort=$cpu;CpuAvgLong=$cpu
            Status='OK';ReadyShort=$true;ReadyLong=$true;BrokerFresh=$true;BrokerAgeSeconds=1;CpuSampleUtc=$t.ToString('o')}
    })
    $outcome=Invoke-ActiveWeightPlan $rows $state $t
    Check 'Active wrapper closes overloaded host at floor' ($outcome -eq 'VERIFIED' -and $script:fake[0].Allowed -eq 'No' -and $script:fake[0].Weight -eq 30)
    $state.DrainSince | Add-Member -NotePropertyName H1 -NotePropertyValue ($t.AddSeconds(-301).ToString('o'))
    $rows[0].Cpu=35;$rows[0].CpuAvgShort=35;$rows[0].CpuAvgLong=65
    $rows[1].ReadyLong=$false
    $outcome=Invoke-ActiveWeightPlan $rows $state $t
    Check 'Incomplete telemetry freezes reopening' ($outcome -eq 'NO_WRITE' -and $script:writes -eq 1)
    $rows[1].ReadyLong=$true
    $outcome=Invoke-ActiveWeightPlan $rows $state $t
    Check 'Reopening remains floor even when healthy' ($outcome -eq 'VERIFIED' -and $script:fake[0].Allowed -eq 'Yes' -and $script:fake[0].Weight -eq 30)
    Write-Host 'ALL ACTIVE DRAIN WRAPPER TESTS PASSED (NO RDS CALLS)'
} finally {
    Remove-Variable -Name RdsWeightPolicyMemory,RdsWeightPolicyRun -Scope Global -ErrorAction SilentlyContinue
    if (Test-Path $logDir) { Remove-Item $logDir -Recurse -Force }
}
