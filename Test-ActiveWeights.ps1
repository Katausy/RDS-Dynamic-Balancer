#requires -Version 5.1
Set-StrictMode -Version 2.0
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'ActiveWeights.ps1')
. (Join-Path $PSScriptRoot 'DryRun.ps1')
$cfg=Get-Content (Join-Path $PSScriptRoot 'Config.example.json') -Raw | ConvertFrom-Json
function Record($Name,$Weight,$Limit=999999,$Allowed='Yes') {
    [pscustomobject]@{Host=$Name;Weight=$Weight;SessionLimit=$Limit;Allowed=$Allowed}
}
function Assert-Test($Name,$Condition) {
    if (-not $Condition) { throw "FAIL: $Name" }
    Write-Host "PASS: $Name"
}
$before=@((Record a 100),(Record b 75))
$after=@((Record a 30),(Record b 100))
$mixed=@((Record a 30),(Record b 75))
Assert-Test 'Exact snapshot' (Test-ActiveSnapshot $before $before)
Assert-Test 'Order independent' (Test-ActiveSnapshot @($before[1],$before[0]) $before)
Assert-Test 'Journal allows mixed pre/post weights' (Test-ActiveSnapshot $mixed $before $after)
Assert-Test 'Unexpected weight refused' (-not (Test-ActiveSnapshot @((Record a 95),(Record b 75)) $before $after))
Assert-Test 'Session limit drift refused' (-not (Test-ActiveSnapshot @((Record a 30 10),(Record b 75)) $before $after))
Assert-Test 'Admission drift refused' (-not (Test-ActiveSnapshot @((Record a 30 999999 No),(Record b 75)) $before $after))
Assert-Test 'Membership drift refused' (-not (Test-ActiveSnapshot @((Record a 30),(Record c 75)) $before $after))
Assert-Test 'Duplicate refused' (-not (Test-ActiveSnapshot @((Record a 30),(Record a 100)) $before $after))
Assert-Test 'Missing member refused' (-not (Test-ActiveSnapshot @((Record a 100)) $before))
Assert-Test 'Pilot weight floor' ([math]::Max($cfg.ActiveMinWeight,(Get-DesiredWeight -Cpu 88 -Current 100 -Config $cfg)) -eq 30)
Write-Host 'ALL ACTIVE SAFETY POLICY TESTS PASSED (NO RDS CALLS)'
