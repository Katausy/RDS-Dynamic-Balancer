# Pure planning only: no RDS, CIM, filesystem or other external writes.
function Get-DesiredWeight {
    param([double]$Cpu,[int]$Current,$Config)
    $tiers = @(
        [pscustomobject]@{ Weight=[int]$Config.WeightNormal; Boundary=0 }
        [pscustomobject]@{ Weight=[int]$Config.WeightMedium; Boundary=[double]$Config.WeightMediumCpu }
        [pscustomobject]@{ Weight=[int]$Config.WeightHigh; Boundary=[double]$Config.WeightHighCpu }
        [pscustomobject]@{ Weight=[int]$Config.WeightHot; Boundary=[double]$Config.CpuHighPercent }
    )
    $target = 0
    $index = 0
    for ($i=0; $i -lt $tiers.Count; $i++) {
        if ($Cpu -ge $tiers[$i].Boundary) { $target = $i }
        if ($Current -eq $tiers[$i].Weight) { $index = $i }
    }
    if ($target -gt $index) { return $tiers[$target].Weight }
    if ($target -lt $index -and $Cpu -lt ($tiers[$index].Boundary - $Config.WeightHysteresis)) {
        return $tiers[$index-1].Weight
    }
    return $Current
}

# Pure collection-level correction. Caller validates telemetry and admission first.
# CurrentWeight and PlannedWeight are distinct: never write a redundant change.
# Return selected hosts only, do not modify input records.
function Get-FullWeightReserve {
    param([object[]]$Candidates,$Config)
    $eligible = @($Candidates | Where-Object {
        $_.Eligible -and $null -ne $_.Cpu -and $null -ne $_.CpuAvgShort -and
        $_.Cpu -ge 0 -and $_.Cpu -lt $Config.FullWeightReserveInstantCpuPercent -and
        $_.CpuAvgShort -ge 0 -and $_.CpuAvgShort -le $Config.FullWeightReserveCpuPercent
    })
    $normal = @($eligible | Where-Object PlannedWeight -eq $Config.WeightNormal).Count
    $pool = @($eligible | Where-Object PlannedWeight -eq $Config.WeightMedium)
    $selected = @()
    while ($normal -lt $Config.MinFullWeightHosts -and $pool.Count -gt 0) {
        $sorted = @($pool | Sort-Object CpuAvgShort,Host)
        $best = $sorted[0]
        # Keep a previously preferred node if within the existing hysteresis margin.
        $retained = @($sorted | Where-Object {
            $_.CurrentWeight -eq $Config.WeightNormal -and
            $_.CpuAvgShort -le ($best.CpuAvgShort + $Config.WeightHysteresis)
        })
        if ($retained.Count -gt 0) { $best = $retained[0] }
        $selected += [string]$best.Host
        $normal++
        $pool = @($pool | Where-Object Host -ne $best.Host)
    }
    [pscustomobject]@{
        Selected=@($selected)
        HealthyFullWeight=$normal
        Shortfall=[int][math]::Max(0,($Config.MinFullWeightHosts - $normal))
    }
}

function Get-DryRunPlan {
    param([object[]]$Rows,[hashtable]$Shadow,$Config,[datetimeoffset]$Now)
    # Rebase on actual configuration drift. Non-baseline weights and externally
    # closed hosts are deliberately unmanaged, never claimed as our own.
    $observed = @{}
    $rebased = @{}
    foreach ($r in $Rows) {
        $observed[$r.Host] = $r
        if (-not $Shadow.ContainsKey($r.Host) -or
            $Shadow[$r.Host].ObservedWeight -ne $r.Weight -or
            $Shadow[$r.Host].ObservedAllowed -ne $r.NewConnectionAllowed) {
            $wasKnown = $Shadow.ContainsKey($r.Host)
            if ($wasKnown) { $rebased[$r.Host] = $true }
            $Shadow[$r.Host] = [pscustomobject]@{
                ObservedWeight=$r.Weight
                ObservedAllowed=$r.NewConnectionAllowed
                Weight=$r.Weight
                Allowed=$r.NewConnectionAllowed
                OwnedDrain=$false
                DrainSince=$null
                Managed=($r.NewConnectionAllowed -eq 'Yes' -and
                         $r.Weight -eq $Config.WeightNormal)
            }
        }
    }
    foreach ($name in @($Shadow.Keys)) {
        if (-not $observed.ContainsKey($name)) { $Shadow.Remove($name) }
    }
    $invalid = @($Rows | Where-Object {
        $_.Status -ne 'OK' -or -not $_.BrokerFresh -or
        $_.BrokerAgeSeconds -gt $Config.PolicyMaxBrokerAgeSeconds -or
        $null -eq $_.Cpu -or $_.Cpu -lt 0 -or $_.Cpu -gt 100 -or
        $null -eq $_.CpuAvgShort -or -not $_.ReadyShort -or
        $_.CpuAvgShort -lt 0 -or $_.CpuAvgShort -gt 100 -or
        [string]::IsNullOrWhiteSpace($_.CpuSampleUtc) -or
        ($Now - [datetimeoffset]::Parse($_.CpuSampleUtc)).TotalSeconds -gt (2 * $Config.PollSeconds) -or
        ($Now - [datetimeoffset]::Parse($_.CpuSampleUtc)).TotalSeconds -lt 0
    })
    $guard = if ($Rows.Count -eq 0) { 'NO_HOSTS' }
             elseif ($invalid.Count -gt 0) { 'INCOMPLETE_OR_WARMUP' }
             else { 'OK' }
    $before = @{}
    $reason = @{}
    $action = @{}
    foreach ($r in $Rows) {
        $s = $Shadow[$r.Host]
        $before[$r.Host] = [pscustomobject]@{ Weight=$s.Weight; Allowed=$s.Allowed }
        $action[$r.Host] = 'HOLD'
        $reason[$r.Host] = $guard
        if (-not $s.Managed) { $reason[$r.Host] = 'EXTERNAL_CONFIGURATION' }
        elseif ($rebased.ContainsKey($r.Host)) { $reason[$r.Host] = 'EXTERNAL_CHANGE_REBASE' }
    }
    $fullWeight=$null; $fullShortfall=$null
    if ($guard -eq 'OK') {
        # Recovery first, only for shadow drains owned by this run.
        foreach ($r in $Rows) {
            $s = $Shadow[$r.Host]
            if (-not $s.Managed -or $rebased.ContainsKey($r.Host)) { continue }
            if ($s.OwnedDrain) {
                if ($r.ReadyLong -and $null -ne $r.CpuAvgLong -and
                    $r.CpuAvgLong -ge 0 -and $r.CpuAvgLong -le $Config.CpuLowPercent -and
                    $r.CpuAvgShort -le $Config.CpuLowPercent -and
                    ($Now - $s.DrainSince).TotalSeconds -ge $Config.MinDrainSeconds) {
                    $s.Allowed = 'Yes'; $s.Weight = $Config.WeightHigh
                    $s.OwnedDrain = $false; $s.DrainSince = $null
                    $action[$r.Host] = 'WOULD_REOPEN'
                    $reason[$r.Host] = 'COOLED_AND_MINIMUM_DRAIN_TIME'
                } else { $reason[$r.Host] = 'SHADOW_DRAIN_HOLD' }
            }
        }
        # A reserve host must be open both in reality and in the simulation.
        $healthy = @($Rows | Where-Object {
            $s = $Shadow[$_.Host]
            $s.Managed -and $s.Allowed -eq 'Yes' -and $_.NewConnectionAllowed -eq 'Yes' -and
            $_.CpuAvgShort -le $Config.ReserveCpuPercent -and -not $rebased.ContainsKey($_.Host)
        }).Count
        # Count actual OR simulated closed hosts, including external maintenance.
        $closed = @($Rows | Where-Object {
            $_.NewConnectionAllowed -ne 'Yes' -or $Shadow[$_.Host].Allowed -ne 'Yes'
        }).Count
        $newDrains = 0
        # Most overloaded first. Limit the number of new hypothetical drains.
        foreach ($r in @($Rows | Sort-Object -Property @{Expression='CpuAvgShort';Descending=$true},Host)) {
            $s = $Shadow[$r.Host]
            if (-not $s.Managed -or $s.Allowed -ne 'Yes' -or $rebased.ContainsKey($r.Host) -or
                $action[$r.Host] -eq 'WOULD_REOPEN') { continue }
            if ($healthy -lt $Config.MinHealthyOpen) {
                $reason[$r.Host] = 'INSUFFICIENT_HEALTHY_RESERVE'
                continue
            }
            if ($r.CpuAvgShort -ge $Config.CpuHighPercent -and $newDrains -lt $Config.MaxNewDrainsPerPlan -and $closed -lt $Config.MaxDrainedHosts) {
                $s.Allowed = 'No'; $s.Weight = $Config.WeightHot
                $s.OwnedDrain = $true; $s.DrainSince = $Now
                $newDrains++
                $closed++
                $action[$r.Host] = 'WOULD_DRAIN'
                $reason[$r.Host] = 'HOT_WITH_HEALTHY_RESERVE'
            } else {
                $desired = Get-DesiredWeight -Cpu $r.CpuAvgShort -Current $s.Weight -Config $Config
                if ($desired -ne $s.Weight) {
                    $s.Weight = $desired
                    $action[$r.Host] = 'WOULD_SET_WEIGHT'
                    $reason[$r.Host] = 'CPU_TIER'
                    if ($r.CpuAvgShort -ge $Config.CpuHighPercent -and $closed -ge $Config.MaxDrainedHosts) {
                        $reason[$r.Host] = 'DRAIN_TOTAL_LIMIT_WEIGHT'
                    }
                } elseif ($r.CpuAvgShort -ge $Config.CpuHighPercent) {
                    $reason[$r.Host] = if ($closed -ge $Config.MaxDrainedHosts) { 'DRAIN_TOTAL_LIMIT' } else { 'DRAIN_RATE_LIMIT' }
                } else { $reason[$r.Host] = 'WEIGHT_HYSTERESIS_OR_STABLE' }
            }
        }
        # Apply the same reserve correction as ActiveWeights. Do not promote
        # reopened, external, rebased or simulated drained hosts.
        if ($healthy -ge $Config.MinHealthyOpen) {
            $candidates = @(foreach ($r in $Rows) {
                $s = $Shadow[$r.Host]
                [pscustomobject]@{
                    Host=$r.Host; Cpu=$r.Cpu; CpuAvgShort=$r.CpuAvgShort
                    CurrentWeight=$before[$r.Host].Weight; PlannedWeight=$s.Weight
                    Eligible=($s.Managed -and $s.Allowed -eq 'Yes' -and
                        $r.NewConnectionAllowed -eq 'Yes' -and
                        -not $rebased.ContainsKey($r.Host) -and $action[$r.Host] -ne 'WOULD_REOPEN')
                }
            })
            $reserve = Get-FullWeightReserve -Candidates $candidates -Config $Config
            $fullWeight=$reserve.HealthyFullWeight; $fullShortfall=$reserve.Shortfall
            foreach ($name in $reserve.Selected) {
                $Shadow[$name].Weight=$Config.WeightNormal
                $action[$name]=if ($before[$name].Weight -eq $Config.WeightNormal) {'HOLD'} else {'WOULD_SET_WEIGHT'}
                $reason[$name]='FULL_WEIGHT_RESERVE'
            }
        }
    }
    $closed = @($Rows | Where-Object {
        $_.NewConnectionAllowed -ne 'Yes' -or $Shadow[$_.Host].Allowed -ne 'Yes'
    }).Count
    foreach ($r in $Rows) {
        $s = $Shadow[$r.Host]
        [pscustomobject][ordered]@{
            Host=$r.Host; Cpu=$r.Cpu; CpuAvgShort=$r.CpuAvgShort; CpuAvgLong=$r.CpuAvgLong
            ActualWeight=$r.Weight; ActualAllowed=$r.NewConnectionAllowed
            ShadowWeightBefore=$before[$r.Host].Weight; ShadowAllowedBefore=$before[$r.Host].Allowed
            ShadowWeightAfter=$s.Weight; ShadowAllowedAfter=$s.Allowed
            ShadowOwnedDrain=$s.OwnedDrain; Action=$action[$r.Host]; Reason=$reason[$r.Host]
            Guard=$guard; HealthyFullWeight=$fullWeight; FullWeightShortfall=$fullShortfall; ClosedHosts=$closed
        }
    }
}
