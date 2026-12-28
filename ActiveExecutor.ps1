# The main runspace owns the process mutex. This single worker owns plan
# journal mutation only while in flight. Its log is separate to avoid racing
# Add-Content against the main runspace.
$activeExecutorCode = {
    param([string]$PayloadJson)
    Set-StrictMode -Version 2.0
    $ErrorActionPreference='Stop'
    $executionTimer=[System.Diagnostics.Stopwatch]::StartNew()
    $job=ConvertFrom-Json -InputObject $PayloadJson
    $cfg=$job.Config
    $runId=[string]$job.RunId
    $cycle=[int]$job.Cycle
    $logDir=Join-Path $job.Root 'Logs'
    $activeStatePath=Join-Path $job.Root 'State.json'
    $activeStopPath=Join-Path $job.Root 'STOP'
    . (Join-Path $job.Root 'SafeIO.ps1')
    $script:RdsLogUnavailable=$false
    function Write-Event {
        param([string]$Level,[string]$Message)
        $now=[datetimeoffset]::Now
        $line='{0} [{1}] Run={2} WriterCycle={3} {4}' -f $now.ToString('o'),$Level,$runId,$cycle,($Message -replace '[\r\n]+',' ')
        $path=Join-Path $logDir ('Writer-{0}.log' -f $now.ToString('yyyy-MM-dd'))
        if (-not (Write-ResilientLines $path @($line))) { $script:RdsLogUnavailable=$true }
    }
    try {
        . (Join-Path $job.Root 'DryRun.ps1')
        . (Join-Path $job.Root 'ActiveWeights.ps1')
        Import-Module RemoteDesktop -ErrorAction Stop
        if (Test-Path -LiteralPath $activeStopPath) {
            $outcome='STOP_SKIPPED'
            Write-Event INFO 'STOP present at writer entry; skipped.'
        } else {
            $state=Read-CurrentPilotState
            $outcome=Invoke-ActiveWeightPlan -Rows @($job.Rows) -State $state -Now ([datetimeoffset]::Parse($job.Now))
        }
        if ($script:RdsLogUnavailable) { throw 'Both writer audit destinations unavailable.' }
        [pscustomobject]@{ RunId=$runId; Cycle=$cycle; Outcome=$outcome; DurationSeconds=$executionTimer.Elapsed.TotalSeconds }
    } catch {
        Write-Event ERROR "Writer failure: $($_.Exception.Message)"
        throw
    }
}

function Receive-ActiveExecutor {
    param($Worker)
    $result=Receive-Worker -Worker $Worker
    if ($result.RunId -ne $runId -or $result.Cycle -ne $Worker.Cycle -or
        $result.Outcome -isnot [string] -or $result.Outcome -notin @('NO_WRITE','VERIFIED','STOP_SKIPPED','STALE_SKIPPED')) {
        throw 'Writer result identity or outcome unknown; safe rollback required.'
    }
    if ($result.DurationSeconds -ge $cfg.WriterWarnSeconds -and -not $Worker.TimeoutReported) {
        $Worker.TimeoutReported=$true
        Write-Event ERROR "WRITER OVERDUE Cycle=$($Worker.Cycle); completed beyond deadline"
    }
    Write-Event INFO "WRITER COMPLETE Cycle=$($result.Cycle) Outcome=$($result.Outcome) DurationSeconds=$([math]::Round($result.DurationSeconds,2))"
}

function Wait-ActiveExecutor {
    param($Worker)
    if ($null -eq $Worker -or $null -eq $Worker.Async) { return }
    # The RDS call has no safe cancellation guarantee. Do not run a rollback
    # concurrently with a possibly still-writing invocation.
    while (-not $Worker.Async.IsCompleted) {
        if (-not $Worker.TimeoutReported -and ($timer.Elapsed.TotalSeconds - $Worker.Started) -gt $cfg.WriterWarnSeconds) {
            $Worker.TimeoutReported=$true
            try { Write-Event ERROR "WRITER OVERDUE at shutdown Cycle=$($Worker.Cycle); waiting, not cancelling" } catch { }
        }
        try {
            Write-Heartbeat ([ordered]@{
                Version='0.09'; Mode=$Mode; RunId=$runId; Cycle=$cycle
                Utc=[datetimeoffset]::UtcNow.ToString('o'); State='Stopping'
                WriterBusy=$true; WriterCycle=$Worker.Cycle; WriterOverdue=$Worker.TimeoutReported
            })
        } catch { }
        [void]$Worker.Async.AsyncWaitHandle.WaitOne(1000)
    }
    Receive-ActiveExecutor -Worker $Worker
}
