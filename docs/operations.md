# Operations

Running the provisioner: interactively, as a background Scheduled Task, notifications, and what to do when something looks wrong. For first-time setup, see [Configuration](configuration.md).

## Usage

### Run it interactively

```powershell
.\OciProvisioner.ps1
```

You'll see timestamped attempts scroll by. Leave the window open; it stops on the first success
and sends your ntfy push.

By default the script reads `config.json` next to it. To point at a config stored elsewhere
(handy for the Scheduled-Task setup, or running multiple targets from separate configs), pass
`-ConfigPath`:

```powershell
.\OciProvisioner.ps1 -ConfigPath 'D:\secrets\oci.json'
```

### Run it as a background Scheduled Task

So it keeps running after reboots / power loss, register it from an elevated (Administrator)
PowerShell prompt. Two modes:

```powershell
# Least-privilege (recommended): runs as your own account, "whether logged on or not".
.\Register-ScheduledTask.ps1 -RunAsCurrentUser

# Or as NT AUTHORITY\SYSTEM (the original setup):
.\Register-ScheduledTask.ps1

Start-ScheduledTask -TaskName 'OCI-Instance-Provisioner'
```

Then just watch the log:

```powershell
Get-Content .\provisioner.log -Wait -Tail 20
```

> [!IMPORTANT]
> **The task fires on every startup, and the script keeps no memory of past success — except
> via its marker file.** A `provisioner.success` marker is written when an instance is secured;
> on subsequent runs the script sees it and exits without provisioning again. **Keep that marker
> (don't `.gitignore`-clean it away) or unregister the task once you've got your instance**,
> otherwise a reboot after deleting the marker would launch *another* instance and could exhaust
> your free-tier quota.

> [!WARNING]
> **Running as SYSTEM is a privilege/credentials trade-off.** (1) SYSTEM executes this script at
> every boot with `-ExecutionPolicy Bypass`, so ensure only administrators can write to the repo
> folder. (2) The OCI CLI looks for credentials in the *running user's* profile, so as SYSTEM it
> won't find the `~/.oci/config` you created — set `OciCliConfigPath` in `config.json` to that
> file's absolute path. Prefer `-RunAsCurrentUser` to avoid both issues.

To remove the task once you've got your instance:

```powershell
Unregister-ScheduledTask -TaskName 'OCI-Instance-Provisioner' -Confirm:$false
```

## Notifications via ntfy.sh

[ntfy.sh](https://ntfy.sh) is a free, no-signup push service.

1. Install the ntfy app (iOS / Android / web).
2. **Subscribe** to the exact topic string you put in `NtfyTopic`.
3. That's it — on success you'll get a push titled *"OCI Instance Secured"*. (With `WaitForRunning` on, if the instance launches and then goes terminal before reaching RUNNING, the push is titled *"OCI Instance Not Running"* instead, with the details in its body.)

> Topics are public by anyone who knows the string, so choose something long and unguessable.
> Running your own ntfy server? Set `NtfyServer` in `config.json` to its base URL.
> Turn on `WaitForRunning` and the push includes the instance's **public IP** — so the notification tells you exactly where to SSH.

## Troubleshooting

| Symptom | Likely cause / fix |
|---------|--------------------|
| `The OCI CLI ('oci') was not found on PATH` | Install the OCI CLI and reopen your shell. |
| `config.json could not be parsed as valid JSON` | Check for trailing commas / unescaped backslashes in paths (use `\\`). |
| `AvailabilityDomain ... is missing its tenancy prefix` | Use the **full** AD name (e.g. `abCD:US-ASHBURN-AD-1`) from `oci iam availability-domain list`. |
| Loops forever with `Out of host capacity` | Working as intended — capacity is genuinely unavailable. Leave it running. |
| **Aborts** with a "permanent error" (auth / not-found / quota / invalid request) | Not a capacity issue — the script now fails fast and prints the real CLI error. Fix the config and re-run. |
| Aborts citing the Always Free A1 limit | You already have an A1 instance (cap is 2 OCPU / 12 GB per tenancy). Terminate it, or lower `Ocpus`/`MemoryInGBs`. |
| Repeated 404s / `NotAuthorizedOrNotFound` | Region mismatch — set `Region` in `config.json` to match your Subnet/Image/AD, and run `oci setup config` to confirm auth. |
| Auth errors **only** under the SYSTEM Scheduled Task | SYSTEM can't see your user's `~/.oci/config`. Set `OciCliConfigPath` in `config.json`, or register with `-RunAsCurrentUser`. |
| `Get-Acl : Cannot find path '...\.oci\config'` after moving the folder | `OciCliConfigPath` isn't set, so the CLI fell back to the default `~/.oci/config`. See [Keeping `.oci` and `.ssh` next to the script](configuration.md#keeping-oci-and-ssh-next-to-the-script). |
| `FileNotFoundError: ...oci_api_key.pem` even though `OciCliConfigPath` is right | The `key_file` entry **inside** `.oci\config` still points at the old location — it isn't updated by moving the directory. |
| `SSH public key not found at ...` after moving the folder | Update `SshKeyPath` in `config.json` to the new absolute path. |
| No ntfy push but instance created | Confirm you subscribed to the **same** topic string; check the log for the warning line. |
| Push titled *"OCI Instance Not Running"* / log says the instance entered a terminal state | The instance launched, then terminated before reaching RUNNING. The success marker is normally still written, so the Scheduled Task will not relaunch on its own — unless the log says the marker could not be written, in which case it may relaunch. Clean up in the OCI console; to try again, delete `provisioner.success` next to the script and re-run. |

