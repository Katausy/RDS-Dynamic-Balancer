# RDS Dynamic Balancer

**CPU-aware, feedback-driven load balancing for Microsoft Remote Desktop Services (RDS) session collections.**

[Русская документация](README.ru.md)

RDS Dynamic Balancer complements the native RD Connection Broker. Instead of relying only on the number of sessions and static host relative weights, it continuously observes actual Session Host CPU usage and adjusts the relative weights used by the broker for new connections. Optional admission control temporarily prevents overloaded hosts from accepting new sessions.

**The goal is not to distribute sessions equally, but to distribute incoming workload according to the available capacity of the farm.**

> **Development status:** The PowerShell v0.08 implementation has been tested in an operating RDS collection. The v0.09 development branch includes the sanitized implementation, a first-run setup wizard and offline test scripts. See [setup and validation](docs/SETUP.md). All nine offline test suites passed on Windows PowerShell 5.1, and Setup and Check completed successfully against a live ten-host RDS collection on 2026-12-28. An active v0.09 pilot and recovery validation are still pending. The operational statistics below describe v0.08.

## Quick start (development candidate)

Download and extract into a new directory. Inspect the source and verify that it came from a trusted copy of this repository. If Windows has marked the downloaded scripts as coming from the Internet, unblock only the reviewed PowerShell files in that directory:

```powershell
Get-ChildItem *.ps1 | Unblock-File
.\Run-Tests.ps1
.\RDS-Dynamic-Balancer.ps1 -Mode Setup
.\RDS-Dynamic-Balancer.ps1 -Mode Check
```

See [setup and validation](docs/SETUP.md) before any active pilot. Never run two active controllers against the same collection.

## Why this project exists

Two Session Hosts with the same number of users can have radically different CPU utilization. A lightly populated host may already be overloaded, while a host with more sessions has spare capacity. Counting sessions alone cannot reliably detect this situation.

The balancer implements a continuous feedback loop around the existing RDS infrastructure. It does not replace the Connection Broker, act as a network proxy, migrate existing sessions, or forcibly disconnect users.

## How balancing works

```mermaid
flowchart TD
    A["Discover Session Hosts and broker state"] --> B["Collect CPU samples and diagnostics"]
    B --> C["Rolling averages and data freshness checks"]
    C --> D["Policy engine: weights and admission"]
    D --> E{"Safety guards passed?"}
    E -->|No| F["Hold changes; record reason"]
    E -->|Yes| G["Asynchronous Writer"]
    G --> H["Apply and verify through RDS interfaces"]
    H --> I["Audit result and refresh broker state"]
    I --> A
    F --> A
```

### 1. Observe actual load

The prototype collects CPU utilization from each RD Session Host every 15 seconds, using Windows CIM/WMI interfaces. Broker state is refreshed separately, normally every 60 seconds. Session count, available memory, existing weights, connection admission state and user input delay are collected for diagnostics. CPU is the primary policy signal; input delay and memory are not advertised as active balancing inputs in v0.08.

### 2. Smooth transient spikes

CPU history is evaluated using rolling short and long windows (3 and 5 minutes in the tested configuration). Coverage and freshness checks prevent the controller from treating missing, incomplete or stale observations as evidence of available capacity. Hysteresis and recovery delays reduce frequent oscillation around thresholds.

### 3. Adjust relative weights

The policy calculates changes to RDS host relative weights based on the observed load, with policy limits and reserve requirements. A lower weight reduces a busy host's relative attractiveness for new connections; it does not guarantee a precise share of traffic or move existing sessions. The broker still makes the routing decision.

Illustrative weight tiers from the v0.08 test configuration:

| Host load class | Configured weight |
| --- | ---: |
| Normal | 100 |
| Medium | 75 |
| High | 30 |
| Hot | 5 |

The configured active minimum was 30, so an active weight need not reach the illustrative Hot tier. These are policy parameters, not a universal mapping or a promise of exact traffic distribution.

### 4. Preserve reserve capacity and admission control

The policy attempts to retain a minimum number of healthy, full-weight hosts for incoming bursts of connections (two in the tested 10-host collection). This helps limit the risk of concentrating morning logins on a single preferred host. When capacity is constrained, degraded-mode and recovery logic provide a controlled policy response rather than pretending that sufficient reserve exists.

Optional active Drain restricts new connections to persistently overloaded hosts. Different drain and reopen thresholds, a minimum drain period, a cap on simultaneously drained hosts and a limit on new drains per decision cycle reduce unnecessary switching. Existing sessions are not forcibly disconnected.

### 5. Separate observation, decision and execution

A policy plan is normally generated every 60 seconds. An asynchronous Writer applies proposed changes, then verifies them against RDS state. The monitoring loop can continue while the Writer is busy. Safety guards block or defer changes when required observations are incomplete or stale.

The implementation records decisions, reasons, write outcomes and health information. A saved baseline and rollback workflow support controlled recovery. Recovery after an abrupt process or OS termination is a separate acceptance criterion for unattended deployment, not a guarantee of transactional rollback.

## Example policy from the tested deployment

| Parameter | Value |
| --- | ---: |
| CPU polling | 15 s |
| Broker refresh / policy planning | 60 s |
| Short / long CPU windows | 180 / 300 s |
| Minimum sample coverage | 80% |
| Weight hysteresis | 5 percentage points |
| CPU high / low policy thresholds | 60% / 40% |
| Active Drain / reopen CPU thresholds | 80% / 60% |
| Minimum healthy full-weight hosts | 2 |
| Legacy DryRun maximum drained hosts | 2 |
| Active Drain percentage cap | 50% (5 of 10 hosts) |
| Maximum new drains per plan | 1 |
| Minimum drain interval | 300 s |

These values are a tested starting point for one collection, not recommended defaults for every environment. The v0.09 setup wizard suggests topology-dependent limits and allows review or override before saving the local configuration. In a ten-host collection it suggests a more conservative active Drain cap of 20% (two hosts). Legacy DryRun and ActiveWeights use different admission policies; DryRun is not an exact active-policy preview.

## Field-test results (v0.08)

An anonymized operational log review covered one continuous run on a 10-host collection lasting approximately **7 days and 2 hours 46 minutes**.

| Observation | Result |
| --- | ---: |
| Poll cycles | 40,987 |
| Missing cycle sequence numbers | 0 |
| Cycles with all 10 CPU measurements | 99.45% |
| Median poll duration | 0.72 s |
| Policy plans / completed Writer outcomes | 10,247 |
| No-write outcomes | 8,966 |
| Verified write outcomes | 1,281 |
| Unverified write outcomes in the reviewed completed outcomes | 0 |

Transient telemetry timeouts and stale broker observations occurred; the process continued operating and the guards handled incomplete or stale data. These figures demonstrate observed process continuity and verified configuration operations in one deployment. They do **not** establish a quantified reduction in CPU utilization, login time or user input delay, and they are not a benchmark for other farms.

## Operational safety and security

- Dry-run-first workflow; active operation should require explicit opt-in.
- Use a dedicated least-privilege identity; do not run unattended as Domain Admin.
- Validate broker and host access, telemetry, and write permissions before activation.
- Protect code, modules, configuration and task or service definitions from modification by the runtime identity.
- Grant write access only to necessary runtime data directories.
- Keep production configuration, logs, baseline files and host identities out of public version control.
- Monitor process health separately from execution status using a JSON heartbeat (for example, in Zabbix).
- Validate crash recovery, graceful shutdown, baseline handling and rollback before unattended deployment.

Precise permission delegation for RDS write operations and a dedicated Windows service are planned work.

## Roadmap

| Version | Scope |
| --- | --- |
| v0.08 | Preserve and review the field-tested prototype |
| v0.09 | Interactive first-run setup, broker/collection discovery, policy suggestions, external JSON configuration and noninteractive operation |
| v0.10 | Least-privilege assessment, access checks, secure unattended startup and recovery tests |
| v0.11 | Policy replay tests, topology variations and validation |
| v0.12 | Public release preparation, installation guide and bilingual documentation |
| v1.0 | Dedicated Windows service, with controlled startup, shutdown and recovery |

The version list is a development plan, not a release schedule. See [setup and validation](docs/SETUP.md) for the development candidate. Run the offline test suite and complete supervised validation before active operation.

## License

See [LICENSE](LICENSE).
