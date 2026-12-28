#requires -Version 5.1
# Read-only probe on a single live RDSH. No collection modifications.
param([Parameter(Mandatory=$true)][string]$ComputerName)
$ErrorActionPreference='Stop'
$s=New-CimSession -ComputerName $ComputerName -OperationTimeoutSec 5
try {
    Get-CimInstance -CimSession $s -ClassName Win32_PerfFormattedData_LSM_UserInputDelayperSession -OperationTimeoutSec 5 |
        Select-Object Name,MaxInputDelay | Format-Table -AutoSize
} finally { Remove-CimSession $s }
. (Join-Path $PSScriptRoot 'InputDelay.ps1')
& $inputDelayCode $ComputerName 5 | Format-List
