#requires -Version 5.1
# Offline replay of active weight policy; no broker/RDS/CIM calls or writes.
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$MetricsPath,
      [Parameter(Mandatory=$true)][string]$DecisionsPath,
      [string]$ConfigPath=(Join-Path $PSScriptRoot 'Config.json'))
Set-StrictMode -Version 2.0
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'DryRun.ps1')
. (Join-Path $PSScriptRoot 'ActivePolicy.ps1')
$cfg=Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
function Num([string]$Value) {
    if ([string]::IsNullOrWhiteSpace($Value)) { throw 'Empty numeric field' }
    [double]::Parse($Value.Replace(',','.'),[Globalization.CultureInfo]::InvariantCulture)
}
$rows=@(Import-Csv -LiteralPath $MetricsPath)
$d=@(Import-Csv -LiteralPath $DecisionsPath)
$planKeys=@{}
foreach ($x in $d) { $planKeys[("$($x.RunId)/$($x.Cycle)")]=1 }
$groups=@($rows | Where-Object { $planKeys.ContainsKey("$($_.RunId)/$($_.Cycle)") } |
    Group-Object -Property { "$($_.RunId)/$($_.Cycle)" } | Sort-Object { [datetimeoffset]::Parse($_.Group[0].Utc) })
$mem=New-WeightPolicyMemory; $lastRun=''; $weights=@{}
foreach ($g in $groups) {
    $group=@($g.Group)
    $now=[datetimeoffset]::Parse($group[0].Utc)
    if ($lastRun -ne $group[0].RunId) {
        $mem=New-WeightPolicyMemory; $weights=@{}; $lastRun=$group[0].RunId
        foreach ($r in $group) { $weights[$r.Host]=[int]$cfg.WeightNormal }
    }
    $valid=($group.Count -eq $weights.Count)
    foreach ($r in $group) {
        if (-not $weights.ContainsKey($r.Host) -or $r.Status -ne 'OK' -or
            $r.BrokerFresh -ne 'True' -or $r.ReadyShort -ne 'True' -or $r.ReadyLong -ne 'True' -or
            (Num $r.BrokerAgeSeconds) -gt $cfg.PolicyMaxBrokerAgeSeconds -or
            [string]::IsNullOrWhiteSpace($r.CpuSampleUtc)) { $valid=$false; break }
        $age=($now-[datetimeoffset]::Parse($r.CpuSampleUtc)).TotalSeconds
        if ($age -lt 0 -or $age -gt (2*$cfg.PollSeconds)) { $valid=$false; break }
    }
    if (-not $valid) { $mem.ExitCount=0; $mem.LastPlan=$null; continue }
    $c=@(foreach ($r in $group) {
        [pscustomobject]@{Host=$r.Host;Cpu=(Num $r.Cpu);CpuAvgShort=(Num $r.CpuAvgShort)
            CpuAvgLong=(Num $r.CpuAvgLong);CurrentWeight=$weights[$r.Host];Eligible=($r.NewConnectionAllowed -eq 'Yes')}
    })
    if (@($c | Where-Object Eligible).Count -lt $cfg.MinHealthyOpen) { $mem.ExitCount=0; $mem.LastPlan=$null; continue }
    $p=Get-WeightPolicy $c $cfg $mem $now
    $preferred=@($c | Where-Object { $_.Eligible -and $p.Weights[$_.Host] -eq $cfg.WeightMedium })
    $full=@($c | Where-Object { $_.Eligible -and $p.Weights[$_.Host] -eq $cfg.WeightNormal })
    if ($p.Mode -eq 'DEGRADED_RESERVE' -and ($full.Count -ne 0 -or $preferred.Count -eq 1)) { throw "Degraded invariant violated at $now" }
    if ($p.Mode -eq 'NORMAL' -and $p.HealthyFullWeight -lt $cfg.MinFullWeightHosts) { throw "Normal invariant violated at $now" }
    $changes=@($c | Where-Object { $_.CurrentWeight -ne $p.Weights[$_.Host] }).Count
    [pscustomobject]@{Utc=$now.ToString('o');Cycle=$group[0].Cycle;PolicyMode=$p.Mode
        Changes=$changes;FullWeight=$full.Count;HealthyFullWeight=$p.HealthyFullWeight
        PreferredCount=$p.PreferredCount;Weights=(@($c | Sort-Object Host | ForEach-Object {"$($_.Host)=$($p.Weights[$_.Host])"}) -join ';')}
    Complete-WeightPolicy -Memory $mem -Plan $p -Candidates $c -Now $now
    foreach ($r in $c) { $weights[$r.Host]=$p.Weights[$r.Host] }
}
