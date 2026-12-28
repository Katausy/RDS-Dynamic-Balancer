# Read-only launch authorization; no RDS calls.
function Assert-RunAuthorization {
    param([string]$Mode,[int]$Cycles,[bool]$CyclesExplicit,
          [bool]$Confirm,[bool]$Continuous)
    if ($Continuous -and ($Mode -ne 'ActiveWeights' -or -not $CyclesExplicit -or $Cycles -ne 0)) {
        throw '-AllowContinuousActiveWeights requires -Mode ActiveWeights and explicit -Cycles 0.'
    }
    if ($Mode -in @('ActiveWeights','Rollback') -and -not $Confirm) {
        throw 'Explicit -ConfirmActiveWeights is required.'
    }
    if ($Mode -eq 'ActiveWeights') {
        if ($Cycles -eq 0) {
            if (-not $Continuous -or -not $CyclesExplicit) {
                throw 'Continuous ActiveWeights requires explicit -Cycles 0 and -AllowContinuousActiveWeights.'
            }
        } elseif ($Cycles -lt 1 -or $Cycles -gt 240) {
            throw 'Finite ActiveWeights pilot requires 1..240 cycles.'
        }
    }
}
