#requires -Version 5.1
Set-StrictMode -Version 2.0
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Workers.ps1')
. (Join-Path $PSScriptRoot 'ActiveExecutor.ps1')
. (Join-Path $PSScriptRoot 'ActiveWeights.ps1')
$timer=[System.Diagnostics.Stopwatch]::StartNew()
$runId=[guid]::NewGuid().ToString('N')
$cycle=1
$Mode='ActiveWeights'
$cfg=[pscustomobject]@{Version='0.09';Broker='mock';Collection='mock';WriterWarnSeconds=60;MockFail=$false}
$root=Join-Path ([System.IO.Path]::GetTempPath()) ("RdsAsyncTest-"+$runId)
$activeStatePath=Join-Path $root 'State.json'
$activeStopPath=Join-Path $root 'STOP'
$worker=$null
$eventMessages=New-Object 'System.Collections.Generic.List[string]'
function Write-Event { param([string]$Level,[string]$Message) $eventMessages.Add("$Level $Message") }
function Write-Heartbeat { param($Object) }
function Assert-Test($Name,$Condition) {
    if (-not $Condition) { throw "FAIL: $Name" }
    Write-Host "PASS: $Name" -ForegroundColor Green
}
function Test-Throws {
    param([scriptblock]$Code)
    try { & $Code | Out-Null; return $false } catch { return $true }
}
function Make-Payload {
    [pscustomobject]@{
        Root=$root; Config=$cfg; Rows=@([pscustomobject]@{Host='mock01';Cpu=25})
        RunId=$runId; Cycle=$cycle; Now=[datetimeoffset]::UtcNow.ToString('o')
    } | ConvertTo-Json -Depth 8 -Compress
}
try {
    [void](New-Item -ItemType Directory -Path $root -Force)
    [void](New-Item -ItemType Directory -Path (Join-Path $root 'Logs') -Force)
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'SafeIO.ps1') -Destination $root
    # Stub files are intentionally outside the production directory.
    # A same-name function prevents any real import or RDS call in the fake worker.
    @'
function Import-Module { param($Name,$ErrorAction) }
'@ | Set-Content -LiteralPath (Join-Path $root 'DryRun.ps1') -Encoding UTF8
    @'
function Read-CurrentPilotState { [pscustomobject]@{Phase='Prepared'} }
function Invoke-ActiveWeightPlan {
    param([object[]]$Rows,$State,[datetimeoffset]$Now)
    if ($Rows.Count -ne 1 -or $Rows[0].Host -ne 'mock01' -or
        $Rows[0].Cpu -ne 25 -or $State.Phase -ne 'Prepared') { throw 'Mock payload incorrect' }
    # Signal entry, then wait on a file gate so overlap tests are deterministic.
    Set-Content -LiteralPath (Join-Path $job.Root 'entered') -Value 'yes'
    $deadline=[datetime]::UtcNow.AddSeconds(15)
    while (-not (Test-Path -LiteralPath (Join-Path $job.Root 'release'))) {
        if ([datetime]::UtcNow -gt $deadline) { throw 'Mock gate timeout' }
        Start-Sleep -Milliseconds 50
    }
    if ($cfg.MockFail) { throw 'Simulated writer error' }
    Set-Content -LiteralPath (Join-Path $job.Root 'finished') -Value 'yes'
    Write-Event INFO 'MOCK WRITE VERIFIED'
    return 'VERIFIED'
}
'@ | Set-Content -LiteralPath (Join-Path $root 'ActiveWeights.ps1') -Encoding UTF8

    $worker=New-Worker -Name 'TEST_WRITER'
    Start-Worker $worker $activeExecutorCode @((Make-Payload)) $cycle
    $limit=[datetime]::UtcNow.AddSeconds(10)
    while (-not (Test-Path -LiteralPath (Join-Path $root 'entered')) -and -not $worker.Async.IsCompleted -and [datetime]::UtcNow -lt $limit) {
        Start-Sleep -Milliseconds 25
    }
    Assert-Test 'Actual executor wrapper started asynchronously' ((Test-Path -LiteralPath (Join-Path $root 'entered')) -and -not $worker.Async.IsCompleted)
    Assert-Test 'Overlapping dispatch refused' (Test-Throws { Start-Worker $worker $activeExecutorCode @((Make-Payload)) $cycle })
    $ticks=0
    1..5 | ForEach-Object { $ticks++; Start-Sleep -Milliseconds 20 }
    Assert-Test 'Main loop can work during invocation' ($ticks -eq 5 -and -not $worker.Async.IsCompleted)
    Set-Content -LiteralPath $activeStopPath -Value 'STOP'
    Set-Content -LiteralPath (Join-Path $root 'release') -Value 'yes'
    Wait-ActiveExecutor -Worker $worker
    Assert-Test 'Shutdown joins writer before rollback can proceed' ($null -eq $worker.Async -and (Test-Path -LiteralPath (Join-Path $root 'finished')))
    Assert-Test 'Writer outcome verified in main log' (@($eventMessages | Where-Object { $_ -like '*Outcome=VERIFIED*' }).Count -eq 1)
    Assert-Test 'Writer has independent log' (@(Get-ChildItem (Join-Path $root 'Logs') -Filter 'Writer-*.log').Count -eq 1)

    Remove-Item -LiteralPath (Join-Path $root 'entered'),(Join-Path $root 'finished'),(Join-Path $root 'release')
    $cycle=2
    Start-Worker $worker $activeExecutorCode @((Make-Payload)) $cycle
    Wait-ActiveExecutor -Worker $worker
    Assert-Test 'STOP at worker entry skips action' (-not (Test-Path (Join-Path $root 'entered')) -and @($eventMessages|Where-Object {$_ -like '*Outcome=STOP_SKIPPED*'}).Count -eq 1)

    Remove-Item -LiteralPath $activeStopPath
    Set-Content -LiteralPath (Join-Path $root 'release') -Value 'yes'
    $cfg.MockFail=$true
    $cycle=3
    Start-Worker $worker $activeExecutorCode @((Make-Payload)) $cycle
    Assert-Test 'Worker error propagated to coordinator' (Test-Throws { Wait-ActiveExecutor -Worker $worker })
    Assert-Test 'Failed worker reaped before rollback' ($null -eq $worker.Async)

    $cfg.MockFail=$false
    $cfg.WriterWarnSeconds=0
    $cycle=4
    Start-Worker $worker $activeExecutorCode @((Make-Payload)) $cycle
    Wait-ActiveExecutor -Worker $worker
    Assert-Test 'Overdue completion detected and no invocation remains' ($worker.TimeoutReported -and $null -eq $worker.Async)
    $cfg.WriterWarnSeconds=60

    # Real journal reader test (no real files or RDS).
    $record=[pscustomobject]@{Host='mock01';Weight=100;SessionLimit=999999;Allowed='Yes'}
    $journal=[pscustomobject]@{Version='0.09';Broker='mock';Collection='mock';RunId=$runId
        Phase='Prepared';Baseline=@($record);Expected=@($record);Pending=@()}
    $journal | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $activeStatePath -Encoding UTF8
    Assert-Test 'Fresh journal accepted' ((Read-CurrentPilotState).Phase -eq 'Prepared')
    $journal.Phase='Pending';$journal.Pending=@($record)
    $journal | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $activeStatePath -Encoding UTF8
    Assert-Test 'Pending journal blocks next plan' (Test-Throws { Read-CurrentPilotState })
    Assert-Test 'Pending journal available to recovery' ((Read-CurrentPilotState -AllowPending).Phase -eq 'Pending')
    $journal.RunId='wrong'
    $journal | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $activeStatePath -Encoding UTF8
    Assert-Test 'Foreign journal rejected even for recovery' (Test-Throws { Read-CurrentPilotState -AllowPending })
    Write-Host 'ALL ASYNC EXECUTOR TESTS PASSED (NO RDS CALLS)' -ForegroundColor Green
} finally {
    if ($null -ne $worker) {
        if ($null -ne $worker.Async) {
            Set-Content -LiteralPath (Join-Path $root 'release') -Value 'yes'
            try { Wait-ActiveExecutor -Worker $worker } catch {}
        }
        if ($null -eq $worker.Async) { Close-Worker $worker }
    }
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
