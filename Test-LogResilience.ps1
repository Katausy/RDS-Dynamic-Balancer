#requires -Version 5.1
Set-StrictMode -Version 2.0
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'SafeIO.ps1')
function Check($Name,$Condition) {
    if (-not $Condition) { throw "FAIL: $Name" }
    Write-Host "PASS: $Name"
}
$root=Join-Path ([IO.Path]::GetTempPath()) ('RdsLogTest-'+[guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $root)
$primary=Join-Path $root 'Events.log'; $fallback=Join-Path $root 'Fallback-Events.log'
$a=$null;$b=$null
try {
    Check 'Normal log' (Write-ResilientLines $primary @('first'))
    $a=[IO.File]::Open($primary,'Open','ReadWrite','None')
    Check 'Exclusive primary lock triggers fallback' (Write-ResilientLines $primary @('second'))
    Check 'Fallback contains message' ((Get-Content $fallback -Raw) -match 'second')
    $b=[IO.File]::Open($fallback,'Open','ReadWrite','None')
    Check 'Both locked returns failure, does not throw' (-not (Write-ResilientLines $primary @('third')))
    $a.Dispose();$a=$null;$b.Dispose();$b=$null
    Check 'Primary recovers after unlock' (Write-ResilientLines $primary @('fourth'))
    $csv=Join-Path $root 'Metrics.csv'
    Export-ResilientCsv $csv @([pscustomobject]@{Cycle=1;Cpu=20})
    Export-ResilientCsv $csv @([pscustomobject]@{Cycle=2;Cpu=30})
    $data=@(Import-Csv $csv)
    Check 'CSV appends without duplicate header' ($data.Count -eq 2 -and $data[1].Cycle -eq '2')
    Write-Host 'ALL LOG RESILIENCE TESTS PASSED'
} finally {
    if ($null -ne $a) {$a.Dispose()}
    if ($null -ne $b) {$b.Dispose()}
    Remove-Item $root -Recurse -Force
}
