RDS Dynamic Balancer v0.08 — Active Drain + Log resilience + Input Delay
Windows PowerShell 5.1 Desktop on broker.example.com, collection ExampleCollection.

NEW: -AllowActiveDrain (explicit opt-in, ActiveWeights only).
Without it the v0.07 weight policy remains active.
Drain: short CPU mean (180s) strictly >80; select hottest, max 1 new closure
per plan; total closed <= floor(member count * 50%), includes external closed
hosts. Keep at least MinHealthyOpen physically open. If all hosts hot, the
cap still applies; no artificial 100 weight. Existing external closed hosts
are never reopened; preexisting excess is not forcibly corrected.
Owned drain recovery: >=300s since verified closure, short AND current CPU
strictly below 60; reopen with weight 30. Next plans use normal reserve rules.
Both averaging windows must be ready and fresh; missing CPU freezes both.
Manual admission/weight/membership/limit drift during active run remains a
conflict, not an instruction to overwrite. Do not edit collection concurrently.
Set-RDSessionHost No (persistent drain, not logoff); check broker and WMI
SessionBrokerDrainMode (Yes=0, NotUntilReboot=1, No=2). Closed hosts remain
monitored. Existing sessions are not terminated. Verify reconnect manually
in the real farm before continuous use.
Journal: baseline, expected and pending now include admission, with owned
DrainSince dates committed only after verified writes. Partial pre/post field
mixtures are recoverable. Weights first, open before close, then broker and
WMI read-back. SessionLimit never changed. STOP joins in-flight writer before
rollback. No atomic compare-and-swap, no rollback guarantee after forced kill,
power loss, network outage etc. Use explicit rollback with original directory.

LOGS: bounded retry + separate Fallback-* files; original error cannot be
masked by a second log failure. If both critical log paths unavailable, stop
new changes and attempt rollback. State/Heartbeat use atomic replace + bounded
retry; state has NO fallback journal. Final failure heartbeat best effort.
InputDelay-*.csv: separate read-only CIM workers, 60s independent sampling,
average/max/nearest-rank P95 per session's MaxInputDelay, counts >100/200ms,
instance/sample counts and status. Excludes aggregate rows and session 0.
Unavailable/unsupported counters do not affect balancing. Empty values are
unknown, not zero. No registry changes. Delay is server-side input queue
latency, not RDP RTT or total application response. Verify class and properties
on live Windows using Probe-InputDelay.ps1, no RDS calls/write changes.
Delay workers are reaped asynchronously; CSV timestamp is completion UTC.
DryRun is still legacy shadow planner, NOT v0.08 admission preview.
Replay-ActivePolicy remains pure v0.07 weight policy replay.

MIGRATION: use old directory STOP, wait for exit and Restored state,
verify baseline broker weights and admission and LegacyTask Disabled.
If old process already exited with Restored, verify live state.
Extract v0.08 into NEW directory without old State/STOP/Logs.
Inspect scripts and config before unblocking. Copy Config.example.json to Config.json and configure locally.

Get-ChildItem *.ps1 | Unblock-File
.\Test-DryRun.ps1
.\Test-ActiveWeights.ps1
.\Test-CollectionPolicy.ps1
.\Test-AsyncExecutor.ps1
.\Test-RunAuthorization.ps1
.\Test-ActivePolicy.ps1
.\Test-ActiveDrain.ps1
.\Test-LogResilience.ps1
.\Probe-InputDelay.ps1 -ComputerName host.example.com
All eight test suites must pass; probe is read-only and optional for CPU.
If probe fails, send error output and do not infer missing delays are zero.
No Windows PowerShell runtime in packaging environment; Windows tests required.

Finite supervised pilot:
.\RDS-Dynamic-Balancer.ps1 -Mode ActiveWeights -ConfirmActiveWeights -AllowActiveDrain -Cycles 80
Continuous after successful pilot:
.\RDS-Dynamic-Balancer.ps1 -Mode ActiveWeights -ConfirmActiveWeights -AllowActiveDrain -Cycles 0 -AllowContinuousActiveWeights
Soft stop from second console in same directory:
New-Item -ItemType File -Path .\STOP -Force
Wait for ROLLBACK VERIFIED and process exit. Verify baseline weights/admission.
Remove STOP only after review. Explicit recovery if interrupted:
.\RDS-Dynamic-Balancer.ps1 -Mode Rollback -ConfirmActiveWeights
Keep legacy scheduled task disabled. Never run two balancers concurrently.
Writer warning deadline 60s is stop-dispatch not cancellation: wait for current
invocation to finish before rollback. No auto restart configured.
Send Events, Writer, Metrics, ActiveDecisions, InputDelay, Fallback-*,
Heartbeat.json, State.json, Baseline JSON. Logs CSV schemas differ from v0.07.
