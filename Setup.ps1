# Configuration and read-only infrastructure discovery. No RDS setters.
function New-RecommendedConfig {
    param([string]$Broker,[string]$Collection,[ValidateRange(2,10000)][int]$HostCount,
          [string]$TemplatePath=(Join-Path $PSScriptRoot 'Config.example.json'))
    $config = Get-Content -LiteralPath $TemplatePath -Raw | ConvertFrom-Json
    $config.Broker=$Broker
    $config.Collection=$Collection
    $config.MinFullWeightHosts=[int][math]::Max(2,[math]::Ceiling($HostCount/5.0))
    $config.MinHealthyOpen=2
    # Active Drain uses the percentage cap, not the legacy DryRun count.
    $maxDrain=[int][math]::Min($HostCount-2,[math]::Max(1,[math]::Floor($HostCount/5.0)))
    $config.MaxDrainedHosts=[int][math]::Max(1,$maxDrain)
    $config.ActiveMaxDrainPercent=[int][math]::Max(1,[math]::Ceiling(100.0*$maxDrain/$HostCount))
    $config.LegacyTaskName=''
    Assert-BalancerConfig -cfg $config
    return $config
}

function Save-NewBalancerConfig {
    param($Config,[string]$Path)
    Assert-BalancerConfig -cfg $Config
    if (Test-Path -LiteralPath $Path) { throw "Configuration already exists: $Path. Review/edit it manually." }
    $parent=Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) { throw "Configuration directory does not exist: $parent" }
    $tmp=Join-Path $parent ('.rds-config-'+[guid]::NewGuid().ToString('N')+'.tmp')
    try {
        $json=$Config | ConvertTo-Json -Depth 5
        [IO.File]::WriteAllText($tmp,$json,(New-Object System.Text.UTF8Encoding($false)))
        # Move fails if another writer created the destination after our check.
        [IO.File]::Move($tmp,$Path)
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
    }
}

function Read-BalancerInteger {
    param([string]$Prompt,[int]$Default,[int]$Minimum,[int]$Maximum)
    while ($true) {
        $answer=Read-Host "$Prompt [$Default]"
        if ([string]::IsNullOrWhiteSpace($answer)) { return $Default }
        $value=0
        if ([int]::TryParse($answer,[ref]$value) -and $value -ge $Minimum -and $value -le $Maximum) { return $value }
        Write-Host "Enter an integer between $Minimum and $Maximum." -ForegroundColor Yellow
    }
}

function Get-BalancerCollectionHosts {
    param([string]$Broker,[string]$Collection)
    $members=@(Get-RDSessionHost -ConnectionBroker $Broker -CollectionName $Collection -ErrorAction Stop)
    if ($members.Count -eq 0) { throw 'No Session Hosts found in the selected collection.' }
    $seen=@{}
    foreach ($member in $members) {
        $name=[string]$member.SessionHost
        if ([string]::IsNullOrWhiteSpace($name) -or $seen.ContainsKey($name)) { throw 'Invalid or duplicate Session Host returned by broker.' }
        $seen[$name]=$true
    }
    return $members
}

function Invoke-BalancerCheck {
    param($Config)
    Import-Module RemoteDesktop -ErrorAction Stop
    $members=@(Get-BalancerCollectionHosts -Broker $Config.Broker -Collection $Config.Collection)
    $weights=@(Get-RDSessionCollectionConfiguration -ConnectionBroker $Config.Broker -CollectionName $Config.Collection -LoadBalancing -ErrorAction Stop)
    if ($members.Count -ne $weights.Count) { throw 'Broker host and weight views disagree.' }
    if ($members.Count -lt [math]::Max($Config.MinHealthyOpen,$Config.MinFullWeightHosts)) { throw 'Too few members for configured reserves.' }
    $weightMap=@{}
    foreach ($w in $weights) {
        if (-not $w.SessionHost -or $weightMap.ContainsKey($w.SessionHost) -or $null -eq $w.RelativeWeight -or $null -eq $w.SessionLimit) { throw 'Incomplete or duplicate broker weight record.' }
        $weightMap[$w.SessionHost]=$w
    }
    $failed=0
    Write-Host ("Discovered {0} Session Hosts." -f $members.Count)
    foreach ($member in ($members | Sort-Object SessionHost)) {
        $name=[string]$member.SessionHost
        $cim=$null
        try {
            if (-not $weightMap.ContainsKey($name)) { throw 'Weight record missing.' }
            $cim=New-CimSession -ComputerName $name -OperationTimeoutSec $Config.CimOperationTimeoutSeconds -ErrorAction Stop
            $cpu=@(Get-CimInstance -CimSession $cim -ClassName Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'" -OperationTimeoutSec $Config.CimOperationTimeoutSeconds -ErrorAction Stop)
            $ram=@(Get-CimInstance -CimSession $cim -ClassName Win32_PerfFormattedData_PerfOS_Memory -OperationTimeoutSec $Config.CimOperationTimeoutSeconds -ErrorAction Stop)
            $weight=@(Get-CimInstance -CimSession $cim -Namespace 'root\CIMV2\TerminalServices' -ClassName Win32_TSSessionDirectory -OperationTimeoutSec $Config.CimOperationTimeoutSeconds -ErrorAction Stop)
            $admission=@(Get-CimInstance -CimSession $cim -Namespace 'root\CIMV2\TerminalServices' -ClassName Win32_TerminalServiceSetting -OperationTimeoutSec $Config.CimOperationTimeoutSeconds -ErrorAction Stop)
            if ($cpu.Count -ne 1 -or $null -eq $cpu[0].PercentProcessorTime -or $cpu[0].PercentProcessorTime -lt 0 -or $cpu[0].PercentProcessorTime -gt 100 -or
                $ram.Count -ne 1 -or $null -eq $ram[0].AvailableMBytes -or $ram[0].AvailableMBytes -lt 0 -or
                $weight.Count -ne 1 -or $null -eq $weight[0].GetServerWeight -or $weight[0].GetServerWeight -ne $weightMap[$name].RelativeWeight) { throw 'CPU/RAM or broker/WMI weight check failed.' }
            $modes=@{Yes=0;NotUntilReboot=1;No=2}
            if (-not $modes.ContainsKey([string]$member.NewConnectionAllowed) -or $admission.Count -ne 1 -or $null -eq $admission[0].SessionBrokerDrainMode -or $admission[0].SessionBrokerDrainMode -ne $modes[[string]$member.NewConnectionAllowed]) { throw 'Broker/WMI admission mismatch.' }
            Write-Host ("OK {0}: CPU={1}% RAM available={2}MB Weight={3} Admission={4}" -f $name,$cpu[0].PercentProcessorTime,$ram[0].AvailableMBytes,$weightMap[$name].RelativeWeight,$member.NewConnectionAllowed)
        } catch {
            $failed++
            Write-Host ("FAIL {0}: {1}" -f $name,$_.Exception.Message) -ForegroundColor Red
        } finally {
            if ($null -ne $cim) { Remove-CimSession -CimSession $cim -ErrorAction SilentlyContinue }
        }
    }
    if ($failed -gt 0) { throw "$failed Session Host read-only checks failed. Correct access or connectivity before deployment." }
    if (@($weights | Where-Object RelativeWeight -ne $Config.WeightNormal).Count -gt 0) {
        Write-Host 'WARNING: not all initial weights equal WeightNormal; the active pilot will refuse to start.' -ForegroundColor Yellow
    }
    if (-not [string]::IsNullOrWhiteSpace($Config.LegacyTaskName)) {
        $task=@(Get-ScheduledTask -TaskName $Config.LegacyTaskName -ErrorAction Stop)
        if ($task.Count -ne 1 -or $task[0].State -ne 'Disabled') { throw 'Configured competing local scheduled task is not uniquely identified and disabled.' }
    }
    Write-Host 'Read-only checks passed. RDS write permissions are NOT verified; a supervised active pilot is required.' -ForegroundColor Green
}

function Invoke-BalancerSetup {
    param([string]$Path)
    if (Test-Path -LiteralPath $Path) { throw "Configuration already exists: $Path. Edit manually; setup will not overwrite it." }
    Import-Module RemoteDesktop -ErrorAction Stop
    $broker=(Read-Host 'Connection Broker FQDN').Trim()
    if ([string]::IsNullOrWhiteSpace($broker)) { throw 'Connection Broker is required.' }
    $collections=@(Get-RDSessionCollection -ConnectionBroker $broker -ErrorAction Stop | Sort-Object CollectionName)
    if ($collections.Count -eq 0) { throw 'No session collections found.' }
    for ($i=0;$i -lt $collections.Count;$i++) { Write-Host ("[{0}] {1}" -f ($i+1),$collections[$i].CollectionName) }
    $choice=Read-BalancerInteger 'Select collection' 1 1 $collections.Count
    $collection=[string]$collections[$choice-1].CollectionName
    $members=@(Get-BalancerCollectionHosts -Broker $broker -Collection $collection)
    if ($members.Count -lt 2) { throw 'At least two Session Hosts are required for balancing. No configuration saved.' }
    Write-Host ("Found {0} Session Hosts:" -f $members.Count)
    $members | Sort-Object SessionHost | ForEach-Object { Write-Host ("  {0}" -f $_.SessionHost) }
    $config=New-RecommendedConfig -Broker $broker -Collection $collection -HostCount $members.Count
    $config.MinFullWeightHosts=Read-BalancerInteger 'Minimum healthy full-weight hosts' $config.MinFullWeightHosts 2 $members.Count
    $config.ActiveMaxDrainPercent=Read-BalancerInteger 'Maximum active Drain percent' $config.ActiveMaxDrainPercent 1 50
    $config.MaxDrainedHosts=[int][math]::Max(1,[math]::Floor($members.Count*$config.ActiveMaxDrainPercent/100.0))
    $config.CpuHighPercent=Read-BalancerInteger 'CPU high threshold (%)' $config.CpuHighPercent 46 100
    $config.CpuLowPercent=Read-BalancerInteger 'CPU low threshold (%)' $config.CpuLowPercent 0 ($config.CpuHighPercent-1)
    $config.ActiveDrainCpuPercent=Read-BalancerInteger 'Active Drain CPU threshold (%)' $config.ActiveDrainCpuPercent 2 100
    $config.ActiveReopenCpuPercent=Read-BalancerInteger 'Active reopen CPU threshold (%)' ([math]::Min($config.ActiveReopenCpuPercent,$config.ActiveDrainCpuPercent-1)) 1 ($config.ActiveDrainCpuPercent-1)
    $config.LegacyTaskName=(Read-Host 'Existing competing scheduled task name (blank only if none)').Trim()
    Assert-BalancerConfig -cfg $config
    Write-Host ($config | ConvertTo-Json -Depth 4)
    Write-Host 'No automatic activation. Review all values and disable any competing controllers on every management machine.'
    Invoke-BalancerCheck -Config $config
    if ((Read-Host 'Save this configuration? Type YES to confirm') -cne 'YES') { Write-Host 'Cancelled; no file written.'; return }
    Save-NewBalancerConfig -Config $config -Path $Path
    Write-Host "Saved: $Path. Next run defaults to read-only legacy DryRun."
}
