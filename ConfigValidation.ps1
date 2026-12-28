function Assert-BalancerConfig {
    param($cfg,[string]$Mode='ActiveWeights')
    if ($cfg.Broker -isnot [string] -or [string]::IsNullOrWhiteSpace($cfg.Broker) -or
        $cfg.Collection -isnot [string] -or [string]::IsNullOrWhiteSpace($cfg.Collection)) { throw 'Invalid broker or collection.' }
    foreach ($key in @('MinimumCoverage','CpuLowPercent','CpuHighPercent','ActiveMinWeight')) {
        $v=$cfg.$key
        if ($v -isnot [ValueType] -or $v -is [bool] -or [double]::IsNaN([double]$v) -or [double]::IsInfinity([double]$v)) { throw "Invalid numeric config: $key" }
    }
    foreach ($key in @('ActiveDrainCpuPercent','ActiveReopenCpuPercent','ActiveMaxDrainPercent','InputDelayPollSeconds')) {
        $v=$cfg.$key
        if ($null -eq $v -or $v -isnot [ValueType] -or $v -is [bool] -or $v -lt 1 -or [math]::Floor($v) -ne $v) { throw "Invalid config: $key" }
    }
    if ($cfg.ActiveDrainCpuPercent -gt 100 -or $cfg.ActiveReopenCpuPercent -ge $cfg.ActiveDrainCpuPercent -or
        $cfg.ActiveMaxDrainPercent -gt 50 -or $cfg.InputDelayPollSeconds -lt $cfg.PollSeconds) { throw 'Invalid drain/delay configuration.' }
    foreach ($key in @('PollSeconds','BrokerPollSeconds','CimOperationTimeoutSeconds',
        'BatchBudgetSeconds','BrokerStartupTimeoutSeconds','HistorySeconds',
        'ShortWindowSeconds','LongWindowSeconds','RetentionDays')) {
        $v = $cfg.$key
        if ($null -eq $v -or $v -isnot [ValueType] -or $v -is [bool] -or $v -lt 1 -or [math]::Floor($v) -ne $v) {
            throw "Invalid config: $key"
        }
    }
    if (-not $cfg.Broker -or -not $cfg.Collection -or
        $cfg.BatchBudgetSeconds -ge $cfg.PollSeconds -or
        $cfg.BrokerPollSeconds -lt $cfg.PollSeconds -or
        $cfg.ShortWindowSeconds -lt (2 * $cfg.PollSeconds) -or
        $cfg.LongWindowSeconds -lt $cfg.ShortWindowSeconds -or
        $cfg.HistorySeconds -lt $cfg.LongWindowSeconds -or
        $cfg.MinimumCoverage -le 0 -or $cfg.MinimumCoverage -gt 1 -or
        $cfg.CpuLowPercent -lt 0 -or $cfg.CpuHighPercent -gt 100 -or
        $cfg.CpuHighPercent -le $cfg.CpuLowPercent) { throw 'Inconsistent configuration.' }

    if ($Mode -in @('DryRun','ActiveWeights')) {
        foreach ($key in @('PlanSeconds','PolicyMaxBrokerAgeSeconds','WeightNormal','WeightMedium',
             'WeightHigh','WeightHot','WeightMediumCpu','WeightHighCpu','WeightHysteresis',
             'ReserveCpuPercent','MinHealthyOpen','MaxNewDrainsPerPlan','MinDrainSeconds',
             'MinFullWeightHosts','MaxDrainedHosts','FullWeightReserveCpuPercent','FullWeightReserveInstantCpuPercent')) {
            $v = $cfg.$key
            if ($null -eq $v -or $v -isnot [ValueType] -or $v -is [bool] -or $v -lt 1 -or [math]::Floor($v) -ne $v) {
                throw "Invalid dry-run configuration: $key"
            }
        }
        if ($cfg.PlanSeconds -lt $cfg.PollSeconds -or
            $cfg.WeightNormal -gt 10000 -or $cfg.WeightMedium -ge $cfg.WeightNormal -or
            $cfg.WeightHigh -ge $cfg.WeightMedium -or $cfg.WeightHot -ge $cfg.WeightHigh -or
            $cfg.WeightMediumCpu -le $cfg.WeightHysteresis -or
            $cfg.WeightHighCpu -le $cfg.WeightMediumCpu -or $cfg.CpuHighPercent -le $cfg.WeightHighCpu -or
            $cfg.ReserveCpuPercent -ge $cfg.CpuHighPercent -or $cfg.MinHealthyOpen -lt 2 -or
            $cfg.PolicyMaxBrokerAgeSeconds -lt $cfg.BrokerPollSeconds -or
            $cfg.MinFullWeightHosts -lt 2 -or
            $cfg.MaxNewDrainsPerPlan -gt $cfg.MaxDrainedHosts -or
            $cfg.FullWeightReserveCpuPercent -gt $cfg.ReserveCpuPercent -or
            $cfg.FullWeightReserveCpuPercent -ge $cfg.WeightHighCpu -or
            $cfg.FullWeightReserveInstantCpuPercent -gt 100 -or
            $cfg.FullWeightReserveInstantCpuPercent -le $cfg.FullWeightReserveCpuPercent) {
            throw 'Inconsistent dry-run configuration.'
        }
    }
    if ($Mode -in @('ActiveWeights','Rollback')) {
        if ($cfg.LegacyTaskName -isnot [string] -or $cfg.ActiveMinWeight -notin @($cfg.WeightHot,$cfg.WeightHigh,$cfg.WeightMedium,$cfg.WeightNormal)) {
            throw 'Invalid active pilot configuration.'
        }
        if ($null -eq $cfg.WriterWarnSeconds -or $cfg.WriterWarnSeconds -isnot [ValueType] -or $cfg.WriterWarnSeconds -is [bool] -or
            $cfg.WriterWarnSeconds -lt $cfg.PlanSeconds -or [math]::Floor($cfg.WriterWarnSeconds) -ne $cfg.WriterWarnSeconds) {
            throw 'Invalid WriterWarnSeconds.'
        }
        if ($Mode -eq 'ActiveWeights') {
            foreach ($key in @('WeightRecoverySeconds','DegradedExitPlans','DegradedPreferenceCpuPoints','DegradedMaxInstantCpuPercent')) {
                $v=$cfg.$key
                if ($null -eq $v -or $v -isnot [ValueType] -or $v -is [bool] -or $v -lt 1 -or [math]::Floor($v) -ne $v) { throw "Invalid active policy config: $key" }
            }
            if ($cfg.WeightRecoverySeconds -lt $cfg.PlanSeconds -or
                $cfg.DegradedExitPlans -lt 2 -or $cfg.DegradedPreferenceCpuPoints -gt 20 -or
                $cfg.DegradedMaxInstantCpuPercent -gt 100 -or $cfg.DegradedMaxInstantCpuPercent -lt $cfg.FullWeightReserveInstantCpuPercent -or
                $cfg.ActiveMinWeight -ne $cfg.WeightHigh -or $cfg.ActiveMinWeight -ge $cfg.WeightMedium) {
                throw 'Inconsistent degraded weight policy configuration.'
            }
        }
    }
}
