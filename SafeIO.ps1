# Diagnostic output only. Never use these fallback files for transaction state.
function Invoke-IoRetry {
    param([scriptblock]$Operation)
    for ($attempt=0; $attempt -lt 5; $attempt++) {
        try { & $Operation; return }
        catch {
            if ($attempt -eq 4) { throw }
            Start-Sleep -Milliseconds (100 * ($attempt+1))
        }
    }
}
function Write-SharedLines {
    param([string]$Path,[string[]]$Lines,[switch]$Csv)
    # Retry opening only; a write failure might have already written bytes.
    $stream=$null
    for ($i=0; $i -lt 5; $i++) {
        try {
            $stream=[IO.File]::Open($Path,[IO.FileMode]::Append,[IO.FileAccess]::Write,[IO.FileShare]::Read)
            break
        } catch { if ($i -eq 4) { throw }; Start-Sleep -Milliseconds (100*($i+1)) }
    }
    try {
        $nonEmpty=$stream.Length -gt 0
        $writer=[IO.StreamWriter]::new($stream,[Text.UTF8Encoding]::new($true))
        try {
            for ($n=0; $n -lt $Lines.Count; $n++) {
                if ($Csv -and $nonEmpty -and $n -eq 0) { continue }
                $writer.WriteLine($Lines[$n])
            }
            $writer.Flush()
        } finally { $writer.Dispose() }
    } finally { $stream.Dispose() }
}
function Write-ResilientLines {
    param([string]$Path,[string[]]$Lines,[switch]$Csv)
    try { Write-SharedLines $Path $Lines -Csv:$Csv; return $true }
    catch {
        $cause=$_.Exception.Message
        $fallback=Join-Path ([IO.Path]::GetDirectoryName($Path)) ('Fallback-'+[IO.Path]::GetFileName($Path))
        try {
            Write-SharedLines $fallback $Lines -Csv:$Csv
            # Avoid recursive log calls, and do not write to the success stream.
            Write-Host "LOG FALLBACK: $Path : $cause" -ForegroundColor Yellow
            return $true
        } catch {
            Write-Host "LOG UNAVAILABLE: $Path : $cause ; fallback: $($_.Exception.Message)" -ForegroundColor Red
            return $false
        }
    }
}
function Export-ResilientCsv {
    param([string]$Path,[object[]]$Rows)
    if ($Rows.Count -eq 0) { return }
    $lines=@($Rows | ConvertTo-Csv -NoTypeInformation)
    if (-not (Write-ResilientLines $Path $lines -Csv)) { throw "Both CSV destinations unavailable: $Path" }
}
