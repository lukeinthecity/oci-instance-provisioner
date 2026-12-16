# OCI Instance Provisioner

A resilient PowerShell utility that automatically grabs an Oracle Cloud **Always Free** Ampere A1 (ARM) compute instance the moment capacity becomes available — and pings your phone when it lands.

[![CI](https://github.com/lukeinthecity/oci-instance-provisioner/actions/workflows/ci.yml/badge.svg)](https://github.com/lukeinthecity/oci-instance-provisioner/actions/workflows/ci.yml)
[![PowerShell](https://img.shields.io/badge/PowerShell-5.1%2B-5391FE?logo=powershell&logoColor=white)](https://learn.microsoft.com/powershell/)
[![Platform](https://img.shields.io/badge/Platform-Windows-0078D6?logo=windows&logoColor=white)](#)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

> **Status:** working and in daily use. The maintainer runs this exact code as a background
> Scheduled Task hunting an A1.Flex in a capacity-starved region; the loop, the backoff, and
> the notifications are exercised continuously, not just tested. Tagged releases to
> v1.1.0; `main` is the running build.

## Why this exists

Oracle Cloud's [Always Free tier](https://www.oracle.com/cloud/free/) includes a genuinely
generous ARM allocation (up to 2 OCPUs and 12 GB of RAM on `VM.Standard.A1.Flex` — Oracle
lowered this from 4/24 in 2026). The catch:
the popular regions are almost always **"Out of host capacity"**, so a one-shot `launch` call
usually fails. Capacity frees up unpredictably — often for just a few seconds at a time.

This tool turns that frustrating game of refresh-and-retry into a hands-off background job. It
loops the native OCI CLI launch call with a polite randomized backoff, validates that a *real*
instance was created (not just a non-error response), and notifies you via [ntfy.sh](https://ntfy.sh)
the instant it succeeds.

> **Use responsibly.** This is a personal-use retry helper for resources you're entitled to under
> the Always Free tier. The built-in jitter backoff exists specifically so you don't hammer
> Oracle's API. Respect the [Oracle Cloud Terms of Service](https://www.oracle.com/contracts/cloud-services/).

## Features

- **Zero secrets in code** — all infrastructure parameters live in a git-ignored `config.json`.
- **Strict success validation** — only exits when the response contains a genuine `ocid1.instance.oc1…` OCID; capacity and other transient outcomes are retried; usage, credential, and permanent API errors abort with a clear message.
- **Randomized jitter backoff** — configurable base delay plus random pad, to spread out retries.
- **Push notifications** — fires an unauthenticated ntfy.sh push on success.
- **Survives reboots** — ships with a helper to register it as a Scheduled Task (as your own user or SYSTEM).
- **Idempotent** — writes a success marker so a reboot won't accidentally provision a *second* instance.
- **Durable logging** — writes a timestamped `provisioner.log` so headless runs are auditable.
- **Fail-fast preflight** — missing CLI, config, or SSH key stops immediately instead of looping forever.
- **Fatal errors are always logged, not just printed** — including config/JSON problems caught before the log file's normal settings are even read, so a failure under a headless Scheduled Task always leaves a trace.

## Quickstart

```powershell
git clone https://github.com/lukeinthecity/oci-instance-provisioner.git
cd oci-instance-provisioner
Copy-Item .\config.json.example .\config.json   # then edit with your real values
.\OciProvisioner.ps1
```

You need Windows + PowerShell 5.1+, a configured OCI CLI, and an SSH public key.
Full prerequisites, the configuration reference, and IAM policy statements are in
**[docs/configuration.md](docs/configuration.md)**; running it as a background task,
notifications, and troubleshooting are in **[docs/operations.md](docs/operations.md)**.

## How it works

```
load config.json (PSScriptRoot) ─▶ already provisioned? (marker exists) ─▶ exit 0
        │                                       │ no
        ▼                                       ▼
 preflight (CLI? config valid? SSH key?) ── fail ▶ clean error + exit 1
        │ ok
        ▼
   ┌─────────────────────  retry loop  ─────────────────────┐
   │  oci compute instance launch  (args passed as array)   │
   │             │                                          │
   │   contains "ocid1.instance.oc1" AND exit code 0?       │
   │        │ yes                        │ no               │
   │        ▼                            ▼                  │
   │  write marker + ntfy + break  sleep(base + jitter) ────┘
   └────────────────────────────────────────────────────────┘
```

> Native `oci` stderr is captured as plain text (not promoted to a terminating error), so a
> successful launch that also prints a harmless warning is still detected — success is decided
> solely by the exit code plus a literal `ocid1.instance.oc1` match.
>
> A confirmed launch means OCI *accepted* the request; the instance is still provisioning.
> With `WaitForRunning` on, the script additionally waits for RUNNING and resolves the public
> IP (best-effort — a hiccup here never undoes the already-confirmed success).

## Project layout

```
oci-instance-provisioner/
├─ OciProvisioner.ps1          # Main provisioning loop
├─ Register-ScheduledTask.ps1  # One-time scheduled-task installer (user or SYSTEM)
├─ config.json.example         # Configuration blueprint (copy → config.json)
├─ tests/
│  └─ Run-IntegrationTests.ps1 # Hermetic end-to-end tests (mock oci, no network)
├─ docs/
│  ├─ configuration.md        # Prerequisites, setup, configuration reference
│  ├─ operations.md           # Running it, notifications, troubleshooting
│  └─ TEST-FLIGHT-NOTES.md    # Lessons-learned runbook (for humans + AI agents)
├─ .gitignore                  # Keeps secrets/logs out of git
├─ LICENSE                     # MIT
└─ README.md
```

## Tests

A hermetic integration suite mocks the OCI CLI and points notifications at a closed local
port or a one-shot loopback listener, so it never touches Oracle Cloud or the network. Run it any time:

```powershell
.\tests\Run-IntegrationTests.ps1
```

It covers the config gate, placeholder detection, idempotency, the success path (including
the stderr-handling fix), the failure → backoff path, the wait-for-RUNNING exits (RUNNING,
timeout with and without a parsed state, both terminal states, failing polls, unparseable
polls, a failing VNIC lookup, and a failed success-marker write), and the ntfy push itself —
two scenarios capture the real request on a loopback listener and assert on its title, tags
and body. It exits non-zero on any failure, so it drops cleanly into CI.

## Lessons learned

[**docs/TEST-FLIGHT-NOTES.md**](docs/TEST-FLIGHT-NOTES.md) is the field-notes runbook from taking
Gen 1 from "pushed" to "verified flying": the live-only bugs (the ones the mocked tests couldn't
catch), how to read OCI's error language, the deployment & ops gotchas, and the process lessons —
each as *symptom → root cause → fix → lesson*.

It's written for **humans and AI agents alike**: feed it to a coding assistant alongside
[`AGENTS.md`](AGENTS.md) at the start of a session so it can correlate the lessons to the code and
directory and avoid re-introducing solved problems.

## Roadmap

Where the project has been and where it's going, roughly highest-value first. Everything under
**Shipped** is live on `main`; **Planned** items are open — issues and PRs welcome.

**Shipped**

- [x] **CI** — GitHub Actions runs the hermetic suite on `windows-latest` on every push (status badge up top).
- [x] **Linting** — `PSScriptAnalyzer` runs in CI, findings kept clean.
- [x] **Secret scanning** — gitleaks scans the full history on every push/PR, as a backstop to `.gitignore`.
- [x] **Multi-AD fallback** — `AvailabilityDomain` takes a list and the loop sweeps every AD each cycle; `Region` can be pinned.
- [x] **Anti-idle keep-alive** — cloud-init cron baked into the launch so Oracle's idle-instance reclamation never sees a genuinely idle box (opt-out via `AntiIdleKeepAlive: false`).
- [x] **v1.0.0** — first tagged release.
- [x] **Wait-for-RUNNING** — optional wait for RUNNING (polls `instance get` state) + public IP surfaced in the log and the ntfy push (opt-in via `WaitForRunning: true`).

**Planned**

- [ ] **Cross-region rotation** — sweep multiple regions, not just multiple ADs within one. Paid capacity only: Always Free A1 instances must be created in the home region, so this can never apply to the free tier.
- [ ] **Cross-platform** — a `pwsh` + cron path so Linux/macOS users can run it too.
- [ ] **Pester** — optionally migrate the integration suite to Pester.
- [ ] **Docs polish** — an asciinema clip or screenshot of a successful run.
- [ ] **`CONTRIBUTING.md`** — a contribution guide if/when outside PRs are accepted.

## License

[MIT](LICENSE) © 2026 Luke Shefski
