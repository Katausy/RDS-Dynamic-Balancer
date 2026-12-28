# Shared runspace lifecycle. No RDS commands.
function New-Worker {
    param([string]$Name)
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ThreadOptions = 'ReuseThread'
    $rs.Open()
    [pscustomobject]@{
        Name=$Name; Runspace=$rs; PS=$null; Async=$null
        Cycle=0; Started=0.0; TimeoutReported=$false; History=@()
    }
}

function Start-Worker {
    param($Worker,[scriptblock]$Code,[object[]]$Arguments,[int]$CycleNumber)
    if ($null -ne $Worker.Async) { throw "Worker busy: $($Worker.Name)" }
    $p = [powershell]::Create()
    $p.Runspace = $Worker.Runspace
    try {
        [void]$p.AddScript($Code.ToString(),$false)
        foreach ($arg in $Arguments) { [void]$p.AddArgument($arg) }
        $Worker.PS = $p
        $Worker.Cycle = $CycleNumber
        $Worker.Started = $timer.Elapsed.TotalSeconds
        $Worker.TimeoutReported = $false
        $Worker.Async = $p.BeginInvoke()
    } catch {
        $p.Dispose()
        $Worker.PS = $null
        $Worker.Async = $null
        throw
    }
}

function Receive-Worker {
    param($Worker)
    if ($null -eq $Worker.Async -or -not $Worker.Async.IsCompleted) {
        throw "Worker not complete: $($Worker.Name)"
    }
    try {
        $output = @($Worker.PS.EndInvoke($Worker.Async))
        if ($Worker.PS.Streams.Error.Count -gt 0) { throw ($Worker.PS.Streams.Error[0].ToString()) }
        if ($output.Count -ne 1) { throw "Expected one result; got $($output.Count)." }
        $output[0]
    } finally {
        $Worker.PS.Dispose()
        $Worker.PS = $null
        $Worker.Async = $null
    }
}

function Close-Worker {
    param($Worker)
    if ($null -eq $Worker) { return }
    try {
        if ($null -ne $Worker.PS) {
            if (-not $Worker.Async.IsCompleted) { $Worker.PS.Stop() }
            $Worker.PS.Dispose()
        }
    } finally { $Worker.Runspace.Dispose() }
}

