. (Join-Path $PSScriptRoot 'ActivePolicy.ps1')
. (Join-Path $PSScriptRoot 'ActiveDrain.ps1')
. (Join-Path $PSScriptRoot 'SafeIO.ps1')
if (-not (Get-Variable RdsLogUnavailable -Scope Script -ErrorAction SilentlyContinue)) { $script:RdsLogUnavailable=$false }
# Verified weights and owned admission only; never changes SessionLimit.
function Assert-LegacyTaskDisabled {
    # Empty means the operator explicitly confirmed no competing controller.
    if ([string]::IsNullOrWhiteSpace($cfg.LegacyTaskName)) { return }
    $task = Get-ScheduledTask -TaskName $cfg.LegacyTaskName -ErrorAction Stop
    if (@($task).Count -ne 1 -or $task.State -ne 'Disabled') {
        throw 'Legacy scheduled task must be disabled and not running.'
    }
}

function Get-ActiveSnapshot {
    $objects = @(Get-RDSessionCollectionConfiguration -CollectionName $cfg.Collection -ConnectionBroker $cfg.Broker -LoadBalancing -ErrorAction Stop)
    $hosts = @(Get-RDSessionHost -CollectionName $cfg.Collection -ConnectionBroker $cfg.Broker -ErrorAction Stop)
    if ($objects.Count -eq 0 -or $objects.Count -ne $hosts.Count) { throw 'Inconsistent collection snapshot.' }
    $map = @{}
    foreach ($h in $hosts) {
        if (-not $h.SessionHost -or $map.ContainsKey($h.SessionHost) -or
            [string]$h.NewConnectionAllowed -notin @('Yes','No','NotUntilReboot')) {
            throw 'Invalid session host snapshot.'
        }
        $map[$h.SessionHost] = $h
    }
    $seen = @{}
    $records = @(foreach ($o in ($objects | Sort-Object SessionHost)) {
        if (-not $map.ContainsKey($o.SessionHost) -or $seen.ContainsKey($o.SessionHost) -or
            $null -eq $o.RelativeWeight -or $o.RelativeWeight -lt 1 -or
            $o.RelativeWeight -gt 10000 -or $null -eq $o.SessionLimit) {
            throw 'Invalid load balancing snapshot.'
        }
        $seen[$o.SessionHost] = $true
        [pscustomobject][ordered]@{
            Host=[string]$o.SessionHost; Weight=[int]$o.RelativeWeight
            SessionLimit=[int]$o.SessionLimit
            Allowed=[string]$map[$o.SessionHost].NewConnectionAllowed
        }
    })
    [pscustomobject]@{ Objects=$objects; Records=$records }
}

function Test-ActiveSnapshot {
    param([object[]]$Actual,[object[]]$Expected,[object[]]$Alternate=@())
    if ($Actual.Count -eq 0 -or $Actual.Count -ne $Expected.Count) { return $false }
    $e=@{}; $a=@{}; $seen=@{}
    foreach ($x in $Expected) {
        if (-not $x.Host -or $e.ContainsKey($x.Host)) { return $false }
        $e[$x.Host]=$x
    }
    foreach ($x in $Alternate) { if ($null -ne $x) { $a[$x.Host]=$x } }
    foreach ($x in $Actual) {
        if (-not $e.ContainsKey($x.Host) -or $seen.ContainsKey($x.Host)) { return $false }
        $seen[$x.Host]=$true
        $y=$e[$x.Host]
        if ($x.SessionLimit -ne $y.SessionLimit) { return $false }
        if ($x.Allowed -ne $y.Allowed -and
            (-not $a.ContainsKey($x.Host) -or $x.Allowed -ne $a[$x.Host].Allowed)) { return $false }
        if ($x.Weight -ne $y.Weight -and
            (-not $a.ContainsKey($x.Host) -or $x.Weight -ne $a[$x.Host].Weight)) { return $false }
    }
    return $true
}

function Save-ActiveState {
    param($State)
    $tmp = "$activeStatePath.$runId.tmp"
    $bk="$activeStatePath.$runId.bak"
    Invoke-IoRetry { $State | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $tmp -Encoding UTF8 }
    Invoke-IoRetry {
        if ([System.IO.File]::Exists($activeStatePath)) {
            [System.IO.File]::Replace($tmp,$activeStatePath,$bk)
        } else { [System.IO.File]::Move($tmp,$activeStatePath) }
    }
    if (Test-Path -LiteralPath $bk) { Remove-Item -LiteralPath $bk -Force -ErrorAction SilentlyContinue }
}

function Read-CurrentPilotState {
    param([switch]$AllowPending)
    $state=Invoke-IoRetry { Get-Content -LiteralPath $activeStatePath -Raw | ConvertFrom-Json }
    if ($state.Version -ne '0.09' -or $state.Broker -ne $cfg.Broker -or
        $state.Collection -ne $cfg.Collection -or $state.RunId -ne $runId -or
        @($state.Baseline).Count -eq 0 -or @($state.Expected).Count -ne @($state.Baseline).Count) {
        throw 'Pilot journal identity or membership mismatch.'
    }
    if ($state.Phase -notin @('Prepared','Applied','Pending','Restored')) { throw 'Unknown journal phase.' }
    if (-not $AllowPending -and ($state.Phase -notin @('Prepared','Applied') -or @($state.Pending).Count -ne 0)) {
        throw 'Unresolved or closed journal; refuse a new plan.'
    }
    return $state
}

function Assert-WmiWeights {
    param([object[]]$Records)
    foreach ($r in $Records) {
        $w = @(Get-CimInstance -ComputerName $r.Host -Namespace 'root\CIMV2\TerminalServices' -ClassName Win32_TSSessionDirectory -OperationTimeoutSec $cfg.CimOperationTimeoutSeconds -ErrorAction Stop)
        if ($w.Count -ne 1 -or $null -eq $w[0].GetServerWeight -or $w[0].GetServerWeight -ne $r.Weight) {
            throw "Broker/WMI weight mismatch or unknown weight: $($r.Host)"
        }
    }
}

function Initialize-ActivePilot {
    Assert-LegacyTaskDisabled
    if (Test-Path -LiteralPath $activeStopPath) { throw 'STOP file present; remove only after review.' }
    if (Test-Path -LiteralPath $activeStatePath) {
        $old = Get-Content -LiteralPath $activeStatePath -Raw | ConvertFrom-Json
        if ($old.Phase -ne 'Restored') { throw 'Unresolved previous state; run explicit Rollback first.' }
    }
    $snap = Get-ActiveSnapshot
    if ($snap.Records.Count -lt [math]::Max($cfg.MinHealthyOpen,$cfg.MinFullWeightHosts)) { throw 'Too few session hosts for configured minimum reserve.' }
    if (@($snap.Records | Where-Object Weight -ne $cfg.WeightNormal).Count -gt 0) {
        throw 'Pilot requires all initial broker weights to equal WeightNormal. Review manually.'
    }
    Assert-WmiWeights -Records $snap.Records
    Assert-WmiAdmission -Records $snap.Records
    $backupDir=Join-Path $PSScriptRoot 'Backup'
    [void](New-Item -ItemType Directory -Path $backupDir -Force)
    $state=[pscustomobject][ordered]@{
        Version='0.09'; Broker=$cfg.Broker; Collection=$cfg.Collection
        RunId=$runId; Phase='Prepared'; Baseline=@($snap.Records)
        Expected=@($snap.Records); Pending=@(); DrainSince=[pscustomobject]@{}; UpdatedUtc=[datetimeoffset]::UtcNow.ToString('o')
    }
    $backupPath=Join-Path $backupDir ("Baseline-$runId.json")
    $state | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $backupPath -Encoding UTF8
    Save-ActiveState $state
    Write-Event INFO "ACTIVE BASELINE SAVED: $backupPath"
    return $state
}

function Set-ActiveSnapshotWeights {
    param($Snapshot,[object[]]$Desired)
    $map=@{}
    foreach ($r in $Desired) { $map[$r.Host]=$r.Weight }
    foreach ($o in $Snapshot.Objects) {
        if (-not $map.ContainsKey($o.SessionHost)) { throw 'Desired host missing.' }
        $o.RelativeWeight=[int]$map[$o.SessionHost]
    }
    Assert-LegacyTaskDisabled
    Set-RDSessionCollectionConfiguration -CollectionName $cfg.Collection -ConnectionBroker $cfg.Broker -LoadBalancing $Snapshot.Objects -ErrorAction Stop | Out-Null
}

function Assert-WmiAdmission {
    param([object[]]$Records)
    $modes=@{Yes=0;NotUntilReboot=1;No=2}
    foreach ($r in $Records) {
        $w=@(Get-CimInstance -ComputerName $r.Host -Namespace 'root\CIMV2\TerminalServices' -ClassName Win32_TerminalServiceSetting -OperationTimeoutSec $cfg.CimOperationTimeoutSeconds -ErrorAction Stop)
        if ($w.Count -ne 1 -or $null -eq $w[0].SessionBrokerDrainMode -or $w[0].SessionBrokerDrainMode -ne $modes[$r.Allowed]) {
            throw "Broker/WMI admission mismatch: $($r.Host)"
        }
    }
}
function Set-ActiveAdmission {
    param([object[]]$Before,[object[]]$Desired)
    $old=@{}; foreach ($r in $Before) { $old[$r.Host]=$r.Allowed }
    $intermediate=@(foreach ($r in $Desired) {
        [pscustomobject]@{Host=$r.Host;Weight=$r.Weight;SessionLimit=$r.SessionLimit;Allowed=$old[$r.Host]}
    })
    $check=Get-ActiveSnapshot
    if (-not (Test-ActiveSnapshot -Actual $check.Records -Expected $intermediate)) { throw 'Pre-admission snapshot mismatch.' }
    # Reopen first, then close, so transient closed count cannot exceed final cap.
    foreach ($target in @('Yes','No','NotUntilReboot')) {
        $names=@($Desired | Where-Object {$_.Allowed -eq $target -and $old[$_.Host] -ne $_.Allowed} | ForEach-Object Host)
        if ($names.Count -gt 0) {
            Assert-LegacyTaskDisabled
            Set-RDSessionHost -SessionHost $names -NewConnectionAllowed $target -ConnectionBroker $cfg.Broker -ErrorAction Stop | Out-Null
            $check=Get-ActiveSnapshot
            foreach ($r in $intermediate | Where-Object Host -in $names) { $r.Allowed=$target }
            if (-not (Test-ActiveSnapshot -Actual $check.Records -Expected $intermediate)) { throw "Admission read-back mismatch: $target" }
        }
    }
}
function Invoke-VerifiedWeightWrite {
    param($State,$Snapshot,[object[]]$Desired,[string]$Purpose,[object[]]$VerifyWmi)
    if ($Purpose -ne 'ROLLBACK' -and $script:RdsLogUnavailable) { throw 'Audit unavailable before journal.' }
    # Write-ahead journal; a crash can leave Expected/Pending separately recoverable.
    $State.Pending=@($Desired)
    $State.Phase='Pending'
    $State.UpdatedUtc=[datetimeoffset]::UtcNow.ToString('o')
    Save-ActiveState $State
    Write-Event WARN "ACTIVE WRITE BEGIN Purpose=$Purpose"
    if ($Purpose -ne 'ROLLBACK' -and $script:RdsLogUnavailable) { throw 'Audit unavailable before write.' }
    $before=@{}; foreach ($r in $Snapshot.Records) { $before[$r.Host]=$r }
    $admissionChanged=@($Desired | Where-Object {$_.Allowed -ne $before[$_.Host].Allowed})
    $weightChanged=@($Desired | Where-Object {$_.Weight -ne $before[$_.Host].Weight})
    if ($weightChanged.Count -gt 0) { Set-ActiveSnapshotWeights -Snapshot $Snapshot -Desired $Desired }
    if ($admissionChanged.Count -gt 0) { Set-ActiveAdmission -Before $Snapshot.Records -Desired $Desired }
    $verified=Get-ActiveSnapshot
    if (-not (Test-ActiveSnapshot -Actual $verified.Records -Expected $Desired)) {
        throw "Broker read-back mismatch: $Purpose"
    }
    # Retry only the read, never repeat the write blindly.
    for ($i=1; $i -le 3; $i++) {
        try {
            Assert-WmiWeights -Records $VerifyWmi
            Assert-WmiAdmission -Records $admissionChanged
            break
        } catch {
            if ($i -eq 3) { throw }
            Start-Sleep -Seconds 2
        }
    }
    if ($Purpose -ne 'ROLLBACK') {
        foreach ($r in $admissionChanged) {
            if ($r.Allowed -eq 'No') {
                $State.DrainSince | Add-Member -NotePropertyName $r.Host -NotePropertyValue ([datetimeoffset]::UtcNow.ToString('o')) -Force
            } else { $State.DrainSince.PSObject.Properties.Remove($r.Host) }
        }
    }
    $State.Expected=@($verified.Records)
    $State.Pending=@()
    $State.Phase='Applied'
    $State.UpdatedUtc=[datetimeoffset]::UtcNow.ToString('o')
    Save-ActiveState $State
    Write-Event INFO "ACTIVE WRITE VERIFIED Purpose=$Purpose"
}

function Invoke-ActiveRollback {
    param($State)
    if ($State.Phase -eq 'Restored') {
        Write-Event INFO 'State already restored.'
        return
    }
    Assert-LegacyTaskDisabled
    if ($State.Broker -ne $cfg.Broker -or $State.Collection -ne $cfg.Collection -or
        $State.Version -ne '0.09' -or @($State.Baseline).Count -eq 0) {
        throw 'State identity mismatch; manual recovery required.'
    }
    $snap=Get-ActiveSnapshot
    # Recovery after a crash/partial apply: only known pre/post weights allowed,
    # including mixed results. Membership, session limits and admission must match.
    if (-not (Test-ActiveSnapshot -Actual $snap.Records -Expected @($State.Expected) -Alternate @($State.Pending))) {
        Write-Event ERROR 'ROLLBACK CONFLICT: outside configuration change; no write performed.'
        throw 'Rollback refused: external drift. Review State.json and live configuration.'
    }
    $baseline=@($State.Baseline)
    if (-not (Test-ActiveSnapshot -Actual $snap.Records -Expected $baseline)) {
        # Record currently observed mixed state as the pre-write side of rollback.
        $State.Expected=@($snap.Records)
        Invoke-VerifiedWeightWrite -State $State -Snapshot $snap -Desired $baseline -Purpose 'ROLLBACK' -VerifyWmi $baseline
    } else {
        Assert-WmiWeights -Records $baseline
    }
    Assert-WmiAdmission -Records $baseline
    $State.DrainSince=[pscustomobject]@{}
    $State.Expected=$baseline
    $State.Pending=@()
    $State.Phase='Restored'
    $State.UpdatedUtc=[datetimeoffset]::UtcNow.ToString('o')
    Save-ActiveState $State
    Write-Event INFO 'ROLLBACK VERIFIED: baseline restored.'
}

function Invoke-ActiveWeightPlan {
    param([object[]]$Rows,$State,[datetimeoffset]$Now)
    Assert-LegacyTaskDisabled
    # Direct read, not cached broker data. No changes on unexplained drift.
    $snap=Get-ActiveSnapshot
    if (-not (Test-ActiveSnapshot -Actual $snap.Records -Expected @($State.Expected))) {
        throw 'ACTIVE CONFLICT: observed collection differs from last verified state.'
    }
    $map=@{}
    foreach ($r in $Rows) { $map[$r.Host]=$r }
    $guard='OK'
    if ($Rows.Count -ne $snap.Records.Count -or $map.Count -ne $Rows.Count) { $guard='MEMBERSHIP_MISMATCH' }
    foreach ($s in $snap.Records) {
        if (-not $map.ContainsKey($s.Host)) { $guard='MEMBERSHIP_MISMATCH'; continue }
        $r=$map[$s.Host]
        if ($r.Status -ne 'OK' -or -not $r.BrokerFresh -or
            $r.BrokerAgeSeconds -gt $cfg.PolicyMaxBrokerAgeSeconds -or
            $null -eq $r.Cpu -or $null -eq $r.CpuAvgShort -or -not $r.ReadyShort -or
            $null -eq $r.CpuAvgLong -or -not $r.ReadyLong -or
            [string]::IsNullOrWhiteSpace($r.CpuSampleUtc) -or
            $r.Cpu -lt 0 -or $r.Cpu -gt 100 -or
            $r.CpuAvgShort -lt 0 -or $r.CpuAvgShort -gt 100 -or
            $r.CpuAvgLong -lt 0 -or $r.CpuAvgLong -gt 100) {
            $guard='INCOMPLETE_OR_WARMUP'; continue
        }
        $age=([datetimeoffset]::UtcNow - [datetimeoffset]::Parse($r.CpuSampleUtc)).TotalSeconds
        if ($age -lt 0 -or $age -gt (2 * $cfg.PollSeconds)) { $guard='STALE_SAMPLE'; continue }
    }
    if (-not (Get-Variable -Name RdsWeightPolicyMemory -Scope Global -ErrorAction SilentlyContinue) -or
        -not (Get-Variable -Name RdsWeightPolicyRun -Scope Global -ErrorAction SilentlyContinue) -or
        $global:RdsWeightPolicyRun -ne $runId) {
        $global:RdsWeightPolicyMemory=New-WeightPolicyMemory
        $global:RdsWeightPolicyRun=$runId
    }
    $memory=$global:RdsWeightPolicyMemory
    $plan=$null; $candidates=@(); $drain=$null
    if ($guard -eq 'OK') {
        # Legacy weights-only mode remains available without the explicit drain switch.
        if ($cfg.PSObject.Properties['EnableActiveDrain'] -and $cfg.EnableActiveDrain) {
            $drain=Get-ActiveDrainPlan -Records $snap.Records -Baseline @($State.Baseline) -Rows $map -DrainSince $State.DrainSince -Config $cfg -Now $Now
        }
        $candidates=@(foreach ($s in $snap.Records) {
            $r=$map[$s.Host]
            [pscustomobject]@{Host=$s.Host;Cpu=$r.Cpu;CpuAvgShort=$r.CpuAvgShort;CpuAvgLong=$r.CpuAvgLong
                CurrentWeight=$s.Weight;Eligible=($s.Allowed -eq 'Yes' -and ($null -eq $drain -or $drain.Allowed[$s.Host] -eq 'Yes'))}
        })
        if (@($candidates | Where-Object Eligible).Count -lt $cfg.MinHealthyOpen) { $guard='INSUFFICIENT_OPEN_HOSTS' }
        else { $plan=Get-WeightPolicy -Candidates $candidates -Config $cfg -Memory $memory -Now $Now }
    }
    if ($null -eq $plan) { $memory.ExitCount=0; $memory.LastPlan=$null }
    $desired=@(); $decisions=@()
    $fullWeight=$null; $fullShortfall=$null; $preferred=$null
    $policyMode=$memory.Mode
    if ($null -ne $plan) {
        $policyMode=$plan.Mode; $fullWeight=$plan.HealthyFullWeight
        $fullShortfall=$plan.FullWeightShortfall; $preferred=$plan.PreferredCount
    }
    $closed=@($snap.Records | Where-Object Allowed -ne 'Yes').Count
    foreach ($s in $snap.Records) {
        $r=$map[$s.Host]; $w=$s.Weight; $reason=$guard; $cpu=$null
        if ($null -ne $r) { $cpu=$r.CpuAvgShort }
        if ($s.Allowed -ne 'Yes') { $reason='EXTERNAL_ADMISSION_STATE'; if ($null -ne $drain -and $State.DrainSince.PSObject.Properties[$s.Host]) { $reason='OWNED_DRAIN_HOLD' } }
        elseif ($null -ne $plan) { $w=$plan.Weights[$s.Host]; $reason=$plan.Reasons[$s.Host] }
        $allowed=$s.Allowed
        if ($null -ne $drain) {
            $allowed=$drain.Allowed[$s.Host]
            if ($drain.Reasons.ContainsKey($s.Host)) { $reason=$drain.Reasons[$s.Host] }
            if ($allowed -ne $s.Allowed) { $w=$cfg.ActiveMinWeight }
        }
        $desired += [pscustomobject]@{Host=$s.Host;Weight=[int]$w;SessionLimit=$s.SessionLimit;Allowed=$allowed}
        $decisions += [pscustomobject][ordered]@{
            Utc=$Now.ToString('o'); RunId=$runId; Cycle=$cycle; Host=$s.Host; CpuAvgShort=$cpu
            ActualWeight=$s.Weight; ProposedWeight=$w; ActualAllowed=$s.Allowed; ProposedAllowed=$allowed
            Action=if ($allowed -ne $s.Allowed) {'PROPOSE_ADMISSION'} elseif ($w -ne $s.Weight) {'PROPOSE_WEIGHT'} else {'HOLD'}; Reason=$reason
            Guard=$guard; HealthyFullWeight=$fullWeight; FullWeightShortfall=$fullShortfall; ClosedHosts=$closed; ProposedClosedHosts=if ($null -ne $drain) {$drain.ClosedCount} else {$closed}
            PolicyMode=$policyMode; PreferredCount=$preferred
        }
    }
    $decisionPath=Join-Path $logDir ('ActiveDecisions-{0}.csv' -f ([datetime]::Now.ToString('yyyy-MM-dd')))
    Export-ResilientCsv -Path $decisionPath -Rows $decisions
    $changed=@($decisions | Where-Object Action -ne 'HOLD')
    Write-Event INFO "ACTIVE PLAN Cycle=$cycle Proposals=$($changed.Count) Guard=$guard HealthyFullWeight=$fullWeight FullWeightShortfall=$fullShortfall Closed=$closed PolicyMode=$policyMode PreferredCount=$preferred"
    if ($script:RdsLogUnavailable) { throw 'Audit unavailable; no active write.' }
    if ($changed.Count -eq 0) {
        if ($null -ne $plan) {
            if ($memory.Mode -ne $plan.Mode) { Write-Event WARN "ACTIVE POLICY TRANSITION $($memory.Mode) -> $($plan.Mode)" }
            Complete-WeightPolicy -Memory $memory -Plan $plan -Candidates $candidates -Now $Now
        }
        return 'NO_WRITE'
    }
    # Re-read collection before journaling/writing: no stale typed objects.
    $snap=Get-ActiveSnapshot
    if (-not (Test-ActiveSnapshot -Actual $snap.Records -Expected @($State.Expected))) {
        throw 'ACTIVE CONFLICT: collection changed before write.'
    }
    # Recheck STOP and freshness immediately before journaling/writing.
    if (Test-Path -LiteralPath $activeStopPath) { Write-Event WARN 'STOP requested; write skipped.'; return 'STOP_SKIPPED' }
    foreach ($r in $Rows) {
        $age=([datetimeoffset]::UtcNow - [datetimeoffset]::Parse($r.CpuSampleUtc)).TotalSeconds
        if ($age -lt 0 -or $age -gt (2 * $cfg.PollSeconds)) {
            $memory.ExitCount=0; $memory.LastPlan=$null
            Write-Event WARN 'Samples expired before write; plan skipped.'
            return 'STALE_SKIPPED'
        }
    }
    $changedNames=@($changed | ForEach-Object Host)
    $changedRecords=@($desired | Where-Object Host -in $changedNames)
    foreach ($x in $changed) { Write-Event INFO "ACTIVE PROPOSAL $($x.Host) $($x.ActualWeight) -> $($x.ProposedWeight) Admission=$($x.ActualAllowed)->$($x.ProposedAllowed)" }
    Invoke-VerifiedWeightWrite -State $State -Snapshot $snap -Desired $desired -Purpose 'POLICY' -VerifyWmi $changedRecords
    if ($null -ne $plan) {
        # Record actual changes, including reopened hosts (floor, not promoted in same plan).
        foreach ($r in $desired) { $plan.Weights[$r.Host]=$r.Weight }
        if ($null -ne $drain) { foreach ($n in $drain.Opened) { $memory.Changed[$n]=[datetimeoffset]::UtcNow } }
        if ($memory.Mode -ne $plan.Mode) { Write-Event WARN "ACTIVE POLICY TRANSITION $($memory.Mode) -> $($plan.Mode)" }
        Complete-WeightPolicy -Memory $memory -Plan $plan -Candidates $candidates -Now ([datetimeoffset]::UtcNow)
    }
    return 'VERIFIED'
}
