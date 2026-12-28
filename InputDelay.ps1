# Separate read-only runspaces. No delay data enters the active CPU policy.
$inputDelayCode={
    param([string]$ComputerName,[int]$Timeout)
    $ErrorActionPreference='Stop'
    $status='OK'; $message=''; $values=@(); $session=$null; $instanceCount=0
    try {
        $session=New-CimSession -ComputerName $ComputerName -OperationTimeoutSec $Timeout
        $samples=@(Get-CimInstance -CimSession $session -ClassName Win32_PerfFormattedData_LSM_UserInputDelayperSession -OperationTimeoutSec $Timeout)
        $instanceCount=$samples.Count
        # Exclude Max/Average aggregate instances and any unrecognized instance.
        $individual=@($samples | Where-Object { [string]$_.Name -match '^\d+$' -and [string]$_.Name -ne '0' })
        foreach ($sample in $individual) {
            if ($null -eq $sample.CimInstanceProperties['MaxInputDelay'] -or $null -eq $sample.MaxInputDelay -or $sample.MaxInputDelay -lt 0) {
                throw 'Missing or invalid MaxInputDelay property.'
            }
            $values += [double]$sample.MaxInputDelay
        }
        if ($values.Count -eq 0) { $status='NO_SESSIONS'; if ($samples.Count -gt 0 -and $individual.Count -eq 0) { $status='NO_NUMERIC_SESSIONS' } }
    } catch { $status='UNAVAILABLE'; $message=$_.Exception.Message; $values=@() }
    finally { if ($null -ne $session) { Remove-CimSession -CimSession $session -ErrorAction SilentlyContinue } }
    $avg=$null; $max=$null; $p95=$null; $over100=$null; $over200=$null
    if ($values.Count -gt 0) {
        $sorted=@($values | Sort-Object)
        $avg=[math]::Round(($values | Measure-Object -Average).Average,2)
        $max=$sorted[-1]; $p95=$sorted[[int][math]::Ceiling($sorted.Count*0.95)-1]
        $over100=@($values | Where-Object {$_ -gt 100}).Count
        $over200=@($values | Where-Object {$_ -gt 200}).Count
    }
    [pscustomobject]@{Utc=[datetimeoffset]::UtcNow.ToString('o');Host=$ComputerName;Status=$status
        CounterInstances=$instanceCount;InputDelaySamples=$values.Count;InputDelayAvgMs=$avg;InputDelayMaxMs=$max;InputDelayP95Ms=$p95
        InputDelayOver100=$over100;InputDelayOver200=$over200;Error=$message}
}
