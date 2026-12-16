# Gen 1 Test Flight — Lessons Learned

> Field notes from taking the provisioner from "code pushed to GitHub" to "running headless
> and verified on a remote, always-on PC." Written while it was fresh. The code-level fixes
> below are already committed; this doc captures *why* they were needed and the operational
> lessons that don't live in the source.

> **Purpose — written for AI agents as much as for humans.** Feed this file to an AI coding
> assistant at the *start* of a session, alongside [`AGENTS.md`](../AGENTS.md). Parsed against the
> codebase and directory layout, it lets the agent skip re-deriving these hard-won lessons and
> avoid re-introducing problems we already solved. Re-discovering a known pain point costs a full
> (and, for this project, slow) feedback cycle; this document is how we spend that knowledge once
> and keep it. It is a **living context primer**, not a frozen retrospective — update it whenever a
> new class of bug or operational gotcha turns up.

---

## The meta-lesson: tests prove logic, live runs prove integration

The repo ships a 37-assertion hermetic test suite that mocks the OCI CLI and proves every
code path — config gates, idempotency, success detection, backoff, error classification,
the multi-AD sweep. **Every one of those tests passed before a single real bug was found.**

That's the whole point worth internalizing: a mock can only verify the behavior you thought
to model. The bugs that actually grounded the first flights were all at the boundary between
our code and *reality* — argument quoting across the PowerShell↔native-exe seam, the real
format of OCI error payloads, the semantics of Availability Domain names, region resolution.
None of those were knowable from a mock that "returns success."

**The capacity-hunting run itself was the real integration test.** And it only worked because
a human was running it against the live remote and reading the output — the bugs surfaced from
*reality contact*, not from the test suite.

---

## Live-only bugs (the ones mocks couldn't catch)

### 1. `--shape-config` JSON got its quotes eaten
- **Symptom:** every attempt failed with `Parameter 'shape_config' must be in JSON format` and
  looped forever — *looking* like a capacity wait, but it was a permanent client-side rejection.
- **Root cause:** PowerShell strips the double quotes from a string when handing it to a *native*
  executable, so `oci` received `{ocpus:4,memoryInGBs:24}` (invalid JSON) instead of
  `{"ocpus":4,"memoryInGBs":24}`.
- **Fix:** escape the inner quotes — `(... | ConvertTo-Json -Compress) -replace '"','\"'` — so they
  survive the boundary. Verified against `python.exe` (the OCI CLI *is* Python), reproducing the
  exact arg-passing path.
- **Lesson:** passing JSON to a native CLI from PowerShell is a known sharp edge. The mock missed
  it because the fake `oci` ignored its arguments — so the test suite was hardened to validate
  `--shape-config` as real JSON.

### 2. Bare `AvailabilityDomain` → 404 on every attempt
- **Symptom:** would have looped forever once the shape-config bug was cleared.
- **Root cause:** OCI AD names carry a tenancy-specific prefix (e.g. `Uocm:US-ASHBURN-AD-1`). The
  bare `US-ASHBURN-AD-1` is never valid; the API rejects it with `404 NotAuthorizedOrNotFound`.
  The prefix is assigned per-tenancy and is **not** derivable — you must look it up.
- **Fix:** a preflight that rejects any AD without a colon and prints the exact lookup command
  (`oci iam availability-domain list --compartment-id <id> --query "data[].name" --raw-output`).
- **Lesson:** a value can pass JSON validation, pass your own checks, and still be semantically
  wrong in a way only the API knows. Fail fast with the real fix, don't retry blindly.

### 3. Region mismatch (the silent 404)
- **Root cause:** subnet/image OCIDs are region-pinned, but the region the CLI *talks to* comes
  from `~/.oci/config` unless you pass `--region`. A profile pointed at the wrong region 404s on
  every call — indistinguishable from capacity exhaustion.
- **Fix:** an optional `Region` config that gets pinned via `--region`, plus a startup warning when
  the subnet/image region tokens disagree or no region is set.
- **Lesson:** make implicit environmental dependencies explicit and loud.

### 4. Every failure was mislabeled "capacity"
- **Root cause:** the original catch block treated *any* non-zero exit as a transient capacity
  wait and retried forever. On a remote always-on PC, a misconfiguration (auth, bad AD, quota)
  would hide indefinitely behind a fake "still hunting" message.
- **Fix:** classify the real CLI output. **Permanent** errors (auth / not-found / quota / invalid
  request) abort fast via a fatal helper with the real message; only genuinely **transient** ones
  (capacity / throttle / 5xx / timeout) retry.
- **Lesson:** "retry forever" is only correct for genuinely transient failures. Everything else
  deserves to fail loudly with the truth.

### 5. StrictMode scalar `.Count` crash (caught *before* the remote)
- **Symptom:** the multi-AD feature crashed on a single-AD config with
  `The property 'Count' cannot be found on this object`.
- **Root cause:** `Where-Object` returns a *scalar* for a single match, and `.Count` on a scalar
  string throws under `Set-StrictMode -Version Latest`.
- **Fix:** force list-shaped values to arrays with `@(...)`.
- **Lesson:** this one never reached the remote because **the test suite caught it before the
  push.** That's the payoff of test-before-ship — the cheap feedback loop catching what the
  expensive one (a slow expedition cycle) would have.

### 6. Stale checkout silently ran a pre-multi-AD build for weeks — every attempt failed client-side
- **Symptom:** 1,345 consecutive attempts, all "no hit," logged as generic
  `Capacity/transient error` with no per-AD label. The raw CLI output (only visible on close
  inspection) was `Usage: oci compute instance launch [OPTIONS] / Error: Got unexpected extra
  arguments (<AD-2> <AD-3>)` — a Click usage error, not a service response.
- **Root cause:** two things compounding. (1) The box's checkout predated the multi-AD sweep
  feature — evidenced by the missing `[AD]` label the current code always prints — so with a
  3-element `AvailabilityDomain` array in `config.json`, the old code spliced all three strings
  into a single `--availability-domain` argument instead of looping one-call-per-AD. The CLI
  (a Click app) consumed the first AD as the flag's value and rejected the other two as
  unexpected positional arguments — **a client-side parse failure that never reached Oracle.**
  Every one of the 1,345 attempts failed the identical way without ever checking real capacity.
  (2) The classifier had no bucket for "CLI usage error," so it fell into the generic
  `unclassified — will retry` path and looped forever instead of failing loudly. (1) is exactly
  the `git pull` "Already up to date" trap documented under Deployment gotchas below — a
  mistracked branch leaves stale code running indefinitely with no visible warning.
- **Fix:** `git fetch origin && git reset --hard origin/main` (not `git pull`) picked up the
  current multi-AD code. Separately, the classifier now checks for Click's `Usage: oci ... /
  Error: ...` shape *first*, before the permanent/transient buckets, and treats it as fatal —
  see gotcha #10 in `AGENTS.md`.
- **Lesson:** an "unclassified, will retry" fallback is a trap disguised as a safety net — it
  guarantees an unrecognized *permanent* failure looks identical to a *transient* one forever.
  Every failure bucket needs an explicit, opinionated home; "when in doubt, retry" quietly
  converts a five-minute bug into a five-week one. Confirming a script is *actually current* on
  a remote box (not just "not obviously broken") is as important as any code fix.

### 7. A config typo produced a fatal error with zero trace under the Scheduled Task
- **Symptom:** after editing `config.json` (adding `WaitForRunning`) and restarting the
  Scheduled Task, `(Get-ScheduledTaskInfo ...).LastTaskResult` showed `1` (a fatal exit) at a
  timestamp minutes in the past — but `provisioner.log`'s last entry was from the *previous*,
  unrelated run. The failure left **no trace anywhere** the log could show.
- **Root cause:** the edit had dropped a comma between two keys (`"WaitTimeoutSeconds": 600`
  followed directly by `"DisplayName": ...` with nothing between them), which is invalid JSON.
  `Exit-Fatal` — the function every config/preflight fatal error routes through — only ever
  called `Write-Host`, never `Write-Log`. That's invisible by design under a headless Scheduled
  Task (no console attached), so the *exact class of error most likely right after a config
  edit* was also the one class the log could never show. Confirmed by running the script
  interactively (`.\OciProvisioner.ps1`), which surfaced the real message instantly: `config.json
  could not be parsed as valid JSON: Invalid object passed in, ':' or '}' expected.`
- **Fix:** `Exit-Fatal` now also calls `Write-Log`. The tricky part: the *earliest* possible
  `Exit-Fatal` calls (missing config file, invalid JSON, missing/placeholder keys) all happen
  **before** `$LogPath` is normally resolved from config — so referencing it that early would
  itself throw under `Set-StrictMode -Version Latest` (an unset variable, not just an empty
  one). Fixed by giving `$LogPath` a deterministic early default (the same
  `$PSScriptRoot\provisioner.log` the script always falls back to) immediately after
  `$ConfigPath` is resolved, before the first possible `Exit-Fatal` call. See gotcha #14 in
  `AGENTS.md`.
- **Lesson:** "we log everything" isn't true until you've verified the *specific function every
  fatal path funnels through* actually does — a single missed helper can make an entire category
  of failure invisible under exactly the deployment mode (headless, unattended) where visibility
  matters most. When something is "clearly wrong but the log shows nothing," try running it
  interactively before assuming the system is broken — the console often knows what the log
  doesn't.

### 8. Moving the repo folder left a credential error that would have retried forever
- **Symptom:** the repo was moved to `C:\Users\lukes\Workshop\oci-instance-provisioner`, with
  `.oci` and `.ssh` moved inside it. Restarting produced
  `Get-Acl : Cannot find path 'C:\Users\lukes\.oci\config' because it does not exist` — naming
  the **old home-directory path** nobody had touched — followed by
  `FileNotFoundError: [Errno 2] No such file or directory: '...\.oci\oci_api_key.pem'`.
- **Root cause:** three separate absolute paths have to move together, and they live in **two
  files with different escaping rules**: `OciCliConfigPath` and `SshKeyPath` in `config.json`
  (JSON — doubled backslashes), and the `key_file` entry *inside* `.oci\config` (INI — single
  backslashes). Moving the directory rewrites none of them. With `OciCliConfigPath` unset the
  CLI silently falls back to `~/.oci/config`, which is why the error names a path the user never
  configured — nothing in the message points at the setting that actually needs changing.
- **The latent bug this exposed:** the `key_file`-only case (config found, key missing) produces
  a bare `FileNotFoundError` / `No such file or directory`. That wording matched **none** of the
  usage, permanent, or transient signatures, so it fell through to the generic
  `unclassified - will retry` fallback — the script would have retried a permanent config error
  forever without ever reaching Oracle. The user's own case only failed fast by luck: the
  accompanying `Get-Acl` text happened to contain `does not exist`, which *was* in
  `$permanentSignatures`. Fix the config path but forget `key_file` and that luck runs out.
- **Fix:** a dedicated `$credentialConfigSignatures` branch, checked before the generic permanent
  one, covering the Python SDK's own exception names (`ConfigFileNotFound`, `InvalidKeyFilePath`,
  `InvalidPrivateKey`, `InvalidConfig`) plus the raw OS/PowerShell wording seen live. Its fatal
  message names all three paths and both escaping rules explicitly. Guarded with
  `-notmatch $transientSignatures` so a genuine capacity signal can't be shadowed by incidental
  credential-shaped noise. Scenario 15 in `tests/Run-IntegrationTests.ps1` reproduces the
  `key_file`-only case, deliberately *excluding* the `does not exist` wording so the test fails
  without the new branch.
- **Lesson:** a fail-fast classifier is only as good as its coverage of *wordings*, not
  categories. "Missing credentials" was conceptually a permanent error the whole time — but the
  one phrasing that mattered had no signature, so the intended fail-fast path was never reached.
  When a live incident is caught by a signature that only incidentally matched, treat that as a
  near-miss and go find the variant where the coincidence doesn't hold.

### 9. Wait-for-RUNNING passed waiter flags to a command that doesn't accept them
- **Symptom:** none — that was the problem. With `WaitForRunning: true`, the script "waited"
  for the instance to reach RUNNING and then resolved its public IP. In practice the wait
  never happened: the script fell straight through to the VNIC lookup while the instance
  could still be provisioning. Found by reviewing the code against the current OCI CLI
  command reference (3.97.0), not by a live run or a test.
- **Root cause:** the wait was built as `oci compute instance get --wait-for-state RUNNING
  --max-wait-seconds <n>`. Current CLI versions accept no waiter options on `instance get`
  (they exist on `instance launch`), so the CLI rejected the call with a usage error. The
  call's output was piped to `Out-Null` and its exit code was never checked, inside a
  best-effort try/catch — so the rejection was invisible. The mocked test suite couldn't
  catch it either: the mock `oci` answered `instance get` with a RUNNING response regardless
  of the flags it was passed, and scenario 13 even asserted the unsupported flags were used.
- **Fix:** poll instead. The script now calls plain `instance get` in a loop, checks the exit
  code on every call, reads `lifecycle-state` out of the response, and stops at RUNNING or
  when `WaitTimeoutSeconds` runs out (then logs a warning and continues — the instance is
  already provisioned, and the wait stays best-effort). The waiter was deliberately *not*
  moved onto `launch`: a waiter timeout there exits non-zero, and the launch success gate
  reads a non-zero exit as a failed launch and retries, which could provision a second
  instance. Scenario 13 now asserts that no waiter flags are passed to `get` and that the
  poll observed RUNNING. The poll loop's own failure policy — transient poll failures,
  terminal states, and unparseable responses — is entry #10 below; the original loop got
  all three wrong in ways this entry's fix alone did not yet cover.
- **Lesson:** a discarded output plus an unchecked exit code is a silent-failure machine,
  even inside an intentionally best-effort block — best-effort should mean "log and
  continue", not "never look". And a mock that accepts any arguments validates the script's
  logic, not its command lines; the CLI reference is the only source of truth for which
  options a command actually accepts.

### 10. The poll loop's failure paths: a throw that skipped the lookup, and states it misreported
- **Symptom:** three defects in the wait-for-RUNNING poll loop (entry #9's replacement for
  the waiter flags), all found by review rather than live, because each needs a specific
  unlucky sequence: (1) one failed `instance get` poll (a single 429, network blip, or a
  404 in the seconds right after launch, anywhere across ~40 polls) lost the instance's
  public IP from both the log and the success push; (2) an instance that would never reach
  RUNNING was polled for the full 600-second timeout and then reported through the timeout
  warning as "(the instance is provisioned)"; (3) a poll that succeeded (exit 0) but
  returned output with no parseable `lifecycle-state` silently reset the remembered state
  to empty, so the deadline message claimed the state "could not be determined" even after
  earlier polls had parsed one — and the terminal case still received the generic
  "successfully provisioned" push.
- **Root cause:** (1) The failed poll *threw*, and a throw inside the wait block jumps
  straight to its catch — skipping everything after it in the block, including the
  `list-vnics` public-IP lookup. A best-effort step built as throw-on-error is not
  best-effort for anything downstream of the throw. (2) The loop only knew two exits,
  RUNNING and the deadline; OCI has no ERROR lifecycle state, so an instance that will
  never run shows up as `TERMINATING`/`TERMINATED`, which the loop treated as just another
  not-yet-RUNNING state. (3) The state was assigned directly from the regex match, so a
  miss overwrote the last good value with an empty string; and the notification branched
  only on whether an IP had been resolved, so the terminal case fell into the generic
  success wording.
- **Fix:** a failed poll is **transient by policy**: it logs a WARN with the exit code and
  the CLI's own text and polling continues under the same deadline — it never throws, so
  the IP lookup below always runs however the wait ends. `TERMINATING`/`TERMINATED` stop
  the wait at once, are reported as terminal (not as a timeout), skip the IP lookup (no
  live VNIC), and get a distinct push body instead of the generic success wording; the log
  also notes the success marker was already written before the wait, so the Scheduled Task
  will not relaunch. The state parse goes into a temporary and is assigned only when a
  value was actually found, with a once-per-wait warning on unparseable output, so the
  deadline message reports the last state actually parsed — or, when no state was ever
  parsed, the distinct "lifecycle state could not be determined" message rather than an
  empty `Still ''`. The `list-vnics` call checks its exit code the same way. Scenarios
  16–24 in `tests/Run-IntegrationTests.ps1` cover the loop's exits: multi-poll, one failed
  poll, every poll failing, unparseable output, garbled-after-parsed, timeout, both
  terminal states, and a failing `list-vnics`. A review follow-up (CC26-F2,
  Dec 9, 2026) closed the residue: the push's title and tags were still the
  success framing (`OCI Instance Secured`, `tada`) on the terminal branch, and
  the notification-failure log line still read "Instance provisioned" in the
  terminal case; both now branch on the terminal state, as the body already
  did, and scenarios 19 and 20 assert the terminal log wording (the title
  and tags are not asserted - ntfy is a closed port in the suite). The PR #26
  review follow-ups (Dec 9, 2026) closed that remaining gap and its siblings:
  scenarios 25 and 26 capture the real push on a one-shot loopback listener
  and assert on title, tags and body for both the success and terminal
  branches (CC26-F1); scenario 22 and 23 now count the unparseable-poll
  warning, pinning warn-once (CC26-F4); the terminal branch's marker clause
  branches on whether the marker write succeeded, with scenario 19 pinning
  the written case and scenario 27 the failed-write case (CC26-F3); and the
  docs/operations.md describes both pushes and the terminal recovery path (CC26-F5).
- **Lesson:** in a polling loop, enumerate *every* exit before writing it — success,
  transient failure, permanent failure, terminal state, deadline with a known state, and
  deadline with no state ever observed — and give each one accurate wording and a test.
  And inside a best-effort block, "log and continue" has to be structural, not aspirational:
  any `throw` in the middle silently decides what the rest of the block never gets to do.

---

## Reading OCI's error language

- **`"status": 500, "code": "InternalError", "message": "Out of host capacity."`** — counter-
  intuitively, capacity exhaustion arrives as an HTTP 500, *not* a 4xx. A 500 here is normal and
  expected, not a server fault on your end.
- **Client-side validation errors** (like the shape-config one) happen *before* the request ever
  reaches Oracle — so they're not capacity, they're you. The endpoint URL in the payload
  (`request_endpoint`) confirms whether a call even left the building.
- **`RequestException: ... connection ... timed out`** is a network blip, correctly treated as
  transient — the loop rode straight through one during the test flight without flinching.

---

## Deployment & operations gotchas

- **Pull the right branch.** `git pull` reported `Already up to date` while the working files were
  stale, because the checked-out branch wasn't tracking the one that received the commits. The fix
  that always works: `git fetch origin` then `git reset --hard origin/<branch>`. (Safe here —
  `config.json` and logs are git-ignored, so a hard reset never touches them.)
- **A running process holds the *old* code in memory.** `git pull` updates files on disk; it does
  not patch a process that's already running. Always **restart** after pulling.
- **`config.json` is per-machine and git-ignored.** Pulls never overwrite it; each box keeps its
  own. (This is a feature — secrets stay local — but means config fixes are done on the box, not
  in git.)
- **Foreground scripts die with the terminal.** Closing the window kills the run. To detach you
  need a real background mechanism.
- **The Scheduled Task is the right backgrounding tool** (`-RunAsCurrentUser`): it survives both
  closing the terminal *and* reboots, and runs without an interactive login. `Start-Job` does
  **not** detach — it dies with the session.
- **Never run two provisioners at once.** Two concurrent runs could both land capacity and
  provision *two* instances, blowing the Always Free 2 OCPU / 12 GB cap. Stop the foreground run
  *before* starting the task. (Same reason the AD sweep is sequential, never parallel.)
- **`Ready` ≠ `Running`.** Registering a task installs it; it doesn't start it. With an at-startup
  trigger it won't run until a reboot unless you `Start-ScheduledTask` it manually the first time.
- **A tailing log is a *viewer*, not proof of life.** `Get-Content -Wait` looks identical whether
  the process is alive or frozen. Confirm the real thing:
  `(Get-ScheduledTask -TaskName '...').State` and watch for *new* log lines with fresh timestamps.
- **Verify reboot survival by actually rebooting once.** "It should restart" is theory until you've
  power-cycled the box and watched the task come back `Running` with a post-reboot log banner.
- **The Always Free A1 cap itself isn't stable — Oracle can and did lower it.** Console notice, 2026:
  the Ampere A1 allocation dropped from 4 OCPU/24 GB to 2 OCPU/12 GB. A hardcoded default
  (`$Ocpus`/`$MemoryInGBs` in `OciProvisioner.ps1`, `config.json.example`) silently goes stale when
  that happens — it doesn't fail loudly, it just requests more than Oracle will give you for free.
  The blast radius is worse on a **Pay As You Go** account than a Free Trial one: a trial account is
  capped by its trial credits, but PAYG has no spending governor, so an over-cap launch can succeed
  and quietly bill you instead of erroring. Re-check Oracle's current Always Free page after any
  "allocation changed" notice and update the defaults to match.

---

## How we worked (process lessons)

- **The operator was the sensor.** The automation ran on a remote PC the assistant couldn't see;
  every live bug surfaced because a human ran it and read the output. Reality contact is a role,
  not an afterthought.
- **Batch fixes to fit the feedback loop.** Each expedition cycle is slow (clone → run → wait), so
  remaining bugs were hunted *proactively* (adversarial review surfaced the AD-prefix and
  error-classification issues) and fixed in one push, instead of discovering them one slow cycle
  at a time.
- **Test before push.** The hermetic suite is the cheap, fast loop; the live remote is the
  expensive, slow one. Catching the StrictMode bug locally is the whole argument for keeping the
  fast loop honest.

---

## Post-acquisition risks (community-sourced, not yet exercised here)

Two risks distinct from "Out of host capacity" — these only bite *after* an instance has landed.
Gen 1 hasn't hit either yet, since no instance has landed during the live test flight. Sourced
from other operators' experience (r/oraclecloud's ["Resolving Oracle Cloud 'Out of Capacity'
issue"](https://www.reddit.com/r/oraclecloud/comments/on2e25/) thread), not from this project's
own live tenancy — treat as a documented risk to design around, not a confirmed local finding.

- **Stopping the instance can lose it.** Oracle un-reserves an Always Free instance's capacity a
  few hours after shutdown; restarting can hit the *same* "out of host capacity" error — on an
  instance you already had. Multiple operators learned this the hard way. If reconfiguration ever
  requires a stop, take a boot volume backup first and be prepared to terminate + recreate rather
  than stop/start, and accept that a recreate means re-fighting for capacity.
- **Genuinely idle instances can be reclaimed.** Oracle's Always Free reclamation policy flags
  compute instances that stay near-idle on CPU, network, and memory utilization. The thresholds
  were unpublished when this was first written; Oracle has since published them exactly (the
  Always Free Resources page): an instance counts as idle when, over a 7-day period, its
  95th-percentile CPU utilization is under 20%, network utilization is under 20%, and memory
  utilization is under 20% (the memory criterion applies to A1 shapes only). Measured against
  those numbers, the mitigation described below is weaker than it looks: a 120-second burst
  every 6 hours covers about 0.6% of the samples in a 7-day window, so it cannot lift a
  95th percentile, and it does nothing for the network or memory criteria at all. Treat the
  keep-alive as unproven against the published criteria, not as a guarantee. The community's
  low-effort mitigation is a
  periodic "dummy load" cron job on the instance that keeps utilization signals non-zero. Gen 1
  now ships this: a cloud-init `write_files` cron job is baked into the launch's `user_data`
  (`AntiIdleKeepAlive`, on by default, `--metadata` on the `oci compute instance launch` call)
  that briefly burns one core every 6h. It hasn't been exercised on a live instance yet — no
  instance has landed during the test flight — so it's tested hermetically (see
  `tests/Run-IntegrationTests.ps1`) but not yet reality-tested. Opt out with
  `AntiIdleKeepAlive: false` in `config.json`.

---

## Where Gen 1 stands

Running headless as a Scheduled Task, sweeping all configured Availability Domains each cycle,
classifying permanent vs transient failures, idempotent against reboots and re-runs, and set to
fire an ntfy push on success. **Live test flight in progress:** the loop is verified against the
live tenancy — real API calls, correct classification and retry of genuine capacity failures —
but a successful launch has not yet been observed. Capacity simply hasn't opened up in the target
region; the hunt continues. This doc will be updated when the first instance lands.

**Next (see the [Roadmap](../README.md#roadmap)):** cross-*region* rotation, and an optional
wait-for-RUNNING that surfaces the public IP in the success notification. (GitHub
Actions CI running the suite on every push — with status badge — has since shipped.)
