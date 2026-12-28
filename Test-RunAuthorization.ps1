#requires -Version 5.1
Set-StrictMode -Version 2.0
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'RunAuthorization.ps1')
function Check($Name,$Expected,[scriptblock]$Action) {
    $ok=$true
    try { & $Action } catch { $ok=$false }
    if ($ok -ne $Expected) { throw "FAIL: $Name" }
    Write-Host "PASS: $Name" -ForegroundColor Green
}
Check 'Monitor unlimited unchanged' $true { Assert-RunAuthorization Monitor 0 $false $false $false }
Check 'DryRun unlimited unchanged' $true { Assert-RunAuthorization DryRun 0 $false $false $false }
Check 'Finite pilot permitted' $true { Assert-RunAuthorization ActiveWeights 80 $true $true $false }
Check 'Finite pilot upper bound retained' $false { Assert-RunAuthorization ActiveWeights 241 $true $true $false }
Check 'Confirm required for finite pilot' $false { Assert-RunAuthorization ActiveWeights 80 $true $false $false }
Check 'Continuous requires explicit permission' $false { Assert-RunAuthorization ActiveWeights 0 $true $true $false }
Check 'Continuous requires explicit zero' $false { Assert-RunAuthorization ActiveWeights 0 $false $true $true }
Check 'Continuous still requires confirm' $false { Assert-RunAuthorization ActiveWeights 0 $true $false $true }
Check 'Explicit continuous authorized' $true { Assert-RunAuthorization ActiveWeights 0 $true $true $true }
Check 'Continuous switch rejected for finite pilot' $false { Assert-RunAuthorization ActiveWeights 80 $true $true $true }
Check 'Continuous switch rejected for Monitor' $false { Assert-RunAuthorization Monitor 0 $true $false $true }
Check 'Rollback confirm required' $false { Assert-RunAuthorization Rollback 0 $false $false $false }
Check 'Rollback authorization unchanged' $true { Assert-RunAuthorization Rollback 0 $false $true $false }
Write-Host 'ALL RUN AUTHORIZATION TESTS PASSED (NO RDS CALLS)' -ForegroundColor Green
