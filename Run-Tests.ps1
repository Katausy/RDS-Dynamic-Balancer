#requires -Version 5.1
Set-StrictMode -Version 2.0
$ErrorActionPreference='Stop'
if ($PSVersionTable.PSEdition -ne 'Desktop') { throw 'Use Windows PowerShell 5.1 (Desktop).' }
$exe=Join-Path $PSHOME 'powershell.exe'
$tests=@('Test-Setup.ps1','Test-DryRun.ps1','Test-ActiveWeights.ps1','Test-CollectionPolicy.ps1',
    'Test-AsyncExecutor.ps1','Test-RunAuthorization.ps1','Test-ActivePolicy.ps1','Test-ActiveDrain.ps1','Test-LogResilience.ps1')
foreach ($test in $tests) {
    Write-Host "=== $test ==="
    & $exe -NoProfile -NonInteractive -File (Join-Path $PSScriptRoot $test)
    if ($LASTEXITCODE -ne 0) { throw "Test failed: $test (exit $LASTEXITCODE)" }
}
Write-Host 'ALL OFFLINE TEST SUITES PASSED' -ForegroundColor Green
