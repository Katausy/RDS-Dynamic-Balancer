# Pure weight-only policy. No external actions, no drain, no journal mutation.
# Memory is owned by the single writer and committed only after verified writes.
function New-WeightPolicyMemory {
    @{ Mode='NORMAL'; ExitCount=0; LastPlan=$null; Changed=@{} }
}
function Get-WeightPolicy {
    param([object[]]$Candidates,$Config,[hashtable]$Memory,[datetimeoffset]$Now)
    $open=@($Candidates | Where-Object Eligible)
    $floor=[int]$Config.ActiveMinWeight
    $normal=[int]$Config.WeightNormal
    $middle=[int]$Config.WeightMedium
    $required=[int]$Config.MinFullWeightHosts
    $weights=@{}; $reasons=@{}
    foreach ($c in $Candidates) {
        $weights[$c.Host]=[int]$c.CurrentWeight
        $reasons[$c.Host]='EXTERNAL_ADMISSION_STATE'
    }
    # Ordinary increases must pass both averaging windows, and cooldown.
    # Decreases are not rate limited.
    foreach ($c in $open) {
        $w=[int]([math]::Max($floor,(Get-DesiredWeight -Cpu $c.CpuAvgShort -Current $c.CurrentWeight -Config $Config)))
        if ($w -gt $c.CurrentWeight) {
            $threshold=if ($c.CurrentWeight -le $Config.WeightHigh) { $Config.WeightHighCpu } else { $Config.WeightMediumCpu }
            $recent=$Memory.Changed.ContainsKey($c.Host) -and
                ($Now - $Memory.Changed[$c.Host]).TotalSeconds -lt $Config.WeightRecoverySeconds
            if ($recent -or $c.CpuAvgLong -ge ($threshold-$Config.WeightHysteresis) -or
                $c.Cpu -ge $Config.FullWeightReserveInstantCpuPercent) {
                $w=[int]$c.CurrentWeight
                $reasons[$c.Host]='RECOVERY_HOLD'
            }
        }
        $weights[$c.Host]=$w
        if ($reasons[$c.Host] -ne 'RECOVERY_HOLD') {
            $reasons[$c.Host]=if ($w -ne $c.CurrentWeight) {'CPU_TIER'} else {'WEIGHT_HYSTERESIS_OR_STABLE'}
        }
    }
    $reserveInput=@(foreach ($c in $open) {
        [pscustomobject]@{Host=$c.Host;Cpu=$c.Cpu;CpuAvgShort=$c.CpuAvgShort
            CurrentWeight=$c.CurrentWeight;PlannedWeight=$weights[$c.Host]
            Eligible=($c.CpuAvgLong -le $Config.FullWeightReserveCpuPercent)}
    })
    $reserve=Get-FullWeightReserve -Candidates $reserveInput -Config $Config
    foreach ($name in $reserve.Selected) {
        $weights[$name]=$normal
        $reasons[$name]='FULL_WEIGHT_RESERVE'
    }
    # Never leave a full-weight hot host outside the eligible reserve when
    # switching to degradation. Both the normal count and legacy healthy
    # admission requirement must be satisfied to remain in NORMAL.
    $healthyOpen=@($open | Where-Object { $_.CpuAvgShort -le $Config.ReserveCpuPercent }).Count
    $normalPossible=($reserve.Shortfall -eq 0 -and $healthyOpen -ge $Config.MinHealthyOpen)
    $mode='NORMAL'; $exitCount=0
    if (-not $normalPossible -or $Memory.Mode -eq 'DEGRADED_RESERVE') {
        $mode='DEGRADED_RESERVE'
        if ($normalPossible) {
            if ($null -ne $Memory.LastPlan -and
                ($Now-$Memory.LastPlan).TotalSeconds -le ($Config.PlanSeconds * 1.5)) {
                $exitCount=$Memory.ExitCount+1
            } else { $exitCount=1 }
            if ($exitCount -ge $Config.DegradedExitPlans) { $mode='NORMAL'; $exitCount=0 }
        }
    }
    $preferred=@()
    if ($mode -eq 'DEGRADED_RESERVE') {
        # Degraded mode has NO weight 100. At least two peers share the
        # top tier, or all open hosts receive the same floor (no preference).
        # Rank by the worse of short/long mean; spiking or hot hosts cannot
        # enter the preferred set. Existing 75s win within a small margin.
        $pool=@(foreach ($c in $open) {
            if ($c.CpuAvgShort -lt $Config.CpuHighPercent -and
                $c.CpuAvgLong -lt $Config.CpuHighPercent -and
                $c.Cpu -lt $Config.DegradedMaxInstantCpuPercent) {
                [pscustomobject]@{Host=$c.Host;Score=[math]::Max($c.CpuAvgShort,$c.CpuAvgLong)
                    CurrentWeight=$c.CurrentWeight}
            }
        })
        if ($pool.Count -ge $required) {
            $ranked=@($pool | Sort-Object Score,Host)
            $remaining=@($ranked)
            # Select a minimum of two, retaining existing 75s within the
            # preference margin. Required pair repairs bypass cooldown.
            while ($preferred.Count -lt $required) {
                $best=$remaining[0]
                $retained=@($remaining | Where-Object {
                    $_.CurrentWeight -ge $middle -and
                    $_.Score -le ($best.Score+$Config.DegradedPreferenceCpuPoints)
                })
                if ($retained.Count -gt 0) { $best=$retained[0] }
                $preferred += $best.Host
                $remaining=@($remaining | Where-Object Host -ne $best.Host)
            }
            $cutoff=$ranked[$required-1].Score
            # Additional preferences only if close to the best group.
            # Do not unnecessarily switch an entire equally loaded farm;
            # retain peers and delay optional increases after reductions.
            foreach ($c in $remaining) {
                $recent=$Memory.Changed.ContainsKey($c.Host) -and
                    ($Now-$Memory.Changed[$c.Host]).TotalSeconds -lt $Config.WeightRecoverySeconds
                if (($c.CurrentWeight -ge $middle -and $c.Score -le ($cutoff+$Config.DegradedPreferenceCpuPoints)) -or
                    (-not $recent -and $c.Score -le $cutoff)) { $preferred += $c.Host }
            }
        }
        foreach ($c in $open) {
            if ($c.Host -in $preferred) {
                $weights[$c.Host]=$middle
                $reasons[$c.Host]='DEGRADED_PREFERRED'
            } else {
                $weights[$c.Host]=$floor
                $reasons[$c.Host]=if ($preferred.Count -eq 0) {'DEGRADED_EQUAL_FLOOR'} else {'DEGRADED_LOWER'}
            }
        }
    }
    $healthyFull=@($open | Where-Object {
        $weights[$_.Host] -eq $normal -and $_.CpuAvgShort -le $Config.FullWeightReserveCpuPercent -and
        $_.CpuAvgLong -le $Config.FullWeightReserveCpuPercent -and $_.Cpu -lt $Config.FullWeightReserveInstantCpuPercent
    }).Count
    [pscustomobject]@{
        Mode=$mode; ExitCount=$exitCount; Weights=$weights; Reasons=$reasons
        HealthyFullWeight=$healthyFull; FullWeightShortfall=[math]::Max(0,$required-$healthyFull)
        PreferredCount=$preferred.Count; HealthyOpen=$healthyOpen
    }
}
function Complete-WeightPolicy {
    param([hashtable]$Memory,$Plan,[object[]]$Candidates,[datetimeoffset]$Now)
    foreach ($c in $Candidates) {
        if ($Plan.Weights[$c.Host] -ne $c.CurrentWeight) { $Memory.Changed[$c.Host]=$Now }
    }
    $Memory.Mode=$Plan.Mode
    $Memory.ExitCount=$Plan.ExitCount
    $Memory.LastPlan=$Now
}
