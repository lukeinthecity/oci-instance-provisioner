# Configuration

Everything needed to point the provisioner at your tenancy: prerequisites, first-time setup, the full configuration reference, and keeping credentials next to the script. For running it day to day, see [Operations](operations.md).

## Prerequisites

1. **Windows + PowerShell 5.1+** (built into Windows 10/11).
2. **OCI CLI** installed and configured:
   ```powershell
   # Install (see official docs for the latest one-liner)
   # https://docs.oracle.com/iaas/tools/oci-cli/latest/
   oci setup config      # generates your API key + ~/.oci/config
   ```
   Verify it works: `oci os ns get` should return your tenancy namespace.
3. **An SSH public key** (`.pub`) to inject into the instance. Generate one with `ssh-keygen` if needed.
4. **A home-region target.** Oracle requires Always Free compute instances to be created in
   your tenancy's **home region** — an A1 launch in any other region can never succeed on the
   free tier. Your `Region`, subnet, image, and Availability Domains must all be in the home
   region. Find it with `oci iam region-subscription list` (the home region is flagged in the
   output).
5. **IAM policies, if your user is not a tenancy administrator.** Your group needs these
   policy statements (see Oracle's
   [common policies](https://docs.oracle.com/en-us/iaas/Content/Identity/Concepts/commonpolicies.htm)):
   - `Allow group <your-group> to manage instance-family in compartment <compartment>`
   - `Allow group <your-group> to use virtual-network-family in compartment <compartment>`
   - `Allow group <your-group> to use volume-family in compartment <compartment>`
   - `Allow group <your-group> to read app-catalog-listing in tenancy`

   Without them, launches fail with `NotAuthorized`, and the script aborts — it treats
   authorization failures as permanent rather than retrying them.

## Setup

```powershell
# 1. Clone
git clone https://github.com/lukeinthecity/oci-instance-provisioner.git
cd oci-instance-provisioner

# 2. Create your local config from the template
Copy-Item .\config.json.example .\config.json

# 3. Edit config.json with your real values (see the table below)
notepad .\config.json
```

### Configuration reference

| Key                  | Required | Description                                                                 | Where to find it |
|----------------------|:--------:|-----------------------------------------------------------------------------|------------------|
| `CompartmentId`      | ✅       | OCID of the compartment to launch into (often your root tenancy OCID).      | Console → Identity → Compartments, or `oci iam compartment list` |
| `SubnetId`           | ✅       | OCID of the subnet for the instance's VNIC.                                 | Console → Networking → VCN → Subnets |
| `ImageId`            | ✅       | OCID of the OS image (e.g. an aarch64 Ubuntu/Oracle Linux build). Platform images roll off the list — only the three most recent versions of each distribution are listed — so re-run the lookup and refresh this value periodically; a pinned OCID quietly ages into an old build. | `oci compute image list --compartment-id <id> --shape VM.Standard.A1.Flex` |
| `AvailabilityDomain` | ✅       | **Full** AD name(s) incl. the tenancy prefix (e.g. `Uocm:US-ASHBURN-AD-1`) — bare `US-ASHBURN-AD-1` is rejected. A **single string** polls one AD; a **JSON array** sweeps several each cycle (see [below](#polling-one-vs-multiple-availability-domains)). | `oci iam availability-domain list --compartment-id <id> --query "data[].name" --raw-output` |
| `SshKeyPath`         | ✅       | Local path to your **public** key (`.pub`). Any absolute path works — it needn't be under your user profile. | e.g. `C:\Users\you\.ssh\id_ed25519.pub` |
| `NtfyTopic`          | ✅       | A unique ntfy.sh topic string. Subscribe to it in the ntfy app first.       | You pick it — make it long/random so it stays private |
| `Region`             | ⬜†      | Target region (e.g. `us-ashburn-1`). Must match your Subnet/Image/AD. If blank, the CLI's `~/.oci/config` region is used. | `oci iam region-subscription list` |
| `Shape`              | ⬜       | Compute shape. Default `VM.Standard.A1.Flex`.                               | — |
| `Ocpus` / `MemoryInGBs` | ⬜    | Flex shape sizing. Defaults `2` / `12` (full free allocation).             | — |
| `DisplayName`        | ⬜       | Instance display name. Default `oci-free-arm-instance`.                      | — |
| `AssignPublicIp`     | ⬜       | Whether to assign a public IP. Default `true`.                              | — |
| `AntiIdleKeepAlive`  | ⬜       | Bakes a cloud-init cron job into the launch that briefly burns one core every 6h, so Oracle's idle-instance reclamation never sees a genuinely idle box. Default `true`; set `false` to opt out. | — |
| `WaitForRunning`     | ⬜       | After launch, wait for the instance to reach RUNNING and put its **public IP** in the log + push. Default `false`. | — |
| `WaitTimeoutSeconds` | ⬜       | Max seconds to wait for RUNNING when `WaitForRunning` is on. Default `600`.  | — |
| `NtfyServer`         | ⬜       | ntfy base URL. Default `https://ntfy.sh`. Override to self-host.            | — |
| `BaseDelaySeconds`   | ⬜       | Base backoff between retries. Default `60`.                                 | — |
| `JitterSeconds`      | ⬜       | Max random jitter added to the base delay. Default `30`.                    | — |
| `OciCliConfigPath`   | ⬜       | Absolute path to your OCI CLI `config` file. Needed whenever the CLI can't find it at the default `~/.oci/config` — for **SYSTEM** runs (see [Operations](operations.md)), or if you keep `.oci` somewhere other than your user profile (see [Keeping `.oci` and `.ssh` next to the script](#keeping-oci-and-ssh-next-to-the-script)). | — |
| `LogPath`            | ⬜       | Custom log file path. Default: `provisioner.log` next to the script.        | — |
| `SuccessMarkerPath`  | ⬜       | Sentinel file written on success (enables idempotency). Default: `provisioner.success`. | — |

> † `Region` is technically optional but **strongly recommended** — leaving it blank relies on your `~/.oci/config` default, and a region mismatch fails on every attempt.

> `config.json`, `provisioner.log`, `provisioner.success`, key files, and the `.oci/` and `.ssh/` directories are all in `.gitignore` — they will never be committed.

### Polling one vs. multiple Availability Domains

Capacity frees up in different ADs at different moments, so your odds improve if you watch more
than one. It's your choice, set entirely by how you write `AvailabilityDomain`:

```jsonc
// One AD (default):
"AvailabilityDomain": "Uocm:US-ASHBURN-AD-1"

// Several — swept back-to-back each cycle, first one with capacity wins:
"AvailabilityDomain": ["Uocm:US-ASHBURN-AD-1", "Uocm:US-ASHBURN-AD-2", "Uocm:US-ASHBURN-AD-3"]
```

With a list, each retry cycle tries every AD in turn **with no delay between them**, stops the
instant one yields an instance, and only then backs off before the next sweep. They're tried
sequentially (never in parallel) on purpose — two simultaneous successes would provision two
instances and exceed the Always Free allocation.

## Keeping `.oci` and `.ssh` next to the script

The OCI CLI defaults to `~/.oci/config`, and most setup guides put your SSH keys in
`~/.ssh`. Neither location is required — you can keep both directories alongside the
script (e.g. `C:\Users\you\Workshop\oci-instance-provisioner\.oci\`) to keep everything
for this tool in one place. Both are `.gitignore`d, so nothing gets committed.

Three paths have to be updated together, and they live in **two different files** with
**two different escaping rules**:

1. **`config.json`** — point the CLI at the relocated config (JSON, so backslashes are
   doubled):

   ```json
   "OciCliConfigPath": "C:\\Users\\you\\Workshop\\oci-instance-provisioner\\.oci\\config"
   ```

2. **`.oci\config` itself** — the `key_file` entry inside it is an absolute path to your
   API private key, and moving the directory does *not* update it (INI, so single
   backslashes):

   ```ini
   key_file = C:\Users\you\Workshop\oci-instance-provisioner\.oci\oci_api_key.pem
   ```

3. **`config.json`** — the SSH public key (JSON again, doubled backslashes):

   ```json
   "SshKeyPath": "C:\\Users\\you\\Workshop\\oci-instance-provisioner\\.ssh\\id_ed25519.pub"
   ```

> [!TIP]
> Miss step 1 and the CLI silently falls back to `~/.oci/config`, so the error names the
> *old* home-directory path even though you changed nothing there — e.g.
> `Get-Acl : Cannot find path 'C:\Users\you\.oci\config'`. Miss step 2 and you get
> `FileNotFoundError: ...oci_api_key.pem` even though `OciCliConfigPath` is correct, because
> that path is read from inside the config file rather than from `config.json`.

> [!NOTE]
> Moving a private key between directories can change its inherited Windows ACLs. The OCI
> CLI warns (and can refuse to run) if `oci_api_key.pem` is readable by more than your own
> account — check with `Get-Acl .oci\oci_api_key.pem | Format-List` and tighten it with
> `icacls` if extra principals appear.

