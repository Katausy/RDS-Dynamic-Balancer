#requires -Version 5.1
Set-StrictMode -Version 2.0
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'ConfigValidation.ps1')
. (Join-Path $PSScriptRoot 'Setup.ps1')
function Check($Name,$Condition) {
    if (-not $Condition) { throw "FAIL: $Name" }
    Write-Host "PASS: $Name"
}
function Throws([scriptblock]$Code) { try { & $Code | Out-Null; return $false } catch { return $true } }
foreach ($n in @(2,3,4,5,10,15,20,50)) {
    $c=New-RecommendedConfig 'broker.example.com' 'Example' $n
    $cap=[math]::Floor($n*$c.ActiveMaxDrainPercent/100)
    Check "Safe topology $n" ($c.MinFullWeightHosts -ge 2 -and $c.MinFullWeightHosts -le $n -and $cap -le ($n-2) -and $c.ActiveMaxDrainPercent -le 50)
}
$c=New-RecommendedConfig 'broker.example.com' 'Example' 10
Check 'Ten hosts: reserve 2, active cap 20%' ($c.MinFullWeightHosts -eq 2 -and $c.ActiveMaxDrainPercent -eq 20)
Check 'One-host collection refused' (Throws { New-RecommendedConfig 'broker.example.com' 'Example' 1 })
$root=Join-Path ([IO.Path]::GetTempPath()) ('RdsSetupTest-'+[guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $root)
try {
    $path=Join-Path $root 'Config.json'
    Save-NewBalancerConfig $c $path
    $saved=Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    Check 'Saved config retains values' ($saved.Broker -eq 'broker.example.com' -and $saved.Collection -eq 'Example' -and $saved.ActiveMaxDrainPercent -eq 20)
    Check 'Existing config not overwritten' (Throws { Save-NewBalancerConfig $c $path })
    $c.ActiveReopenCpuPercent=100
    Check 'Invalid thresholds rejected' (Throws { Save-NewBalancerConfig $c (Join-Path $root 'bad.json') })
    Check 'No invalid file written' (-not (Test-Path (Join-Path $root 'bad.json')))
} finally { Remove-Item -LiteralPath $root -Recurse -Force }
Write-Host 'ALL SETUP TESTS PASSED (NO RDS CALLS)'
