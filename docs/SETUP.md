# v0.09 setup and validation (development candidate)

Requires Windows PowerShell 5.1 Desktop, the RemoteDesktop PowerShell module,
network access to the broker and Session Hosts, and appropriate permissions.
Use a dedicated account for unattended operation. Do not assume the read-only
check proves write authorization. Restrict code, configuration, state and
logs using appropriate NTFS permissions; never store passwords in Config.json.

## First use

Extract into a new directory. Inspect all files. Stop any previous active
balancer using its own STOP and rollback procedure before active pilot;
never use v0.09 to recover a v0.08 journal. Only one controller may write to
a collection (including controllers on other machines). The original
machine-local mutex prevents multiple runs on this management machine,
not distributed concurrency.

After verifying the provenance and reviewing the downloaded scripts, if Windows
has marked them as Internet downloads, remove that mark from the reviewed
PowerShell files in the new directory. This does not change the execution
policy or authorize running untrusted code.

```powershell
Get-ChildItem *.ps1 | Unblock-File
```

Run offline tests in Windows PowerShell 5.1 first:

```powershell
.\Run-Tests.ps1
```

Set up interactively from PS ISE or a PowerShell console:

```powershell
.\RDS-Dynamic-Balancer.ps1 -Mode Setup
```

Running without arguments in an interactive session with no Config.json
also opens the wizard. It discovers session collections and members, suggests
a policy from the member count, checks CPU/RAM and broker/WMI weight and
admission reads from each host, then creates Config.json only after confirmation.
The wizard rejects single-host collections. Existing configuration is never
overwritten by setup. Review/edit it manually with the process stopped.
The example JSON is a placeholder for review, not a live configuration.

The suggested full-weight reserve is max(2, ceil(host count / 5)).
The suggested active Drain percentage corresponds approximately to one fifth
of the collection (at most host count minus two; two-host collections cannot
drain). The floor of the percentage times current member count is the actual
cap. MinHealthyOpen further limits closures. The example JSON and tests retain
the v0.08 50% active cap; the first-run wizard computes its own lower cap.
MaxDrainedHosts is the separate legacy DryRun planner cap, not the active
Drain limit. CPU thresholds are inherited starting points, not calculated
from host count. Advanced settings may be edited in JSON.

A blank LegacyTaskName means the operator has confirmed there is no competing
local scheduled task; otherwise its exact name must identify one disabled task.
No task is disabled automatically. Other machines/controllers must be checked
manually.

## Read-only check and observation

```powershell
.\RDS-Dynamic-Balancer.ps1 -Mode Check
.\RDS-Dynamic-Balancer.ps1 -Mode Monitor -Cycles 40
.\RDS-Dynamic-Balancer.ps1 -Mode DryRun -Cycles 80
```

DryRun is the default when configured. It is the legacy read-only shadow
planner, NOT a full simulation of v0.08/v0.09 ActiveWeights or active Drain.
Replay-ActivePolicy.ps1 is the pure weight-policy replay; neither writes to RDS.
Probe-InputDelay.ps1 requires a ComputerName and is optional, read-only.

## Validation status

On 2026-12-28 all nine offline test suites passed in Windows PowerShell
5.1, including the topology recommendation, configuration save/validation,
policy, authorization, asynchronous writer, rollback simulation, and log
resilience tests. Setup and Check both completed against a live ten-host
RDS collection: all ten CPU/RAM, broker/WMI weight and admission reads
succeeded. The wizard generated the complete local configuration with
the proposed 20% active Drain cap.

The previous active controller was still running. The warning about
initial weights differing from WeightNormal was expected and is not
a read-only check failure. This does not verify live write permissions
or active operation of v0.09. The test log, real config, hostnames and
other deployment-specific data are not included.

## Active pilot (only after test and access assessment)

With the previous controller stopped, baseline verified and all weights
equal to configured WeightNormal:

```powershell
.\RDS-Dynamic-Balancer.ps1 -Mode ActiveWeights -ConfirmActiveWeights -Cycles 80
```

Add -AllowActiveDrain explicitly only after reviewing admission policy,
external closed hosts and recovery; verify reconnect behavior on the
particular collection. Active Drain is never enabled by configuration alone.

For a supervised continuous run after successful pilot:

```powershell
.\RDS-Dynamic-Balancer.ps1 -Mode ActiveWeights -ConfirmActiveWeights -AllowActiveDrain -Cycles 0 -AllowContinuousActiveWeights
```

## Stop and recovery

Create STOP in the same directory from a second console, wait for
ROLLBACK VERIFIED and process exit, then compare live admission and weights
against baseline. Remove STOP only after review. Explicit recovery uses the
original version and runtime directory:

```powershell
New-Item -ItemType File -Path .\STOP -Force
# Wait for process exit before explicit rollback; never overlap writes.
.\RDS-Dynamic-Balancer.ps1 -Mode Rollback -ConfirmActiveWeights
```

Abrupt termination, network outage and outside changes may require manual
recovery. Do not delete State.json to bypass recovery. No automatic task,
service or restart policy is installed by v0.09. Validate startup,
termination and recovery before unattended operation.

Scheduled task invocations should pass PowerShell's -NonInteractive and
the script's -NonInteractive, specify a mode explicitly, and use an absolute
script path and working directory. Missing configuration must fail rather
than prompt. Active operation requires explicit flags as above even in
scheduled tasks. A separate service and least-privilege delegation remain
future work.
