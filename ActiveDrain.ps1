# Pure admission planner. Baseline ownership and timestamps come from journal.
function Get-ActiveDrainPlan {
    param([object[]]$Records,[object[]]$Baseline,[hashtable]$Rows,$DrainSince,$Config,[datetimeoffset]$Now)
    $base=@{}; foreach ($b in $Baseline) { $base[$b.Host]=$b.Allowed }
    $allowed=@{}; $reasons=@{}; $opened=@(); $closed=@()
    foreach ($r in $Records) { $allowed[$r.Host]=$r.Allowed }
    $cap=[int][math]::Floor($Records.Count*$Config.ActiveMaxDrainPercent/100)
    # Never reopen an externally closed host; owned drains are baseline Yes/current No.
    foreach ($r in $Records) {
        if ($base[$r.Host] -ne 'Yes' -or $r.Allowed -ne 'No') { continue }
        $stamp=$DrainSince.PSObject.Properties[$r.Host]
        if ($null -eq $stamp) { throw "Missing owned-drain timestamp: $($r.Host)" }
        $age=($Now-[datetimeoffset]::Parse([string]$stamp.Value)).TotalSeconds
        $m=$Rows[$r.Host]
        if ($age -ge $Config.MinDrainSeconds -and $m.CpuAvgShort -lt $Config.ActiveReopenCpuPercent -and $m.Cpu -lt $Config.ActiveReopenCpuPercent) {
            $allowed[$r.Host]='Yes'; $opened+= $r.Host; $reasons[$r.Host]='DRAIN_RECOVERY'
        }
    }
    $count=@($allowed.Values | Where-Object {$_ -ne 'Yes'}).Count
    $hot=@($Records | Where-Object {$_.Allowed -eq 'Yes' -and $base[$_.Host] -eq 'Yes' -and $Rows[$_.Host].CpuAvgShort -gt $Config.ActiveDrainCpuPercent} |
        Sort-Object @{E={$Rows[$_.Host].CpuAvgShort};Descending=$true},@{E={$Rows[$_.Host].CpuAvgLong};Descending=$true},Host)
    foreach ($r in $hot) {
        if ($count -ge $cap -or ($Records.Count-$count) -le $Config.MinHealthyOpen -or $closed.Count -ge $Config.MaxNewDrainsPerPlan) {
            $reasons[$r.Host]='DRAIN_LIMIT'; continue
        }
        $allowed[$r.Host]='No'; $closed+=$r.Host; $count++; $reasons[$r.Host]='DRAIN_OVERLOAD'
    }
    [pscustomobject]@{Allowed=$allowed;Reasons=$reasons;Opened=$opened;Closed=$closed;Cap=$cap;ClosedCount=$count}
}
