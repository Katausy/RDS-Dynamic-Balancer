#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'Config.json'),
    [ValidateRange(0,1000000)][int]$Cycles = 0,
    [ValidateSet('Monitor','DryRun','ActiveWeights','Rollback')][string]$Mode = 'Monitor',
    [switch]$ConfirmActiveWeights,
    [switch]$AllowContinuousActiveWeights,
    [switch]$AllowActiveDrain
)
# v0.08: explicit finite or continuous ActiveWeights and rollback.
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Desktop') { throw 'Use Windows PowerShell 5.1 (Desktop).' }
$cyclesExplicit=$PSBoundParameters.ContainsKey('Cycles')
. (Join-Path $PSScriptRoot 'RunAuthorization.ps1')
Assert-RunAuthorization -Mode $Mode -Cycles $Cycles -CyclesExplicit $cyclesExplicit -Confirm ([bool]$ConfirmActiveWeights) -Continuous ([bool]$AllowContinuousActiveWeights)
$cfg = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
if ($AllowActiveDrain -and $Mode -ne 'ActiveWeights') { throw '-AllowActiveDrain requires ActiveWeights.' }
$cfg | Add-Member -NotePropertyName EnableActiveDrain -NotePropertyValue ([bool]$AllowActiveDrain) -Force
foreach ($key in @('ActiveDrainCpuPercent','ActiveReopenCpuPercent','ActiveMaxDrainPercent','InputDelayPollSeconds')) {
    $v=$cfg.$key
    if ($null -eq $v -or $v -isnot [ValueType] -or $v -lt 1 -or [math]::Floor($v) -ne $v) { throw "Invalid config: $key" }
}
if ($cfg.ActiveDrainCpuPercent -gt 100 -or $cfg.ActiveReopenCpuPercent -ge $cfg.ActiveDrainCpuPercent -or
    $cfg.ActiveMaxDrainPercent -gt 50 -or $cfg.InputDelayPollSeconds -lt $cfg.PollSeconds) { throw 'Invalid drain/delay configuration.' }
. (Join-Path $PSScriptRoot 'SafeIO.ps1')
. (Join-Path $PSScriptRoot 'InputDelay.ps1')
$script:RdsLogUnavailable=$false
$failed=$false
$delayWorkers=@{}
$nextDelay=0.0
foreach ($key in @('PollSeconds','BrokerPollSeconds','CimOperationTimeoutSeconds',
    'BatchBudgetSeconds','BrokerStartupTimeoutSeconds','HistorySeconds',
    'ShortWindowSeconds','LongWindowSeconds','RetentionDays')) {
    $v = $cfg.$key
    if ($null -eq $v -or $v -isnot [ValueType] -or $v -lt 1 -or [math]::Floor($v) -ne $v) {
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
        if ($null -eq $v -or $v -isnot [ValueType] -or $v -lt 1 -or [math]::Floor($v) -ne $v) {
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
    . (Join-Path $PSScriptRoot 'DryRun.ps1')
}
$activeStatePath = Join-Path $PSScriptRoot 'State.json'
$activeStopPath = Join-Path $PSScriptRoot 'STOP'
$activeState = $null
if ($Mode -in @('ActiveWeights','Rollback')) {
    if (-not $cfg.LegacyTaskName -or $cfg.ActiveMinWeight -notin @($cfg.WeightHot,$cfg.WeightHigh,$cfg.WeightMedium,$cfg.WeightNormal)) {
        throw 'Invalid active pilot configuration.'
    }
    if ($null -eq $cfg.WriterWarnSeconds -or $cfg.WriterWarnSeconds -isnot [ValueType] -or
        $cfg.WriterWarnSeconds -lt $cfg.PlanSeconds -or [math]::Floor($cfg.WriterWarnSeconds) -ne $cfg.WriterWarnSeconds) {
        throw 'Invalid WriterWarnSeconds.'
    }
    if ($Mode -eq 'ActiveWeights') {
        foreach ($key in @('WeightRecoverySeconds','DegradedExitPlans','DegradedPreferenceCpuPoints','DegradedMaxInstantCpuPercent')) {
            $v=$cfg.$key
            if ($null -eq $v -or $v -isnot [ValueType] -or $v -lt 1 -or [math]::Floor($v) -ne $v) { throw "Invalid active policy config: $key" }
        }
        if ($cfg.WeightRecoverySeconds -lt $cfg.PlanSeconds -or
            $cfg.DegradedExitPlans -lt 2 -or $cfg.DegradedPreferenceCpuPoints -gt 20 -or
            $cfg.DegradedMaxInstantCpuPercent -gt 100 -or $cfg.DegradedMaxInstantCpuPercent -lt $cfg.FullWeightReserveInstantCpuPercent -or
            $cfg.ActiveMinWeight -ne $cfg.WeightHigh -or $cfg.ActiveMinWeight -ge $cfg.WeightMedium) {
            throw 'Inconsistent degraded weight policy configuration.'
        }
    }
    . (Join-Path $PSScriptRoot 'ActiveWeights.ps1')
}
$shadow = @{}
$runId = [guid]::NewGuid().ToString('N')
$logDir = Join-Path $PSScriptRoot 'Logs'
$mutex = [System.Threading.Mutex]::new($false, 'Global\RDSDynamicBalancerMonitor')
$ownsMutex = $false
$workers = @{}
$brokerWorker = $null
$writerWorker = $null
$writerStop = $false
$cycle = 0
$timer = [System.Diagnostics.Stopwatch]::StartNew()
$brokerError = $null
$lastCleanup = ''

function Write-Event {
    param([string]$Level,[string]$Message)
    $now = [datetimeoffset]::Now
    $line = '{0} [{1}] Run={2} {3}' -f $now.ToString('o'),$Level,$runId,($Message -replace '[\r\n]+',' ')
    $path = Join-Path $logDir ('Events-{0}.log' -f $now.ToString('yyyy-MM-dd'))
    if (-not (Write-ResilientLines $path @($line))) { $script:RdsLogUnavailable=$true }
    Write-Host $line
}

. (Join-Path $PSScriptRoot 'Workers.ps1')
. (Join-Path $PSScriptRoot 'ActiveExecutor.ps1')

# One dedicated runspace per host, with a persistent CIM session.
$hostCode = {
    param([string]$ComputerName,[int]$Timeout)
    $ErrorActionPreference = 'Stop'
    $cpu = $null; $mem = $null; $cpuAt = $null
    $errors = New-Object 'System.Collections.Generic.List[string]'
    $reconnect = $false
    try {
        if (-not (Get-Variable -Name RdsMonitorCim -Scope Global -ErrorAction SilentlyContinue)) { $global:RdsMonitorCim = $null }
        if ($null -eq $global:RdsMonitorCim) {
            $global:RdsMonitorCim = New-CimSession -ComputerName $ComputerName -OperationTimeoutSec $Timeout -ErrorAction Stop
            $reconnect = $true
        }
        $session = $global:RdsMonitorCim
        try {
            $p = @(Get-CimInstance -CimSession $session -ClassName Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'" -OperationTimeoutSec $Timeout -ErrorAction Stop)
            if ($p.Count -ne 1 -or $null -eq $p[0].PercentProcessorTime -or
                $p[0].PercentProcessorTime -lt 0 -or $p[0].PercentProcessorTime -gt 100) {
                throw 'Invalid CPU sample.'
            }
            $cpu = [double]$p[0].PercentProcessorTime
            $cpuAt = [datetimeoffset]::UtcNow
        } catch { $errors.Add("CPU: $($_.Exception.Message)") }
        try {
            $m = @(Get-CimInstance -CimSession $session -ClassName Win32_PerfFormattedData_PerfOS_Memory -OperationTimeoutSec $Timeout -ErrorAction Stop)
            if ($m.Count -ne 1 -or $null -eq $m[0].AvailableMBytes -or $m[0].AvailableMBytes -lt 0) {
                throw 'Invalid memory sample.'
            }
            $mem = [double]$m[0].AvailableMBytes
        } catch { $errors.Add("RAM: $($_.Exception.Message)") }
    } catch { $errors.Add("CIM: $($_.Exception.Message)") }
    if ($errors.Count -gt 0 -and $null -ne $global:RdsMonitorCim) {
        $old = $global:RdsMonitorCim
        $global:RdsMonitorCim = $null
        Remove-CimSession -CimSession $old -ErrorAction SilentlyContinue
    }
    [pscustomobject]@{
        ComputerName=$ComputerName; Cpu=$cpu; CpuAt=$cpuAt; AvailableMB=$mem
        NewCimSession=$reconnect; ErrorText=($errors -join '; ')
        Completed=[datetimeoffset]::UtcNow
    }
}

# Broker read-only queries run separately from host sampling.
$brokerCode = {
    param([string]$Broker,[string]$Collection)
    $ErrorActionPreference = 'Stop'
    Import-Module RemoteDesktop -ErrorAction Stop
    $snapshotStart = [datetimeoffset]::UtcNow
    $hosts = @(Get-RDSessionHost -CollectionName $Collection -ConnectionBroker $Broker -ErrorAction Stop)
    $weights = @(Get-RDSessionCollectionConfiguration -CollectionName $Collection -ConnectionBroker $Broker -LoadBalancing -ErrorAction Stop)
    if ($hosts.Count -eq 0) { throw 'Collection returned no session hosts.' }
    $hostMap = @{}
    foreach ($h in $hosts) {
        if (-not $h.SessionHost -or $hostMap.ContainsKey($h.SessionHost)) { throw 'Invalid/duplicate session host.' }
        $hostMap[$h.SessionHost] = $h
    }
    $weightMap = @{}
    foreach ($w in $weights) {
        if (-not $w.SessionHost -or $weightMap.ContainsKey($w.SessionHost)) { throw 'Invalid/duplicate weight record.' }
        $weightMap[$w.SessionHost] = $w
    }
    foreach ($name in $hostMap.Keys) {
        if (-not $weightMap.ContainsKey($name) -or
            $null -eq $weightMap[$name].RelativeWeight -or $null -eq $weightMap[$name].SessionLimit) {
            throw "Incomplete load balancing state: $name"
        }
    }
    if ($weightMap.Count -ne $hostMap.Count) { throw 'Collection views disagree.' }
    $sessionMap = @{}
    $sessionError = $null
    try {
        foreach ($name in $hostMap.Keys) { $sessionMap[$name] = 0 }
        $sessions = @(Get-RDUserSession -CollectionName $Collection -ConnectionBroker $Broker -ErrorAction Stop)
        foreach ($s in $sessions) {
            $n = [string]$s.HostServer
            if (-not $sessionMap.ContainsKey($n)) {
                $candidates = @($hostMap.Keys | Where-Object { $_.Split('.')[0] -eq $n.Split('.')[0] })
                if ($candidates.Count -ne 1) { throw "Unknown session host: $n" }
                $n = $candidates[0]
            }
            $sessionMap[$n]++
        }
    } catch {
        $sessionError = $_.Exception.Message
        $sessionMap = @{}
    }
    $data = @{}
    foreach ($name in $hostMap.Keys) {
        $count = $null
        if ($sessionMap.ContainsKey($name)) { $count = $sessionMap[$name] }
        $data[$name] = [pscustomobject]@{
            Weight=$weightMap[$name].RelativeWeight
            SessionLimit=$weightMap[$name].SessionLimit
            NewConnectionAllowed=[string]$hostMap[$name].NewConnectionAllowed
            Sessions=$count
        }
    }
    [pscustomobject]@{ Hosts=$data; Timestamp=$snapshotStart; SessionError=$sessionError }
}

function Update-Membership {
    param($Snapshot)
    $names = @($Snapshot.Hosts.Keys | Sort-Object)
    foreach ($n in $names) {
        if (-not $workers.ContainsKey($n)) {
            $workers[$n] = New-Worker -Name $n
            Write-Event INFO "Host discovered: $n"
        }
    }
    foreach ($n in @($workers.Keys)) {
        if ($n -notin $names -and $null -eq $workers[$n].Async) {
            Close-Worker $workers[$n]
            $workers.Remove($n)
            Write-Event INFO "Host removed: $n"
        }
    }
    $names
}

function Get-Window {
    param($History,[int]$Seconds,[datetimeoffset]$Now)
    $samples = @($History | Where-Object { $_.At -ge $Now.AddSeconds(-$Seconds) -and $_.At -le $Now })
    $n = $samples.Count
    $avg = $null; $span = 0; $ready = $false
    if ($n -gt 0) {
        $avg = [math]::Round(($samples | Measure-Object Value -Average).Average,2)
        $span = ($samples[-1].At - $samples[0].At).TotalSeconds
        $minSamples = [math]::Ceiling($Seconds / $cfg.PollSeconds * $cfg.MinimumCoverage)
        $ready = ($n -ge $minSamples -and $span -ge ($Seconds * $cfg.MinimumCoverage) -and
                  ($Now - $samples[-1].At).TotalSeconds -le ($cfg.PollSeconds * 2))
    }
    [pscustomobject]@{ Average=$avg; Count=$n; SpanSeconds=[math]::Round($span,1); Ready=$ready }
}

function Write-Heartbeat {
    param($Object)
    $path = Join-Path $logDir 'Heartbeat.json'
    $temp = Join-Path $logDir ('Heartbeat-' + $runId + '.tmp')
    $backup = Join-Path $logDir ('Heartbeat-' + $runId + '.bak')
    Invoke-IoRetry { $Object | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $temp -Encoding UTF8 }
    Invoke-IoRetry {
        if ([System.IO.File]::Exists($path)) {
            $backup = Join-Path $logDir ('Heartbeat-' + $runId + '.bak')
            [System.IO.File]::Replace($temp,$path,$backup)
        } else { [System.IO.File]::Move($temp,$path) }
    }
    if ($backup -and (Test-Path -LiteralPath $backup)) { Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue }
}

try {
    try { $ownsMutex = $mutex.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $ownsMutex = $true }
    if (-not $ownsMutex) { throw 'Another monitor instance is running.' }
    [void](New-Item -ItemType Directory -Path $logDir -Force)
    Write-Event INFO ("v0.08 $Mode start; Cycles=$Cycles; ContinuousActiveWeights=$([bool]$AllowContinuousActiveWeights); Config=" + ($cfg | ConvertTo-Json -Compress))
    if ($Mode -in @('ActiveWeights','Rollback')) { Import-Module RemoteDesktop -ErrorAction Stop }
    if ($Mode -eq 'Rollback') {
        if (-not (Test-Path -LiteralPath $activeStatePath)) { throw 'State.json not found.' }
        $recovery = Get-Content -LiteralPath $activeStatePath -Raw | ConvertFrom-Json
        Invoke-ActiveRollback -State $recovery
        return
    }
    if ($Mode -eq 'ActiveWeights') {
        $activeState = Initialize-ActivePilot
        $writerWorker = New-Worker -Name 'ACTIVE_WRITER'
    }
    $brokerWorker = New-Worker -Name 'BROKER'
    Start-Worker $brokerWorker $brokerCode @($cfg.Broker,$cfg.Collection) 0
    if (-not $brokerWorker.Async.AsyncWaitHandle.WaitOne([int]$cfg.BrokerStartupTimeoutSeconds * 1000)) {
        throw 'Initial broker snapshot exceeded startup timeout.'
    }
    $brokerData = Receive-Worker $brokerWorker
    $lastBrokerOk = $brokerData.Timestamp
    $active = @(Update-Membership $brokerData)
    if ($brokerData.SessionError) { Write-Event WARN "Session counts unavailable: $($brokerData.SessionError)" }
    $nextCycle = $timer.Elapsed.TotalSeconds
    $nextBroker = $nextCycle + $cfg.BrokerPollSeconds
    $nextPlan = $nextCycle

    while ($Cycles -eq 0 -or $cycle -lt $Cycles) {
        if ($script:RdsLogUnavailable) { throw 'Both log destinations unavailable; stopping safely.' }
        if ($Mode -eq 'ActiveWeights' -and (Test-Path -LiteralPath $activeStopPath)) {
            Write-Event WARN 'STOP requested. Ending pilot and restoring baseline.'
            break
        }
        if ($Mode -eq 'ActiveWeights' -and $null -ne $writerWorker.Async) {
            if ($writerWorker.Async.IsCompleted) {
                Receive-ActiveExecutor -Worker $writerWorker
                if ($writerWorker.TimeoutReported -or $writerStop) { throw 'Writer exceeded warning deadline; ending pilot for safe rollback.' }
            } elseif (($timer.Elapsed.TotalSeconds - $writerWorker.Started) -gt $cfg.WriterWarnSeconds -and -not $writerWorker.TimeoutReported) {
                $writerWorker.TimeoutReported=$true
                $writerStop=$true
                Write-Event ERROR "WRITER OVERDUE Cycle=$($writerWorker.Cycle); polling continues; no new work; rollback after completion"
            }
        }
        $cycle++
        $batchStart = $timer.Elapsed.TotalSeconds
        $deadline = $batchStart + $cfg.BatchBudgetSeconds
        $current = @{}

        if ($null -ne $brokerWorker.Async -and $brokerWorker.Async.IsCompleted) {
            try {
                $fresh = Receive-Worker $brokerWorker
                $active = @(Update-Membership $fresh)
                $brokerData = $fresh
                $lastBrokerOk = $fresh.Timestamp
                $brokerError = $null
                if ($fresh.SessionError) { Write-Event WARN "Session counts unavailable: $($fresh.SessionError)" }
                Write-Event INFO "Broker refreshed: $($active.Count) hosts"
            } catch {
                $brokerError = $_.Exception.Message
                Write-Event ERROR "Broker refresh failed: $brokerError"
            }
        }
        if ($null -ne $brokerWorker.Async -and
            ($timer.Elapsed.TotalSeconds - $brokerWorker.Started) -gt $cfg.BrokerStartupTimeoutSeconds -and
            -not $brokerWorker.TimeoutReported) {
            $brokerWorker.TimeoutReported = $true
            $brokerError = 'Broker refresh overdue'
            Write-Event ERROR $brokerError
        }
        if (($nextCycle + 0.05) -ge $nextBroker -and $null -eq $brokerWorker.Async) {
            Start-Worker $brokerWorker $brokerCode @($cfg.Broker,$cfg.Collection) $cycle
            do { $nextBroker += $cfg.BrokerPollSeconds }
            while ($nextBroker -le $timer.Elapsed.TotalSeconds)
        }
        # Reap late results; never add them to a newer cycle's history.
        foreach ($n in @($workers.Keys)) {
            $w = $workers[$n]
            if ($null -ne $w.Async -and $w.Async.IsCompleted) {
                try { $null = Receive-Worker $w; Write-Event WARN "Discarded late result: $n" }
                catch { Write-Event WARN "Late worker error: $n : $($_.Exception.Message)" }
            }
            if ($n -notin $active -and $null -eq $w.Async) {
                Close-Worker $w
                $workers.Remove($n)
            }
        }
        foreach ($n in $active) {
            $w = $workers[$n]
            if ($null -ne $w.Async) { continue }
            try { Start-Worker $w $hostCode @($n,[int]$cfg.CimOperationTimeoutSeconds) $cycle }
            catch { Write-Event ERROR "Cannot start $n : $($_.Exception.Message)" }
        }

        # Common batch deadline. No overlapping per-host jobs.
        do {
            $pending = 0
            foreach ($n in $active) {
                $w = $workers[$n]
                if ($null -eq $w.Async -or $w.Cycle -ne $cycle) { continue }
                if ($w.Async.IsCompleted) {
                    try { $current[$n] = Receive-Worker $w }
                    catch { Write-Event ERROR "Worker $n : $($_.Exception.Message)" }
                } else { $pending++ }
            }
            if ($pending -gt 0 -and $timer.Elapsed.TotalSeconds -lt $deadline) {
                Start-Sleep -Milliseconds 100
            }
        } while ($pending -gt 0 -and $timer.Elapsed.TotalSeconds -lt $deadline)

        $now = [datetimeoffset]::UtcNow
        $brokerAge = [math]::Round(($now - $lastBrokerOk).TotalSeconds,1)
        $brokerFresh = ($null -eq $brokerError -and $brokerAge -le (2 * $cfg.BrokerPollSeconds))
        $rows = foreach ($n in $active) {
            $w = $workers[$n]
            $cpu = $null; $ram = $null; $sampleAt = $null
            $status = 'NO_SAMPLE'; $message = 'No valid result within batch'
            if ($current.ContainsKey($n)) {
                $r = $current[$n]
                $cpu = $r.Cpu; $ram = $r.AvailableMB; $sampleAt = $r.CpuAt
                $message = $r.ErrorText
                if ($null -ne $cpu) {
                    $w.History += [pscustomobject]@{ At=$sampleAt; Value=$cpu }
                    $status = if ($message) { 'PARTIAL' } else { 'OK' }
                } else { $status = 'ERROR' }
                if ($r.NewCimSession) { Write-Event INFO "CIM session opened: $n" }
            } elseif ($null -ne $w.Async) {
                $status = if ($w.Cycle -eq $cycle) { 'TIMEOUT' } else { 'BUSY' }
            }
            if ($status -ne 'OK') { Write-Event WARN "$n $status $message" }
            $w.History = @($w.History | Where-Object { $_.At -ge $now.AddSeconds(-$cfg.HistorySeconds) })
            $short = Get-Window $w.History $cfg.ShortWindowSeconds $now
            $long = Get-Window $w.History $cfg.LongWindowSeconds $now
            $state = $brokerData.Hosts[$n]
            [pscustomobject][ordered]@{
                Utc=$now.ToString('o'); RunId=$runId; Cycle=$cycle; Host=$n
                Status=$status; Cpu=$cpu
                CpuSampleUtc=if ($null -ne $sampleAt) { $sampleAt.ToString('o') } else { $null }
                CpuAvgShort=$short.Average; SamplesShort=$short.Count; ReadyShort=$short.Ready
                CpuAvgLong=$long.Average; SamplesLong=$long.Count; ReadyLong=$long.Ready
                AvailableMB=$ram; Sessions=$state.Sessions
                Weight=$state.Weight; SessionLimit=$state.SessionLimit
                NewConnectionAllowed=$state.NewConnectionAllowed
                BrokerAgeSeconds=$brokerAge; BrokerFresh=$brokerFresh; Error=$message
            }
        }
        $rows = @($rows)
        $csv = Join-Path $logDir ('Metrics-{0}.csv' -f ([datetime]::Now.ToString('yyyy-MM-dd')))
        Export-ResilientCsv -Path $csv -Rows $rows
        # Independently collect delay telemetry once per minute; never wait for it.
        $delayResults=@()
        foreach ($n in @($delayWorkers.Keys)) {
            $dw=$delayWorkers[$n]
            if ($null -ne $dw.Async -and $dw.Async.IsCompleted) {
                try {
                    $result=Receive-Worker $dw
                    $delayResults += $result | Select-Object *,@{N='RunId';E={$runId}},@{N='DispatchCycle';E={$dw.Cycle}}
                } catch { Write-Event WARN "InputDelay worker $n : $($_.Exception.Message)" }
            }
            if ($n -notin $active -and $null -eq $dw.Async) { Close-Worker $dw; $delayWorkers.Remove($n) }
        }
        if ($delayResults.Count -gt 0) {
            $delayPath=Join-Path $logDir ('InputDelay-{0}.csv' -f ([datetime]::Now.ToString('yyyy-MM-dd')))
            # Optional measurement must not influence CPU balancing even on unavailable counters.
            try { Export-ResilientCsv -Path $delayPath -Rows $delayResults }
            catch { Write-Event WARN "InputDelay CSV: $($_.Exception.Message)" }
        }
        if ($timer.Elapsed.TotalSeconds -ge $nextDelay) {
            $nextDelay=$timer.Elapsed.TotalSeconds+$cfg.InputDelayPollSeconds
            foreach ($n in $active) {
                try {
                    if (-not $delayWorkers.ContainsKey($n)) { $delayWorkers[$n]=New-Worker -Name "DELAY-$n" }
                    $dw=$delayWorkers[$n]
                    if ($null -eq $dw.Async) { Start-Worker $dw $inputDelayCode @($n,[int]$cfg.CimOperationTimeoutSeconds) $cycle }
                } catch { Write-Event WARN "InputDelay dispatch $n : $($_.Exception.Message)" }
            }
        }
        if ($Mode -eq 'DryRun' -and ($nextCycle + 0.05) -ge $nextPlan) {
            $plan = @(Get-DryRunPlan -Rows $rows -Shadow $shadow -Config $cfg -Now $now)
            $planPath = Join-Path $logDir ('Decisions-{0}.csv' -f ([datetime]::Now.ToString('yyyy-MM-dd')))
            $decisionRows=@($plan | Select-Object @{N='Utc';E={$now.ToString('o')}},@{N='RunId';E={$runId}},@{N='Cycle';E={$cycle}},*)
            Export-ResilientCsv -Path $planPath -Rows $decisionRows
            $changes = @($plan | Where-Object Action -ne 'HOLD')
            Write-Event INFO "DRYRUN Cycle=$cycle Proposals=$($changes.Count) Guard=$($plan[0].Guard) HealthyFullWeight=$($plan[0].HealthyFullWeight) FullWeightShortfall=$($plan[0].FullWeightShortfall) Closed=$($plan[0].ClosedHosts)"
            if ($plan[0].FullWeightShortfall -gt 0) { Write-Event WARN "DRYRUN FULL_WEIGHT_RESERVE_UNAVAILABLE Shortfall=$($plan[0].FullWeightShortfall)" }
            if (@($plan | Where-Object Reason -eq 'INSUFFICIENT_HEALTHY_RESERVE').Count -gt 0) {
                Write-Event WARN 'DRYRUN INSUFFICIENT_HEALTHY_RESERVE; no new drain or ordinary weight changes'
            }
            $plan | Select-Object Host,CpuAvgShort,ActualWeight,ShadowWeightAfter,ActualAllowed,ShadowAllowedAfter,Action,Reason |
                Format-Table -AutoSize | Out-Host
            do { $nextPlan += $cfg.PlanSeconds }
            while ($nextPlan -le $timer.Elapsed.TotalSeconds)
        }
        if ($Mode -eq 'ActiveWeights' -and ($nextCycle + 0.05) -ge $nextPlan) {
            if ($script:RdsLogUnavailable) { throw 'Audit unavailable before dispatch.' }
            if ($null -ne $writerWorker.Async -or $writerStop) {
                Write-Event INFO "ACTIVE PLAN SKIPPED Cycle=$cycle Guard=WRITER_BUSY_OR_STOPPING; no queued plan"
            } elseif (Test-Path -LiteralPath $activeStopPath) {
                Write-Event WARN "ACTIVE PLAN SKIPPED Cycle=$cycle Guard=STOP_REQUESTED"
            } else {
                # Send only immutable JSON copies, never the main runspace's mutable state.
                $payload=[pscustomobject]@{
                    Root=$PSScriptRoot; Config=$cfg; Rows=@($rows)
                    RunId=$runId; Cycle=$cycle; Now=$now.ToString('o')
                } | ConvertTo-Json -Depth 8 -Compress
                Start-Worker $writerWorker $activeExecutorCode @($payload) $cycle
                Write-Event INFO "WRITER DISPATCH Cycle=$cycle"
            }
            do { $nextPlan += $cfg.PlanSeconds }
            while ($nextPlan -le $timer.Elapsed.TotalSeconds)
        }
        $valid = @($rows | Where-Object { $null -ne $_.Cpu })
        $max = $null; $avg = $null
        if ($valid.Count -gt 0) {
            $max = ($valid | Measure-Object Cpu -Maximum).Maximum
            $avg = [math]::Round(($valid | Measure-Object Cpu -Average).Average,2)
        }
        $hot = @($rows | Where-Object { $_.ReadyShort -and $null -ne $_.CpuAvgShort -and $_.CpuAvgShort -ge $cfg.CpuHighPercent }).Count
        $duration = [math]::Round($timer.Elapsed.TotalSeconds - $batchStart,2)
        Write-Event INFO "Cycle=$cycle Hosts=$($rows.Count) ValidCPU=$($valid.Count) CPUavg=$avg CPUmax=$max ReadyHot=$hot BrokerFresh=$brokerFresh Duration=$duration sec"
        $rows | Select-Object Host,Status,Cpu,CpuAvgShort,CpuAvgLong,AvailableMB,Sessions,Weight,NewConnectionAllowed | Format-Table -AutoSize | Out-Host
        Write-Heartbeat ([ordered]@{
            Version='0.08'; Mode=$Mode; RunId=$runId; Cycle=$cycle
            Utc=([datetimeoffset]::UtcNow.ToString('o')); State='Running'
            Hosts=$rows.Count; ValidCPU=$valid.Count; BrokerFresh=$brokerFresh
            LastBrokerSuccessUtc=$lastBrokerOk.ToString('o'); DurationSeconds=$duration
            WriterBusy=($null -ne $writerWorker -and $null -ne $writerWorker.Async)
            WriterCycle=if ($null -ne $writerWorker -and $null -ne $writerWorker.Async) { $writerWorker.Cycle } else { $null }
            WriterOverdue=$writerStop
        })
        $today = [datetime]::Now.ToString('yyyy-MM-dd')
        if ($lastCleanup -ne $today) {
            $lastCleanup = $today
            try {
                Get-ChildItem -LiteralPath $logDir -File |
                    Where-Object { $_.Name -match '^(?:Fallback-)?((?:Events|Writer)-\d{4}-\d{2}-\d{2}\.log|(?:Metrics|Decisions|ActiveDecisions|InputDelay)-\d{4}-\d{2}-\d{2}\.csv)$' -and
                        $_.LastWriteTimeUtc -lt [datetime]::UtcNow.AddDays(-$cfg.RetentionDays) } |
                    Remove-Item -ErrorAction Stop
            } catch { Write-Event WARN "Log retention: $($_.Exception.Message)" }
        }
        if ($Cycles -gt 0 -and $cycle -ge $Cycles) { break }
        $nextCycle += $cfg.PollSeconds
        if ($nextCycle -lt $timer.Elapsed.TotalSeconds) {
            Write-Event WARN "Cycle overrun; skipping missed schedule slots"
            $nextCycle = $timer.Elapsed.TotalSeconds + $cfg.PollSeconds
        }
        $sleepMs = [math]::Max(0,[math]::Floor(($nextCycle - $timer.Elapsed.TotalSeconds) * 1000))
        Start-Sleep -Milliseconds ([int]$sleepMs)
    }
    if ($Mode -eq 'ActiveWeights') {
        # No rollback until the writer has finished invocation and read-back.
        Wait-ActiveExecutor -Worker $writerWorker
        if ($writerStop -or $writerWorker.TimeoutReported) { throw 'Writer exceeded warning deadline; safe rollback required.' }
        $activeState = Read-CurrentPilotState -AllowPending
        Invoke-ActiveRollback -State $activeState
    }
    Write-Event INFO "$Mode complete: cycles=$cycle"
    Write-Heartbeat ([ordered]@{
        Version='0.08'; Mode=$Mode; RunId=$runId; Cycle=$cycle
        Utc=([datetimeoffset]::UtcNow.ToString('o')); State='Completed'
    })
} catch {
    $failed=$true
    if ($ownsMutex -and (Test-Path -LiteralPath $logDir)) { Write-Event ERROR "Fatal: $($_.Exception.Message)" }
    throw
} finally {
    try {
        try {
            if ($Mode -eq 'ActiveWeights' -and $null -ne $activeState) {
                # Even on worker errors, load the durable journal, not a stale memory copy.
                try { Wait-ActiveExecutor -Worker $writerWorker }
                catch { Write-Event ERROR "WRITER FAILED: $($_.Exception.Message)" }
                if ($null -ne $writerWorker -and $null -ne $writerWorker.Async) {
                    throw 'Writer still active; rollback refused until writer has terminated.'
                }
                $activeState = Read-CurrentPilotState -AllowPending
                if ($activeState.Phase -ne 'Restored') { Invoke-ActiveRollback -State $activeState }
            }
        } finally {
            # Never call generic Close-Worker/Stop on an in-flight writer.
            if ($null -ne $writerWorker -and $null -eq $writerWorker.Async) { Close-Worker $writerWorker }
            foreach ($n in @($delayWorkers.Keys)) { try { Close-Worker $delayWorkers[$n] } catch { Write-Host "Delay cleanup: $($_.Exception.Message)" } }
            foreach ($n in @($workers.Keys)) { Close-Worker $workers[$n] }
            Close-Worker $brokerWorker
        }
    } catch {
        $failed=$true
        if ($ownsMutex) { Write-Event ERROR "Cleanup failure: $($_.Exception.Message)" }
        throw
    } finally {
        if ($ownsMutex -and $failed) {
            try {
                $phase='Unknown'
                if ($Mode -in @('ActiveWeights','Rollback') -and (Test-Path -LiteralPath $activeStatePath)) {
                    $phase=(Get-Content -LiteralPath $activeStatePath -Raw | ConvertFrom-Json).Phase
                }
                Write-Heartbeat ([ordered]@{Version='0.08';Mode=$Mode;RunId=$runId;Cycle=$cycle;Utc=[datetimeoffset]::UtcNow.ToString('o');State='Failed';JournalPhase=$phase})
            } catch { Write-Host "Final heartbeat failed: $($_.Exception.Message)" }
        }
        if ($ownsMutex) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}
