#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic integration tests for OciProvisioner.ps1.

.DESCRIPTION
    Exercises the assembled script end-to-end WITHOUT touching Oracle Cloud or the
    network. The OCI CLI is replaced with a local 'oci.cmd' stub on PATH, and ntfy is
    pointed at a closed localhost port - or, in the capture scenarios, at a one-shot
    loopback listener - so a run never publishes a real push.

    Each scenario runs the real script in a child PowerShell process and asserts on its
    exit code, console output, the success-marker file, and the durable log. The script
    exits non-zero if any assertion fails, so it is safe to wire into CI.

.EXAMPLE
    .\tests\Run-IntegrationTests.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

# Resolve the script under test relative to this file (no hard-coded paths).
$ScriptUnderTest = (Resolve-Path (Join-Path $PSScriptRoot '..\OciProvisioner.ps1')).Path
$ExampleConfig   = (Resolve-Path (Join-Path $PSScriptRoot '..\config.json.example')).Path
$SandboxRoot     = Join-Path $env:TEMP ('ociprov_tests_{0}' -f $PID)

# ---- tiny assertion harness ------------------------------------------------
$script:Pass = 0
$script:Fail = 0
function Assert($Condition, $Message) {
    if ($Condition) {
        $script:Pass++
        Write-Host "    [PASS] $Message" -ForegroundColor Green
    } else {
        $script:Fail++
        Write-Host "    [FAIL] $Message" -ForegroundColor Red
    }
}

# ---- fixtures --------------------------------------------------------------
function New-TestDir([string]$Name) {
    $d = Join-Path $SandboxRoot $Name
    New-Item -ItemType Directory -Path $d -Force | Out-Null
    Copy-Item $ScriptUnderTest (Join-Path $d 'OciProvisioner.ps1')
    return $d
}
function New-SuccessOci([string]$Dir) {
    # A stub OCI CLI: prints a real-looking instance OCID to stdout AND a harmless
    # notice to stderr, then exits 0 -- the exact shape that broke the original script.
    # When python is present (the real OCI CLI requires it), the stub also validates that
    # --shape-config survived the PowerShell -> native-exe boundary as real JSON, so a
    # regression in quote-escaping makes this stub exit 1 just like the real CLI does.
    @'
import sys, json, base64
a = sys.argv[1:]
try:
    json.loads(a[a.index("--shape-config") + 1])
except Exception:
    sys.exit(3)
# --metadata is optional (anti-idle keep-alive can be disabled); only validate when
# present. Same native-exe quote-escaping boundary as --shape-config, so this is an
# identical regression guard: confirm it survived as real JSON AND that the
# base64-encoded user_data decodes back to the cloud-init content we expect.
if "--metadata" in a:
    try:
        meta = json.loads(a[a.index("--metadata") + 1])
        decoded = base64.b64decode(meta["user_data"]).decode("utf-8")
        assert "cloud-config" in decoded
    except Exception:
        sys.exit(4)
sys.exit(0)
'@ | Set-Content -Path (Join-Path $Dir 'validate_shape.py') -Encoding ASCII
    @'
@echo off
echo oci-was-called>> "%~dp0oci_called.txt"
echo %* >> "%~dp0oci_args.txt"
where python >nul 2>nul
if errorlevel 1 goto emit
python "%~dp0validate_shape.py" %*
if errorlevel 1 (
  echo ServiceError: launch argument failed validation ^(shape_config or metadata^). 1>&2
  exit /b 1
)
:emit
echo {"data": {"id": "ocid1.instance.oc1.iad.aaaaexamplefake"}}
echo WARNING: a harmless non-fatal notice 1>&2
exit /b 0
'@ | Set-Content -Path (Join-Path $Dir 'oci.cmd') -Encoding ASCII
}
function New-FailingOci([string]$Dir) {
    # Simulates "Out of host capacity": writes to stderr and exits non-zero.
    @'
@echo off
echo ServiceError: Out of host capacity. 1>&2
exit /b 1
'@ | Set-Content -Path (Join-Path $Dir 'oci.cmd') -Encoding ASCII
}
function New-PermanentlyFailingOci([string]$Dir) {
    # Simulates a non-retryable error (bad AD / auth / not found): the API returns
    # 404 NotAuthorizedOrNotFound. The script must FAIL FAST, not loop on "capacity".
    @'
@echo off
echo oci-was-called>> "%~dp0oci_called.txt"
echo ServiceError: NotAuthorizedOrNotFound. Authorization failed or requested resource not found. 1>&2
exit /b 1
'@ | Set-Content -Path (Join-Path $Dir 'oci.cmd') -Encoding ASCII
}
function New-CliUsageErrorOci([string]$Dir) {
    # Simulates the real-world bug this scenario guards against: a stale/buggy script splices
    # an entire multi-AD array into a single --availability-domain argument, and the OCI CLI
    # (a Click app) rejects it as a usage error BEFORE ever making an API call. The script must
    # treat this as fatal, not as an unclassified "will retry" failure.
    @'
@echo off
echo oci-was-called>> "%~dp0oci_called.txt"
echo Usage: oci compute instance launch [OPTIONS] 1>&2
echo Error: Got unexpected extra arguments (abCD:US-ASHBURN-AD-2 abCD:US-ASHBURN-AD-3) 1>&2
exit /b 2
'@ | Set-Content -Path (Join-Path $Dir 'oci.cmd') -Encoding ASCII
}
function New-MissingKeyFileOci([string]$Dir) {
    # Simulates a relocated .oci directory whose config was found but whose 'key_file' entry
    # still points at the old private-key path. The Python SDK raises FileNotFoundError before
    # any request leaves the machine. Deliberately does NOT emit "does not exist" (the Get-Acl
    # wording that happens to accompany a MISSING config file): that string was already in
    # $permanentSignatures, so including it here would let the test pass without the dedicated
    # credential branch actually doing anything. This wording alone previously matched no
    # signature at all and fell through to "unclassified - will retry": an infinite loop on a
    # permanent config error.
    @'
@echo off
echo oci-was-called>> "%~dp0oci_called.txt"
echo FileNotFoundError: [Errno 2] No such file or directory: 'C:\Users\test\.oci\oci_api_key.pem' 1>&2
exit /b 1
'@ | Set-Content -Path (Join-Path $Dir 'oci.cmd') -Encoding ASCII
}
function New-AdSelectiveOci([string]$Dir) {
    # Capacity ONLY in AD-3: fails "Out of host capacity" for AD-1/AD-2, succeeds for AD-3.
    # Records each invocation's args so the test can confirm all three ADs were swept.
    @'
@echo off
echo %* >> "%~dp0oci_args.txt"
echo %*| findstr /C:"AD-3" >nul
if errorlevel 1 (
  echo ServiceError: Out of host capacity. 1>&2
  exit /b 1
)
echo {"data": {"id": "ocid1.instance.oc1.iad.aaaaexamplefake"}}
exit /b 0
'@ | Set-Content -Path (Join-Path $Dir 'oci.cmd') -Encoding ASCII
}
function New-WaitForRunningOci([string]$Dir) {
    # Branches on subcommand: 'list-vnics' returns a VNIC with a public IP, 'instance get'
    # (the state poll) reports RUNNING on the first call, and anything else (the launch)
    # returns the instance OCID. Lets the WaitForRunning path be exercised end-to-end with
    # no Oracle and no real waiting. Records args with a SPACE before '>>': a trailing
    # numeric argument would otherwise make cmd parse '600>>file' as a file-descriptor
    # redirect and silently drop the line - see the space-before-'>>' fix applied above.
    # Faithful to the real CLI on one point that matters here: 'instance get' has no
    # --wait-for-state option, so the stub rejects it with a Click-style usage error and
    # exit 2 instead of accepting any flags. A regression to the waiter flags then fails
    # the wait in the test exactly as it does live.
    @'
@echo off
echo %* >> "%~dp0oci_args.txt"
echo %*| findstr /C:"list-vnics" >nul
if not errorlevel 1 (
  echo {"data": [{"public-ip": "203.0.113.42"}]}
  exit /b 0
)
echo %*| findstr /C:"instance get" >nul
if errorlevel 1 goto launch
echo %*| findstr /C:"--wait-for-state" >nul
if not errorlevel 1 (
  echo Usage: oci compute instance get [OPTIONS] 1>&2
  echo Error: No such option: --wait-for-state 1>&2
  exit /b 2
)
echo {"data": {"lifecycle-state": "RUNNING"}}
exit /b 0
:launch
echo {"data": {"id": "ocid1.instance.oc1.iad.aaaaexamplefake"}}
exit /b 0
'@ | Set-Content -Path (Join-Path $Dir 'oci.cmd') -Encoding ASCII
}
function New-SlowToRunOci([string]$Dir) {
    # Same shape as New-WaitForRunningOci, but 'instance get' reports PROVISIONING on the
    # first two calls and RUNNING only on the third, so the poll loop really iterates and
    # sleeps. The call count lives in a file next to the stub (each scenario gets a fresh
    # test dir, so it starts clean): read with 'set /p', bumped with 'set /a', written back.
    # The write-back puts the redirect FIRST ('>file echo N'): 'echo 1>file' would be parsed
    # as a file-descriptor redirect - the same trap as the space-before-'>>' note above.
    @'
@echo off
echo %* >> "%~dp0oci_args.txt"
echo %*| findstr /C:"list-vnics" >nul
if not errorlevel 1 (
  echo {"data": [{"public-ip": "203.0.113.42"}]}
  exit /b 0
)
echo %*| findstr /C:"instance get" >nul
if errorlevel 1 goto launch
echo %*| findstr /C:"--wait-for-state" >nul
if not errorlevel 1 (
  echo Usage: oci compute instance get [OPTIONS] 1>&2
  echo Error: No such option: --wait-for-state 1>&2
  exit /b 2
)
set count=0
if exist "%~dp0get_count.txt" set /p count=<"%~dp0get_count.txt"
set /a count+=1
>"%~dp0get_count.txt" echo %count%
if %count% GEQ 3 goto running
echo {"data": {"lifecycle-state": "PROVISIONING"}}
exit /b 0
:running
echo {"data": {"lifecycle-state": "RUNNING"}}
exit /b 0
:launch
echo {"data": {"id": "ocid1.instance.oc1.iad.aaaaexamplefake"}}
exit /b 0
'@ | Set-Content -Path (Join-Path $Dir 'oci.cmd') -Encoding ASCII
}
function New-FlakyGetOci([string]$Dir) {
    # The FIRST 'instance get' fails the way a throttled/blipped call does (an error line on
    # stderr, exit 3); the second reports RUNNING. Guards the rule that one failed poll is
    # transient: it must not abort the wait or skip the list-vnics lookup. Same call-count
    # file mechanics as New-SlowToRunOci.
    @'
@echo off
echo %* >> "%~dp0oci_args.txt"
echo %*| findstr /C:"list-vnics" >nul
if not errorlevel 1 (
  echo {"data": [{"public-ip": "203.0.113.42"}]}
  exit /b 0
)
echo %*| findstr /C:"instance get" >nul
if errorlevel 1 goto launch
echo %*| findstr /C:"--wait-for-state" >nul
if not errorlevel 1 (
  echo Usage: oci compute instance get [OPTIONS] 1>&2
  echo Error: No such option: --wait-for-state 1>&2
  exit /b 2
)
set count=0
if exist "%~dp0get_count.txt" set /p count=<"%~dp0get_count.txt"
set /a count+=1
>"%~dp0get_count.txt" echo %count%
if %count% GEQ 2 goto running
echo ServiceError: TooManyRequests. Simulated transient failure. 1>&2
exit /b 3
:running
echo {"data": {"lifecycle-state": "RUNNING"}}
exit /b 0
:launch
echo {"data": {"id": "ocid1.instance.oc1.iad.aaaaexamplefake"}}
exit /b 0
'@ | Set-Content -Path (Join-Path $Dir 'oci.cmd') -Encoding ASCII
}
function New-NeverRunningOci([string]$Dir) {
    # 'instance get' reports PROVISIONING on every call, so the wait can only end through
    # the timeout path. list-vnics still answers, to prove the IP lookup runs after a
    # timed-out wait.
    @'
@echo off
echo %* >> "%~dp0oci_args.txt"
echo %*| findstr /C:"list-vnics" >nul
if not errorlevel 1 (
  echo {"data": [{"public-ip": "203.0.113.42"}]}
  exit /b 0
)
echo %*| findstr /C:"instance get" >nul
if errorlevel 1 goto launch
echo %*| findstr /C:"--wait-for-state" >nul
if not errorlevel 1 (
  echo Usage: oci compute instance get [OPTIONS] 1>&2
  echo Error: No such option: --wait-for-state 1>&2
  exit /b 2
)
echo {"data": {"lifecycle-state": "PROVISIONING"}}
exit /b 0
:launch
echo {"data": {"id": "ocid1.instance.oc1.iad.aaaaexamplefake"}}
exit /b 0
'@ | Set-Content -Path (Join-Path $Dir 'oci.cmd') -Encoding ASCII
}
function New-TerminatedOci([string]$Dir) {
    # 'instance get' reports TERMINATED on the first call (OCI has no ERROR state: an
    # instance that will never run shows up as TERMINATING/TERMINATED). list-vnics would
    # still answer if asked - so the scenario can prove it was NOT asked.
    @'
@echo off
echo %* >> "%~dp0oci_args.txt"
echo %*| findstr /C:"list-vnics" >nul
if not errorlevel 1 (
  echo {"data": [{"public-ip": "203.0.113.42"}]}
  exit /b 0
)
echo %*| findstr /C:"instance get" >nul
if errorlevel 1 goto launch
echo %*| findstr /C:"--wait-for-state" >nul
if not errorlevel 1 (
  echo Usage: oci compute instance get [OPTIONS] 1>&2
  echo Error: No such option: --wait-for-state 1>&2
  exit /b 2
)
echo {"data": {"lifecycle-state": "TERMINATED"}}
exit /b 0
:launch
echo {"data": {"id": "ocid1.instance.oc1.iad.aaaaexamplefake"}}
exit /b 0
'@ | Set-Content -Path (Join-Path $Dir 'oci.cmd') -Encoding ASCII
}
function New-TerminatingOci([string]$Dir) {
    # Same shape as New-TerminatedOci, but 'instance get' reports TERMINATING - the
    # other arm of the terminal-state condition, previously unexercised.
    @'
@echo off
echo %* >> "%~dp0oci_args.txt"
echo %*| findstr /C:"list-vnics" >nul
if not errorlevel 1 (
  echo {"data": [{"public-ip": "203.0.113.42"}]}
  exit /b 0
)
echo %*| findstr /C:"instance get" >nul
if errorlevel 1 goto launch
echo %*| findstr /C:"--wait-for-state" >nul
if not errorlevel 1 (
  echo Usage: oci compute instance get [OPTIONS] 1>&2
  echo Error: No such option: --wait-for-state 1>&2
  exit /b 2
)
echo {"data": {"lifecycle-state": "TERMINATING"}}
exit /b 0
:launch
echo {"data": {"id": "ocid1.instance.oc1.iad.aaaaexamplefake"}}
exit /b 0
'@ | Set-Content -Path (Join-Path $Dir 'oci.cmd') -Encoding ASCII
}
function New-AlwaysFailingGetOci([string]$Dir) {
    # EVERY 'instance get' fails (exit 3, throttling shape), so no lifecycle state is
    # ever parsed: the wait can only end at the deadline, through the "could not be
    # determined" message. list-vnics still answers, to prove the IP lookup still runs.
    @'
@echo off
echo %* >> "%~dp0oci_args.txt"
echo %*| findstr /C:"list-vnics" >nul
if not errorlevel 1 (
  echo {"data": [{"public-ip": "203.0.113.42"}]}
  exit /b 0
)
echo %*| findstr /C:"instance get" >nul
if errorlevel 1 goto launch
echo %*| findstr /C:"--wait-for-state" >nul
if not errorlevel 1 (
  echo Usage: oci compute instance get [OPTIONS] 1>&2
  echo Error: No such option: --wait-for-state 1>&2
  exit /b 2
)
echo ServiceError: TooManyRequests. Simulated persistent failure. 1>&2
exit /b 3
:launch
echo {"data": {"id": "ocid1.instance.oc1.iad.aaaaexamplefake"}}
exit /b 0
'@ | Set-Content -Path (Join-Path $Dir 'oci.cmd') -Encoding ASCII
}
function New-UnparseableGetOci([string]$Dir) {
    # 'instance get' exits 0 but returns output with no lifecycle-state in it (a changed
    # response shape, a proxy banner, anything non-JSON): no state is ever parsed, so
    # the wait must end at the deadline with the "could not be determined" message.
    @'
@echo off
echo %* >> "%~dp0oci_args.txt"
echo %*| findstr /C:"list-vnics" >nul
if not errorlevel 1 (
  echo {"data": [{"public-ip": "203.0.113.42"}]}
  exit /b 0
)
echo %*| findstr /C:"instance get" >nul
if errorlevel 1 goto launch
echo %*| findstr /C:"--wait-for-state" >nul
if not errorlevel 1 (
  echo Usage: oci compute instance get [OPTIONS] 1>&2
  echo Error: No such option: --wait-for-state 1>&2
  exit /b 2
)
echo this-is-not-json-and-has-no-lifecycle-state
exit /b 0
:launch
echo {"data": {"id": "ocid1.instance.oc1.iad.aaaaexamplefake"}}
exit /b 0
'@ | Set-Content -Path (Join-Path $Dir 'oci.cmd') -Encoding ASCII
}
function New-UnparseableAfterProvisioningOci([string]$Dir) {
    # The FIRST 'instance get' parses cleanly as PROVISIONING; every later poll exits 0
    # with unparseable output. Guards the rule that a garbled exit-0 poll must NOT erase
    # the last parsed state: the deadline message must still say "Still 'PROVISIONING'",
    # never "could not be determined". Same call-count file mechanics as the other stubs.
    @'
@echo off
echo %* >> "%~dp0oci_args.txt"
echo %*| findstr /C:"list-vnics" >nul
if not errorlevel 1 (
  echo {"data": [{"public-ip": "203.0.113.42"}]}
  exit /b 0
)
echo %*| findstr /C:"instance get" >nul
if errorlevel 1 goto launch
echo %*| findstr /C:"--wait-for-state" >nul
if not errorlevel 1 (
  echo Usage: oci compute instance get [OPTIONS] 1>&2
  echo Error: No such option: --wait-for-state 1>&2
  exit /b 2
)
set count=0
if exist "%~dp0get_count.txt" set /p count=<"%~dp0get_count.txt"
set /a count+=1
>"%~dp0get_count.txt" echo %count%
if %count% GEQ 2 goto garbled
echo {"data": {"lifecycle-state": "PROVISIONING"}}
exit /b 0
:garbled
echo this-is-not-json-and-has-no-lifecycle-state
exit /b 0
:launch
echo {"data": {"id": "ocid1.instance.oc1.iad.aaaaexamplefake"}}
exit /b 0
'@ | Set-Content -Path (Join-Path $Dir 'oci.cmd') -Encoding ASCII
}
function New-VnicFailingOci([string]$Dir) {
    # 'instance get' reports RUNNING, but 'list-vnics' fails (exit 1 with an error line):
    # the failure must be logged with the CLI's own text, and the run must still succeed
    # (the instance is provisioned; the lookup is best-effort).
    @'
@echo off
echo %* >> "%~dp0oci_args.txt"
echo %*| findstr /C:"list-vnics" >nul
if not errorlevel 1 (
  echo ServiceError: Simulated VNIC lookup failure. 1>&2
  exit /b 1
)
echo %*| findstr /C:"instance get" >nul
if errorlevel 1 goto launch
echo %*| findstr /C:"--wait-for-state" >nul
if not errorlevel 1 (
  echo Usage: oci compute instance get [OPTIONS] 1>&2
  echo Error: No such option: --wait-for-state 1>&2
  exit /b 2
)
echo {"data": {"lifecycle-state": "RUNNING"}}
exit /b 0
:launch
echo {"data": {"id": "ocid1.instance.oc1.iad.aaaaexamplefake"}}
exit /b 0
'@ | Set-Content -Path (Join-Path $Dir 'oci.cmd') -Encoding ASCII
}
function New-Key([string]$Dir) {
    Set-Content -Path (Join-Path $Dir 'key.pub') -Value 'ssh-ed25519 AAAAtest test@host' -Encoding ASCII
}
function New-ValidConfig {
    param(
        [string]$Dir,
        [string]$NtfyServer = 'https://ntfy.sh',
        [int]$BaseDelay = 60,
        [int]$Jitter = 30,
        [string]$AvailabilityDomain = 'abCD:US-ASHBURN-AD-1',
        [string]$Region = ''
    )
    ([ordered]@{
        CompartmentId      = 'ocid1.tenancy.oc1.aaaareal'
        SubnetId           = 'ocid1.subnet.oc1.iad.aaaareal'
        ImageId            = 'ocid1.image.oc1.iad.aaaareal'
        AvailabilityDomain = $AvailabilityDomain
        SshKeyPath         = (Join-Path $Dir 'key.pub')
        NtfyTopic          = 'hermetic-test-topic'
        NtfyServer         = $NtfyServer
        Region             = $Region
        BaseDelaySeconds   = $BaseDelay
        JitterSeconds      = $Jitter
    } | ConvertTo-Json) | Set-Content -Path (Join-Path $Dir 'config.json') -Encoding UTF8
}

# Run the script under test in a child process; capture exit code + combined output
# without letting the child's stderr become a terminating error in this harness.
function Invoke-Provisioner([string]$Dir) {
    $script  = Join-Path $Dir 'OciProvisioner.ps1'
    $oldPath = $env:PATH
    $env:PATH = "$Dir;$env:PATH"
    try {
        $out = & {
            $ErrorActionPreference = 'Continue'
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script 2>&1 | ForEach-Object { "$_" }
        } | Out-String
    } finally { $env:PATH = $oldPath }
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Out = $out }
}

# Start a one-shot loopback HTTP listener that captures the provisioner's ntfy
# push. A raw TcpListener in a child process - no http.sys, so no URL-ACL or
# admin requirement - writes the request's headers and body to a capture file.
# This is what makes the push itself testable (CC26-F1): every non-capture
# scenario points ntfy at a closed port, where nothing about the push (body,
# title, tags) is observable at all.
function Start-NtfyCapture([string]$Dir) {
    $capturePath = Join-Path $Dir 'ntfy-capture.txt'
    $readyPath   = Join-Path $Dir 'ntfy-listener-ready.txt'
    $listenerScript = Join-Path $Dir 'ntfy-listener.ps1'
    @'
param([int]$Port, [string]$CapturePath, [string]$ReadyPath)
$ErrorActionPreference = 'Stop'
$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $Port)
$listener.Start()
Set-Content -Path $ReadyPath -Value $listener.LocalEndpoint.Port -Encoding ASCII
try {
    $deadline = (Get-Date).AddSeconds(120)
    while ((Get-Date) -lt $deadline -and -not $listener.Pending()) { Start-Sleep -Milliseconds 200 }
    if (-not $listener.Pending()) { exit 2 }
    $client = $listener.AcceptTcpClient()
    $stream = $client.GetStream()
    $reader = New-Object System.IO.StreamReader($stream)
    $headers = @{}
    while ($true) {
        $line = $reader.ReadLine()
        if ([string]::IsNullOrEmpty($line)) { break }
        $idx = $line.IndexOf(':')
        if ($idx -gt 0) { $headers[$line.Substring(0, $idx).Trim()] = $line.Substring($idx + 1).Trim() }
    }
    $length = 0
    if ($headers.ContainsKey('Content-Length')) { $length = [int]$headers['Content-Length'] }
    $body = ''
    if ($length -gt 0) {
        $buf = New-Object char[] $length
        $read = 0
        while ($read -lt $length) {
            $n = $reader.Read($buf, $read, $length - $read)
            if ($n -le 0) { break }
            $read += $n
        }
        $body = -join $buf
    }
    $response = "HTTP/1.1 200 OK`r`nContent-Length: 0`r`nConnection: close`r`n`r`n"
    $bytes = [System.Text.Encoding]::ASCII.GetBytes($response)
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush()
    $client.Close()
    @(
        "Title: $($headers['Title'])"
        "Tags: $($headers['Tags'])"
        "Priority: $($headers['Priority'])"
        "Body: $body"
    ) | Set-Content -Path $CapturePath -Encoding UTF8
} finally {
    $listener.Stop()
}
'@ | Set-Content -Path $listenerScript -Encoding ASCII
    # The listener binds port 0 itself and writes the chosen port into the ready
    # file, so no other process can take the port between selection and bind.
    $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$listenerScript`"", 0, "`"$capturePath`"", "`"$readyPath`"") -WindowStyle Hidden -PassThru
    $readyDeadline = (Get-Date).AddSeconds(15)
    while (-not (Test-Path $readyPath) -and (Get-Date) -lt $readyDeadline) { Start-Sleep -Milliseconds 250 }
    if (-not (Test-Path $readyPath)) {
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        throw "ntfy capture listener did not start within 15s"
    }
    # The ready file can be visible before its content is flushed, so read it in
    # a retry loop until the port parses - a single read could race the write.
    $port = 0
    $portDeadline = (Get-Date).AddSeconds(5)
    while ($port -le 0 -and (Get-Date) -lt $portDeadline) {
        try { $port = [int](Get-Content $readyPath -Raw -ErrorAction Stop).Trim() }
        catch { Start-Sleep -Milliseconds 250 }
    }
    if ($port -le 0) {
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        throw "ntfy capture listener did not report a port"
    }
    return [pscustomobject]@{ Port = $port; CapturePath = $capturePath; Process = $proc }
}

function Wait-NtfyCapture($Capture, [int]$TimeoutSeconds = 15) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while (-not (Test-Path $Capture.CapturePath) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 250 }
    if (Test-Path $Capture.CapturePath) { return (Get-Content $Capture.CapturePath -Raw) }
    return ''
}

function Stop-NtfyCapture($Capture) {
    if ($Capture.Process -and -not $Capture.Process.HasExited) {
        Stop-Process -Id $Capture.Process.Id -Force -ErrorAction SilentlyContinue
    }
}

# ---- run -------------------------------------------------------------------
if (Test-Path $SandboxRoot) { Remove-Item $SandboxRoot -Recurse -Force }
New-Item -ItemType Directory -Path $SandboxRoot -Force | Out-Null
Write-Host "Running OciProvisioner integration tests..." -ForegroundColor Cyan

try {
    # --- Scenario 1: missing config.json => clean fatal exit ---
    Write-Host "`n[1] Missing config.json"
    $d = New-TestDir '1-missing'
    $r = Invoke-Provisioner $d
    Assert ($r.ExitCode -eq 1)                              "exits 1"
    Assert ($r.Out -match 'Configuration file not found')   "prints clean 'not found' guidance"
    Assert ($r.Out -notmatch 'CategoryInfo')                "no raw PowerShell error blob"
    Assert ((Get-Content (Join-Path $d 'provisioner.log') -Raw) -match 'Configuration file not found') `
        "ALSO logs the fatal error to file (not console-only) - critical under a headless Scheduled Task"

    # --- Scenario 2: placeholder config (the shipped example) => lists all keys ---
    Write-Host "`n[2] Placeholder config (config.json.example)"
    $d = New-TestDir '2-placeholder'
    Copy-Item $ExampleConfig (Join-Path $d 'config.json')
    $r = Invoke-Provisioner $d
    Assert ($r.ExitCode -eq 1)                                                          "exits 1"
    Assert ($r.Out -match 'missing or contains placeholder values')                     "explains the problem"
    foreach ($k in 'CompartmentId','SubnetId','ImageId','AvailabilityDomain','SshKeyPath','NtfyTopic') {
        Assert ($r.Out -match $k) "flags placeholder '$k'"
    }

    # --- Scenario 3: idempotency (marker present) => skip, never call oci ---
    Write-Host "`n[3] Idempotency: success marker present"
    $d = New-TestDir '3-idempotent'
    New-SuccessOci $d; New-Key $d; New-ValidConfig -Dir $d
    Set-Content (Join-Path $d 'provisioner.success') 'prior run' -Encoding UTF8
    $r = Invoke-Provisioner $d
    Assert ($r.ExitCode -eq 0)                                  "exits 0"
    Assert ($r.Out -match 'already provisioned')                "reports already provisioned"
    Assert (-not (Test-Path (Join-Path $d 'oci_called.txt')))   "does NOT invoke oci"

    # --- Scenario 4: success path with stderr noise (the critical fix) ---
    Write-Host "`n[4] Success path (OCID on stdout + noise on stderr)"
    $d = New-TestDir '4-success'
    New-SuccessOci $d; New-Key $d
    New-ValidConfig -Dir $d -NtfyServer 'http://127.0.0.1:1'   # closed port => push fails fast & safe
    $r = Invoke-Provisioner $d
    Assert ($r.ExitCode -eq 0)                                  "exits 0"
    Assert (Test-Path (Join-Path $d 'oci_called.txt'))          "invoked oci"
    Assert ($r.Out -match 'Instance secured')                   "detected success despite stderr"
    Assert (Test-Path (Join-Path $d 'provisioner.success'))     "wrote success marker"
    Assert ((Get-Content (Join-Path $d 'provisioner.success') -Raw) -match 'ocid1\.instance\.oc1')  "marker records the OCID"
    Assert ($r.Out -match 'notification failed')                "ntfy failure handled gracefully (non-fatal)"

    # --- Scenario 5: failure path routes to backoff (no crash, keeps retrying) ---
    Write-Host "`n[5] Failure path => jitter backoff"
    $d = New-TestDir '5-backoff'
    New-FailingOci $d; New-Key $d; New-ValidConfig -Dir $d -BaseDelay 1 -Jitter 0
    $oldPath = $env:PATH; $env:PATH = "$d;$env:PATH"
    try {
        $proc = Start-Process -FilePath 'powershell.exe' `
            -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',(Join-Path $d 'OciProvisioner.ps1') `
            -WorkingDirectory $d -WindowStyle Hidden -PassThru
        Start-Sleep -Seconds 4
        if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }
    } finally { $env:PATH = $oldPath }
    $log = if (Test-Path (Join-Path $d 'provisioner.log')) { Get-Content (Join-Path $d 'provisioner.log') -Raw } else { '' }
    Assert ($log -match 'Out of host capacity') "surfaced the real CLI failure reason"
    Assert ($log -match 'will retry')           "classified capacity error as transient"
    Assert ($log -match 'Backing off')          "entered jitter backoff and kept retrying"

    # --- Scenario 6: bare AvailabilityDomain (missing tenancy prefix) => fail fast ---
    Write-Host "`n[6] Bare AvailabilityDomain (no tenancy prefix)"
    $d = New-TestDir '6-bare-ad'
    New-SuccessOci $d; New-Key $d
    New-ValidConfig -Dir $d -AvailabilityDomain 'US-ASHBURN-AD-1'   # no colon => invalid
    $r = Invoke-Provisioner $d
    Assert ($r.ExitCode -eq 1)                                   "exits 1"
    Assert ($r.Out -match 'missing its tenancy prefix')          "explains the AD-prefix problem"
    Assert (-not (Test-Path (Join-Path $d 'oci_called.txt')))    "fails preflight before invoking oci"

    # --- Scenario 7: permanent API error => abort fast, do NOT loop on "capacity" ---
    Write-Host "`n[7] Permanent error (NotAuthorizedOrNotFound)"
    $d = New-TestDir '7-permanent'
    New-PermanentlyFailingOci $d; New-Key $d; New-ValidConfig -Dir $d -BaseDelay 1 -Jitter 0
    $r = Invoke-Provisioner $d
    Assert ($r.ExitCode -eq 1)                                   "exits 1 (does not loop forever)"
    Assert ($r.Out -match 'Non-retryable')                       "labels it non-retryable"
    Assert ($r.Out -match 'NotAuthorizedOrNotFound')             "surfaces the real CLI error"
    Assert ($r.Out -notmatch 'Backing off')                      "does NOT enter the backoff loop"

    # --- Scenario 8: Region pins --region in the launch args ---
    Write-Host "`n[8] Region => --region passed to oci"
    $d = New-TestDir '8-region'
    New-SuccessOci $d; New-Key $d
    New-ValidConfig -Dir $d -NtfyServer 'http://127.0.0.1:1' -Region 'us-ashburn-1'
    $r = Invoke-Provisioner $d
    $ociArgs = if (Test-Path (Join-Path $d 'oci_args.txt')) { Get-Content (Join-Path $d 'oci_args.txt') -Raw } else { '' }
    Assert ($r.ExitCode -eq 0)                                   "exits 0"
    Assert ($ociArgs -match '--region us-ashburn-1')             "passed --region to the CLI"

    # --- Scenario 9: multi-AD sweep => lands on whichever AD has capacity, in one cycle ---
    Write-Host "`n[9] Multi-AD sweep (capacity only in AD-3)"
    $d = New-TestDir '9-multi-ad'
    New-AdSelectiveOci $d; New-Key $d
    ([ordered]@{
        CompartmentId      = 'ocid1.tenancy.oc1.aaaareal'
        SubnetId           = 'ocid1.subnet.oc1.iad.aaaareal'
        ImageId            = 'ocid1.image.oc1.iad.aaaareal'
        AvailabilityDomain = @('abCD:US-ASHBURN-AD-1', 'abCD:US-ASHBURN-AD-2', 'abCD:US-ASHBURN-AD-3')
        SshKeyPath         = (Join-Path $d 'key.pub')
        NtfyTopic          = 'hermetic-test-topic'
        NtfyServer         = 'http://127.0.0.1:1'
        Region             = 'us-ashburn-1'
        BaseDelaySeconds   = 1
        JitterSeconds      = 0
    } | ConvertTo-Json) | Set-Content -Path (Join-Path $d 'config.json') -Encoding UTF8
    $r = Invoke-Provisioner $d
    $ociArgs = if (Test-Path (Join-Path $d 'oci_args.txt')) { Get-Content (Join-Path $d 'oci_args.txt') -Raw } else { '' }
    Assert ($r.ExitCode -eq 0)                       "exits 0 (found capacity during the sweep)"
    Assert ($r.Out -match 'Instance secured')        "secured an instance"
    Assert ($ociArgs -match 'AD-1')                  "tried AD-1"
    Assert ($ociArgs -match 'AD-2')                  "tried AD-2 (no delay after AD-1's miss)"
    Assert ($ociArgs -match 'AD-3')                  "tried AD-3 (where capacity was) in the same sweep"

    # --- Scenario 10: anti-idle keep-alive is ON by default => --metadata passed ---
    Write-Host "`n[10] Anti-idle keep-alive (default: enabled)"
    $d = New-TestDir '10-antiidle-default'
    New-SuccessOci $d; New-Key $d
    New-ValidConfig -Dir $d -NtfyServer 'http://127.0.0.1:1'   # no AntiIdleKeepAlive key => default true
    $r = Invoke-Provisioner $d
    $ociArgs = if (Test-Path (Join-Path $d 'oci_args.txt')) { Get-Content (Join-Path $d 'oci_args.txt') -Raw } else { '' }
    Assert ($r.ExitCode -eq 0)                                   "exits 0"
    Assert ($r.Out -match 'Anti-idle keep-alive: enabled')       "logs keep-alive as enabled"
    Assert ($ociArgs -match '--metadata')                        "passed --metadata to the CLI"

    # --- Scenario 11: AntiIdleKeepAlive: false => no --metadata, opt-out respected ---
    Write-Host "`n[11] Anti-idle keep-alive (explicitly disabled)"
    $d = New-TestDir '11-antiidle-disabled'
    New-SuccessOci $d; New-Key $d
    ([ordered]@{
        CompartmentId      = 'ocid1.tenancy.oc1.aaaareal'
        SubnetId           = 'ocid1.subnet.oc1.iad.aaaareal'
        ImageId            = 'ocid1.image.oc1.iad.aaaareal'
        AvailabilityDomain = 'abCD:US-ASHBURN-AD-1'
        SshKeyPath         = (Join-Path $d 'key.pub')
        NtfyTopic          = 'hermetic-test-topic'
        NtfyServer         = 'http://127.0.0.1:1'
        AntiIdleKeepAlive  = $false
    } | ConvertTo-Json) | Set-Content -Path (Join-Path $d 'config.json') -Encoding UTF8
    $r = Invoke-Provisioner $d
    $ociArgs = if (Test-Path (Join-Path $d 'oci_args.txt')) { Get-Content (Join-Path $d 'oci_args.txt') -Raw } else { '' }
    Assert ($r.ExitCode -eq 0)                                   "exits 0"
    Assert ($r.Out -match 'Anti-idle keep-alive: disabled')      "logs keep-alive as disabled"
    Assert ($ociArgs -notmatch '--metadata')                     "did NOT pass --metadata (opt-out respected)"

    # --- Scenario 12: CLI usage/argument-parsing error => abort fast, do NOT loop forever ---
    Write-Host "`n[12] CLI usage error (stale script mis-building --availability-domain)"
    $d = New-TestDir '12-cli-usage-error'
    New-CliUsageErrorOci $d; New-Key $d; New-ValidConfig -Dir $d -BaseDelay 1 -Jitter 0
    $r = Invoke-Provisioner $d
    Assert ($r.ExitCode -eq 1)                                   "exits 1 (does not loop forever)"
    Assert ($r.Out -match 'usage/argument-parsing error')        "labels it a CLI usage error, not capacity"
    Assert ($r.Out -match 'Got unexpected extra arguments')      "surfaces the real CLI error"
    Assert ($r.Out -notmatch 'Backing off')                      "does NOT enter the backoff loop"
    Assert ($r.Out -notmatch 'unclassified')                     "is NOT swallowed by the generic unclassified fallback"

    # --- Scenario 13: WaitForRunning => waits for RUNNING and surfaces the public IP ---
    Write-Host "`n[13] WaitForRunning (waits for RUNNING, resolves public IP)"
    $d = New-TestDir '13-wait-for-running'
    New-WaitForRunningOci $d; New-Key $d
    ([ordered]@{
        CompartmentId      = 'ocid1.tenancy.oc1.aaaareal'
        SubnetId           = 'ocid1.subnet.oc1.iad.aaaareal'
        ImageId            = 'ocid1.image.oc1.iad.aaaareal'
        AvailabilityDomain = 'abCD:US-ASHBURN-AD-1'
        SshKeyPath         = (Join-Path $d 'key.pub')
        NtfyTopic          = 'hermetic-test-topic'
        NtfyServer         = 'http://127.0.0.1:1'
        Region             = 'us-ashburn-1'
        WaitForRunning     = $true
        WaitTimeoutSeconds = 5
    } | ConvertTo-Json) | Set-Content -Path (Join-Path $d 'config.json') -Encoding UTF8
    $r = Invoke-Provisioner $d
    $ociArgs = if (Test-Path (Join-Path $d 'oci_args.txt')) { Get-Content (Join-Path $d 'oci_args.txt') -Raw } else { '' }
    Assert ($r.ExitCode -eq 0)                                    "exits 0"
    Assert ($r.Out -match 'Wait-for-RUNNING: enabled')            "logs wait-for-RUNNING as enabled"
    Assert ($r.Out -match 'Instance secured')                     "secured an instance"
    Assert ($ociArgs -match 'instance get')                       "queried instance get"
    Assert ($ociArgs -notmatch '--wait-for-state')                "did NOT pass waiter flags to instance get (unsupported there)"
    Assert ($r.Out -match 'is RUNNING')                           "polled instance get until it reported RUNNING"
    Assert ($ociArgs -match 'list-vnics')                         "queried the VNIC for the public IP"
    Assert ($r.Out -match 'Public IP: 203\.0\.113\.42')           "surfaced the public IP in the log"
    Assert ($r.Out -match 'notification failed')                  "ntfy still attempted (best-effort) despite closed port"

    # --- Scenario 14: malformed JSON => clean fatal exit, ALSO logged to file ---
    # Reproduces a real incident: a missing comma between two keys in config.json produced a
    # fatal error that was completely invisible under a headless Scheduled Task, because
    # Exit-Fatal only ever wrote to the (nonexistent, for a hidden task) console. This is the
    # earliest possible Exit-Fatal call site - before config.json is even successfully parsed,
    # let alone before the normal $LogPath = Get-ConfigValue(...) resolution - so it specifically
    # exercises the early deterministic $LogPath default that makes logging safe this early.
    Write-Host "`n[14] Malformed JSON (missing comma) => fails fast AND logs to file"
    $d = New-TestDir '14-malformed-json'
    @'
{
  "CompartmentId": "ocid1.tenancy.oc1.aaaareal",
  "SubnetId": "ocid1.subnet.oc1.iad.aaaareal",
  "ImageId": "ocid1.image.oc1.iad.aaaareal",
  "AvailabilityDomain": "abCD:US-ASHBURN-AD-1",
  "SshKeyPath": "key.pub",
  "NtfyTopic": "hermetic-test-topic",
  "WaitTimeoutSeconds": 600
  "DisplayName": "oci-free-arm-instance"
}
'@ | Set-Content -Path (Join-Path $d 'config.json') -Encoding UTF8
    $r = Invoke-Provisioner $d
    Assert ($r.ExitCode -eq 1)                                          "exits 1"
    Assert ($r.Out -match 'could not be parsed as valid JSON')          "prints the JSON-parse fatal error"
    Assert ((Get-Content (Join-Path $d 'provisioner.log') -Raw) -match 'could not be parsed as valid JSON') `
        "ALSO logs it to file - this is the exact incident: previously invisible under a headless run"

    # --- Scenario 15: CLI can't load its credentials => abort fast, do NOT loop forever ---
    # Reproduces a real incident: the repo (with .oci and .ssh inside it) was moved to a new
    # folder, leaving the 'key_file' entry inside .oci\config pointing at the old private-key
    # path. The CLI fails with a bare FileNotFoundError before contacting Oracle. That wording
    # matched none of the usage/permanent/transient signatures, so it fell through to the
    # generic "unclassified - will retry" fallback and the script would retry a permanent
    # config error forever - exactly the anti-pattern the fail-fast classifier exists to stop.
    Write-Host "`n[15] Credential/config error (moved .oci, stale key_file) => fails fast"
    $d = New-TestDir '15-missing-key-file'
    New-MissingKeyFileOci $d; New-Key $d; New-ValidConfig -Dir $d -BaseDelay 1 -Jitter 0
    $r = Invoke-Provisioner $d
    Assert ($r.ExitCode -eq 1)                                   "exits 1 (does not loop forever)"
    Assert ($r.Out -match 'could not load its own credentials')  "labels it a config problem, not capacity"
    Assert ($r.Out -match 'FileNotFoundError')                   "surfaces the real CLI error"
    Assert ($r.Out -match 'key_file')                            "names the specific entry that must be updated"
    Assert ($r.Out -notmatch 'Backing off')                      "does NOT enter the backoff loop"
    Assert ($r.Out -notmatch 'unclassified')                     "is NOT swallowed by the generic unclassified fallback"
    Assert ((Get-Content (Join-Path $d 'provisioner.log') -Raw) -match 'could not load its own credentials') `
        "logs the fatal to file (headless Scheduled Task has no console)"

    # --- Scenario 16: WaitForRunning, instance needs several polls to reach RUNNING ---
    # Scenario 13's stub reports RUNNING on the very first poll, so the loop body never
    # repeats there. Here the first two polls report PROVISIONING: the loop must iterate
    # (and really sleep its 15s between polls - about 30s of wall clock, accepted) before
    # the third poll ends the wait.
    Write-Host "`n[16] WaitForRunning: PROVISIONING twice, then RUNNING (loop iterates; ~30s)"
    $d = New-TestDir '16-wait-multi-poll'
    New-SlowToRunOci $d; New-Key $d
    ([ordered]@{
        CompartmentId      = 'ocid1.tenancy.oc1.aaaareal'
        SubnetId           = 'ocid1.subnet.oc1.iad.aaaareal'
        ImageId            = 'ocid1.image.oc1.iad.aaaareal'
        AvailabilityDomain = 'abCD:US-ASHBURN-AD-1'
        SshKeyPath         = (Join-Path $d 'key.pub')
        NtfyTopic          = 'hermetic-test-topic'
        NtfyServer         = 'http://127.0.0.1:1'
        Region             = 'us-ashburn-1'
        WaitForRunning     = $true
        WaitTimeoutSeconds = 120
    } | ConvertTo-Json) | Set-Content -Path (Join-Path $d 'config.json') -Encoding UTF8
    $r = Invoke-Provisioner $d
    $ociArgs = if (Test-Path (Join-Path $d 'oci_args.txt')) { Get-Content (Join-Path $d 'oci_args.txt') -Raw } else { '' }
    $getCalls = [regex]::Matches($ociArgs, 'instance get').Count
    Assert ($r.ExitCode -eq 0)                                    "exits 0"
    Assert ($getCalls -ge 3)                                      "polled instance get at least 3 times (got $getCalls)"
    Assert ($r.Out -match 'is RUNNING')                           "kept polling until it reported RUNNING"
    Assert ($r.Out -notmatch 'Still ''')                          "did NOT exit through the timeout warning"
    Assert ($r.Out -match 'Public IP: 203\.0\.113\.42')           "surfaced the public IP in the log"

    # --- Scenario 17: WaitForRunning, one failed poll must not abort the wait ---
    # Regression guard: a non-zero exit from 'instance get' used to throw, which jumped past
    # the list-vnics lookup and lost the public IP over a single transient failure (429,
    # network blip, 404 just after launch). The first poll here fails with exit 3; the
    # script must warn, keep polling, reach RUNNING and still resolve the IP.
    Write-Host "`n[17] WaitForRunning: first poll fails, second is RUNNING (failed poll is transient; ~15s)"
    $d = New-TestDir '17-wait-transient-get-failure'
    New-FlakyGetOci $d; New-Key $d
    ([ordered]@{
        CompartmentId      = 'ocid1.tenancy.oc1.aaaareal'
        SubnetId           = 'ocid1.subnet.oc1.iad.aaaareal'
        ImageId            = 'ocid1.image.oc1.iad.aaaareal'
        AvailabilityDomain = 'abCD:US-ASHBURN-AD-1'
        SshKeyPath         = (Join-Path $d 'key.pub')
        NtfyTopic          = 'hermetic-test-topic'
        NtfyServer         = 'http://127.0.0.1:1'
        Region             = 'us-ashburn-1'
        WaitForRunning     = $true
        WaitTimeoutSeconds = 120
    } | ConvertTo-Json) | Set-Content -Path (Join-Path $d 'config.json') -Encoding UTF8
    $r = Invoke-Provisioner $d
    $ociArgs = if (Test-Path (Join-Path $d 'oci_args.txt')) { Get-Content (Join-Path $d 'oci_args.txt') -Raw } else { '' }
    Assert ($r.ExitCode -eq 0)                                    "exits 0"
    Assert ($r.Out -match 'instance get failed while waiting for RUNNING \(exit code 3\)') "warned about the failed poll, with its exit code"
    Assert ($r.Out -match 'TooManyRequests')                      "surfaced the CLI's own error text in the warning"
    Assert ($r.Out -notmatch 'WaitForRunning step failed')        "the failed poll did NOT abort the wait step"
    Assert ($r.Out -match 'is RUNNING')                           "kept polling and still reached RUNNING"
    Assert ($ociArgs -match 'list-vnics')                         "still queried the VNIC for the public IP"
    Assert ($r.Out -match 'Public IP: 203\.0\.113\.42')           "surfaced the public IP in the log"

    # --- Scenario 18: WaitForRunning, instance never reaches RUNNING => timeout path ---
    # The stub reports PROVISIONING forever and the timeout is 5s, so the wait ends at the
    # deadline (after one 15s sleep). Best-effort continues: the IP lookup is still attempted.
    Write-Host "`n[18] WaitForRunning: never RUNNING => timeout warning, IP lookup still attempted (~15s)"
    $d = New-TestDir '18-wait-timeout'
    New-NeverRunningOci $d; New-Key $d
    ([ordered]@{
        CompartmentId      = 'ocid1.tenancy.oc1.aaaareal'
        SubnetId           = 'ocid1.subnet.oc1.iad.aaaareal'
        ImageId            = 'ocid1.image.oc1.iad.aaaareal'
        AvailabilityDomain = 'abCD:US-ASHBURN-AD-1'
        SshKeyPath         = (Join-Path $d 'key.pub')
        NtfyTopic          = 'hermetic-test-topic'
        NtfyServer         = 'http://127.0.0.1:1'
        Region             = 'us-ashburn-1'
        WaitForRunning     = $true
        WaitTimeoutSeconds = 5
    } | ConvertTo-Json) | Set-Content -Path (Join-Path $d 'config.json') -Encoding UTF8
    $r = Invoke-Provisioner $d
    $ociArgs = if (Test-Path (Join-Path $d 'oci_args.txt')) { Get-Content (Join-Path $d 'oci_args.txt') -Raw } else { '' }
    Assert ($r.ExitCode -eq 0)                                    "exits 0"
    Assert ($r.Out -match 'Still ''PROVISIONING'' after 5s')      "logged the timeout warning with the last state seen"
    Assert ($r.Out -notmatch 'is RUNNING')                        "did NOT claim the instance reached RUNNING"
    Assert ($ociArgs -match 'list-vnics')                         "still attempted the IP lookup after the timeout (best-effort)"
    Assert ($r.Out -match 'notification failed')                  "ntfy still attempted (best-effort) despite closed port"

    # --- Scenario 19: WaitForRunning, instance goes terminal => stop at once, report it ---
    # Regression guard: TERMINATING/TERMINATED used to be polled for the full timeout and
    # then reported through the timeout warning as "(the instance is provisioned)". The
    # wait must stop on the first terminal poll, say so accurately, and skip the IP lookup
    # (no live VNIC). The launch itself was still confirmed, so the run still exits 0.
    Write-Host "`n[19] WaitForRunning: instance TERMINATED => stops at once, no IP lookup"
    $d = New-TestDir '19-wait-terminal-state'
    New-TerminatedOci $d; New-Key $d
    ([ordered]@{
        CompartmentId      = 'ocid1.tenancy.oc1.aaaareal'
        SubnetId           = 'ocid1.subnet.oc1.iad.aaaareal'
        ImageId            = 'ocid1.image.oc1.iad.aaaareal'
        AvailabilityDomain = 'abCD:US-ASHBURN-AD-1'
        SshKeyPath         = (Join-Path $d 'key.pub')
        NtfyTopic          = 'hermetic-test-topic'
        NtfyServer         = 'http://127.0.0.1:1'
        Region             = 'us-ashburn-1'
        WaitForRunning     = $true
        WaitTimeoutSeconds = 120
    } | ConvertTo-Json) | Set-Content -Path (Join-Path $d 'config.json') -Encoding UTF8
    $r = Invoke-Provisioner $d
    $ociArgs = if (Test-Path (Join-Path $d 'oci_args.txt')) { Get-Content (Join-Path $d 'oci_args.txt') -Raw } else { '' }
    $getCalls = [regex]::Matches($ociArgs, 'instance get').Count
    Assert ($r.ExitCode -eq 0)                                    "exits 0 (the launch itself was confirmed)"
    Assert ($r.Out -match "terminal state 'TERMINATED' and will not reach RUNNING") "logged an accurate terminal-state warning"
    Assert ($getCalls -eq 1)                                      "stopped polling on the first terminal poll (got $getCalls)"
    Assert ($r.Out -notmatch '\(the instance is provisioned\)')   "did NOT report it through the timeout wording"
    Assert ($r.Out -notmatch 'Still ''')                          "did NOT log a 'Still ...' timeout warning"
    Assert ($ociArgs -notmatch 'list-vnics')                      "did NOT query the VNIC (no live VNIC on a terminated instance)"
    Assert ($r.Out -match 'Skipping the public IP lookup')        "logged why the IP lookup was skipped"
    Assert ($r.Out -match 'success marker was already written before the wait') "marker clause states the written case (CC26-F3)"
    Assert ($r.Out -match 'entered a terminal state, and the ntfy notification failed') "ntfy still attempted (best-effort) despite closed port, logged with the terminal wording"

    # --- Scenario 20: WaitForRunning, instance TERMINATING => same terminal handling ---
    # Scenario 19 covers TERMINATED; this covers the other arm of the terminal
    # condition. Deleting the TERMINATING half of the condition must fail this test.
    Write-Host "`n[20] WaitForRunning: instance TERMINATING => stops at once, no IP lookup"
    $d = New-TestDir '20-wait-terminating'
    New-TerminatingOci $d; New-Key $d
    ([ordered]@{
        CompartmentId      = 'ocid1.tenancy.oc1.aaaareal'
        SubnetId           = 'ocid1.subnet.oc1.iad.aaaareal'
        ImageId            = 'ocid1.image.oc1.iad.aaaareal'
        AvailabilityDomain = 'abCD:US-ASHBURN-AD-1'
        SshKeyPath         = (Join-Path $d 'key.pub')
        NtfyTopic          = 'hermetic-test-topic'
        NtfyServer         = 'http://127.0.0.1:1'
        Region             = 'us-ashburn-1'
        WaitForRunning     = $true
        WaitTimeoutSeconds = 120
    } | ConvertTo-Json) | Set-Content -Path (Join-Path $d 'config.json') -Encoding UTF8
    $r = Invoke-Provisioner $d
    $ociArgs = if (Test-Path (Join-Path $d 'oci_args.txt')) { Get-Content (Join-Path $d 'oci_args.txt') -Raw } else { '' }
    $getCalls = [regex]::Matches($ociArgs, 'instance get').Count
    Assert ($r.ExitCode -eq 0)                                    "exits 0 (the launch itself was confirmed)"
    Assert ($r.Out -match "terminal state 'TERMINATING' and will not reach RUNNING") "logged an accurate terminal-state warning"
    Assert ($getCalls -eq 1)                                      "stopped polling on the first terminal poll (got $getCalls)"
    Assert ($ociArgs -notmatch 'list-vnics')                      "did NOT query the VNIC (no live VNIC on a terminating instance)"
    Assert ($r.Out -match 'success marker was already written')   "noted the success marker was already written, so the task will not relaunch"
    Assert ($r.Out -match 'entered a terminal state, and the ntfy notification failed') "ntfy still attempted (best-effort) despite closed port, logged with the terminal wording"

    # --- Scenario 21: WaitForRunning, every poll fails => "could not be determined" ---
    # The strongest form of the transient-failure guarantee: no poll ever succeeds, so
    # no state is ever parsed. The wait must still end at the (short) deadline with the
    # distinct undetermined-state message, and the IP lookup must still run.
    Write-Host "`n[21] WaitForRunning: every poll fails => undetermined-state message, IP lookup still runs (~15s)"
    $d = New-TestDir '21-wait-all-polls-fail'
    New-AlwaysFailingGetOci $d; New-Key $d
    ([ordered]@{
        CompartmentId      = 'ocid1.tenancy.oc1.aaaareal'
        SubnetId           = 'ocid1.subnet.oc1.iad.aaaareal'
        ImageId            = 'ocid1.image.oc1.iad.aaaareal'
        AvailabilityDomain = 'abCD:US-ASHBURN-AD-1'
        SshKeyPath         = (Join-Path $d 'key.pub')
        NtfyTopic          = 'hermetic-test-topic'
        NtfyServer         = 'http://127.0.0.1:1'
        Region             = 'us-ashburn-1'
        WaitForRunning     = $true
        WaitTimeoutSeconds = 5
    } | ConvertTo-Json) | Set-Content -Path (Join-Path $d 'config.json') -Encoding UTF8
    $r = Invoke-Provisioner $d
    $ociArgs = if (Test-Path (Join-Path $d 'oci_args.txt')) { Get-Content (Join-Path $d 'oci_args.txt') -Raw } else { '' }
    Assert ($r.ExitCode -eq 0)                                    "exits 0"
    Assert ($r.Out -match 'instance get failed while waiting for RUNNING \(exit code 3\)') "warned about the failed polls, with the exit code"
    Assert ($r.Out -match "lifecycle state could not be determined after 5s") "logged the undetermined-state message at the deadline"
    Assert ($r.Out -notmatch 'WaitForRunning step failed')        "the failed polls did NOT abort the wait step"
    Assert ($ociArgs -match 'list-vnics')                         "still attempted the IP lookup after the deadline (best-effort)"
    Assert ($r.Out -match 'Public IP: 203\.0\.113\.42')           "surfaced the public IP in the log"

    # --- Scenario 22: WaitForRunning, polls exit 0 but unparseable => same message ---
    # Exit 0 with output in an unexpected shape parses to no state at all: same
    # undetermined-state deadline exit as scenario 21, plus the once-per-wait warning.
    Write-Host "`n[22] WaitForRunning: polls unparseable => undetermined-state message (~15s)"
    $d = New-TestDir '22-wait-unparseable'
    New-UnparseableGetOci $d; New-Key $d
    ([ordered]@{
        CompartmentId      = 'ocid1.tenancy.oc1.aaaareal'
        SubnetId           = 'ocid1.subnet.oc1.iad.aaaareal'
        ImageId            = 'ocid1.image.oc1.iad.aaaareal'
        AvailabilityDomain = 'abCD:US-ASHBURN-AD-1'
        SshKeyPath         = (Join-Path $d 'key.pub')
        NtfyTopic          = 'hermetic-test-topic'
        NtfyServer         = 'http://127.0.0.1:1'
        Region             = 'us-ashburn-1'
        WaitForRunning     = $true
        WaitTimeoutSeconds = 5
    } | ConvertTo-Json) | Set-Content -Path (Join-Path $d 'config.json') -Encoding UTF8
    $r = Invoke-Provisioner $d
    $ociArgs = if (Test-Path (Join-Path $d 'oci_args.txt')) { Get-Content (Join-Path $d 'oci_args.txt') -Raw } else { '' }
    Assert ($r.ExitCode -eq 0)                                    "exits 0"
    Assert ($r.Out -match 'no parseable lifecycle-state')         "warned (once per wait) that the poll output was unparseable"
    Assert (([regex]::Matches($r.Out, 'no parseable lifecycle-state')).Count -eq 1) "the unparseable warning fired exactly once across repeated garbled polls (CC26-F4)"
    Assert ($r.Out -match "lifecycle state could not be determined after 5s") "logged the undetermined-state message at the deadline"
    Assert ($r.Out -notmatch "Still ''")                          "did NOT log an empty-state 'Still ...' warning"
    Assert ($ociArgs -match 'list-vnics')                         "still attempted the IP lookup after the deadline (best-effort)"

    # --- Scenario 23: garbled poll must NOT erase the last parsed state ---
    # First poll parses as PROVISIONING; later polls are exit-0 garbage. The deadline
    # message must report the last parsed state, not "could not be determined".
    Write-Host "`n[23] WaitForRunning: PROVISIONING then garbled polls => last parsed state survives (~30s)"
    $d = New-TestDir '23-wait-garbled-after-state'
    New-UnparseableAfterProvisioningOci $d; New-Key $d
    ([ordered]@{
        CompartmentId      = 'ocid1.tenancy.oc1.aaaareal'
        SubnetId           = 'ocid1.subnet.oc1.iad.aaaareal'
        ImageId            = 'ocid1.image.oc1.iad.aaaareal'
        AvailabilityDomain = 'abCD:US-ASHBURN-AD-1'
        SshKeyPath         = (Join-Path $d 'key.pub')
        NtfyTopic          = 'hermetic-test-topic'
        NtfyServer         = 'http://127.0.0.1:1'
        Region             = 'us-ashburn-1'
        WaitForRunning     = $true
        WaitTimeoutSeconds = 25
    } | ConvertTo-Json) | Set-Content -Path (Join-Path $d 'config.json') -Encoding UTF8
    $r = Invoke-Provisioner $d
    Assert ($r.ExitCode -eq 0)                                    "exits 0"
    Assert ($r.Out -match 'no parseable lifecycle-state')         "warned (once per wait) that a poll output was unparseable"
    Assert (([regex]::Matches($r.Out, 'no parseable lifecycle-state')).Count -eq 1) "the unparseable warning fired exactly once across repeated garbled polls (CC26-F4)"
    Assert ($r.Out -match "Still 'PROVISIONING' after 25s")       "deadline message kept the last parsed state"
    Assert ($r.Out -notmatch 'could not be determined')           "did NOT claim the state could not be determined"

    # --- Scenario 24: list-vnics failure is logged and handled, run still succeeds ---
    # The VNIC exit-code check existed but no scenario made list-vnics fail. The
    # failure must surface with the CLI's own text, no public IP is claimed, and the
    # run still exits 0 (the instance is provisioned; the lookup is best-effort).
    Write-Host "`n[24] WaitForRunning: list-vnics fails => logged with CLI text, run still succeeds"
    $d = New-TestDir '24-vnic-failure'
    New-VnicFailingOci $d; New-Key $d
    ([ordered]@{
        CompartmentId      = 'ocid1.tenancy.oc1.aaaareal'
        SubnetId           = 'ocid1.subnet.oc1.iad.aaaareal'
        ImageId            = 'ocid1.image.oc1.iad.aaaareal'
        AvailabilityDomain = 'abCD:US-ASHBURN-AD-1'
        SshKeyPath         = (Join-Path $d 'key.pub')
        NtfyTopic          = 'hermetic-test-topic'
        NtfyServer         = 'http://127.0.0.1:1'
        Region             = 'us-ashburn-1'
        WaitForRunning     = $true
        WaitTimeoutSeconds = 120
    } | ConvertTo-Json) | Set-Content -Path (Join-Path $d 'config.json') -Encoding UTF8
    $r = Invoke-Provisioner $d
    Assert ($r.ExitCode -eq 0)                                    "exits 0 (the lookup is best-effort)"
    Assert ($r.Out -match 'is RUNNING')                           "reached RUNNING before the lookup"
    Assert ($r.Out -match 'list-vnics failed \(exit code 1\)')    "logged the VNIC failure with its exit code"
    Assert ($r.Out -match 'Simulated VNIC lookup failure')        "surfaced the CLI's own error text"
    Assert ($r.Out -notmatch 'Public IP:')                        "did NOT claim a public IP"
    Assert ($r.Out -match 'notification failed')                  "ntfy still attempted (best-effort) despite closed port"

    # --- Scenario 25: the success push itself, captured on a loopback listener ---
    # Every non-capture scenario points ntfy at a closed port, so nothing about
    # the push was observable (CC26-F1). This captures the real request.
    Write-Host "`n[25] ntfy capture: success push carries the success title, tags and body"
    $d = New-TestDir '25-ntfy-success'
    New-SuccessOci $d; New-Key $d
    $cap = Start-NtfyCapture $d
    New-ValidConfig -Dir $d -NtfyServer "http://127.0.0.1:$($cap.Port)"
    try {
        $r = Invoke-Provisioner $d
        $push = Wait-NtfyCapture $cap
        Assert ($r.ExitCode -eq 0)                                   "exits 0"
        Assert ($r.Out -match 'Push notification sent')              "the push was accepted by the listener"
        Assert ($push -match 'Title: OCI Instance Secured')          "push title is the success title"
        Assert ($push -match 'Tags: tada,cloud')                     "push tags are the success tags"
        Assert ($push -match 'Body: .*was successfully provisioned') "push body is the success wording"
    } finally { Stop-NtfyCapture $cap }

    # --- Scenario 26: the terminal push itself, captured on a loopback listener ---
    # The CC26-F2 fix (title/tags branch on the terminal state) is only pinned if
    # the request is observable; this is that pin.
    Write-Host "`n[26] ntfy capture: terminal push carries the not-running title and warning tags"
    $d = New-TestDir '26-ntfy-terminal'
    New-TerminatedOci $d; New-Key $d
    $cap = Start-NtfyCapture $d
    try {
        ([ordered]@{
            CompartmentId      = 'ocid1.tenancy.oc1.aaaareal'
            SubnetId           = 'ocid1.subnet.oc1.iad.aaaareal'
            ImageId            = 'ocid1.image.oc1.iad.aaaareal'
            AvailabilityDomain = 'abCD:US-ASHBURN-AD-1'
            SshKeyPath         = (Join-Path $d 'key.pub')
            NtfyTopic          = 'hermetic-test-topic'
            NtfyServer         = "http://127.0.0.1:$($cap.Port)"
            Region             = 'us-ashburn-1'
            WaitForRunning     = $true
            WaitTimeoutSeconds = 120
        } | ConvertTo-Json) | Set-Content -Path (Join-Path $d 'config.json') -Encoding UTF8
        $r = Invoke-Provisioner $d
        $push = Wait-NtfyCapture $cap
        Assert ($r.ExitCode -eq 0)                                   "exits 0"
        Assert ($r.Out -match 'Push notification sent')              "the push was accepted by the listener"
        Assert ($push -match 'Title: OCI Instance Not Running')      "push title is the terminal title"
        Assert ($push -match 'Tags: warning,cloud')                 "push tags are the warning tags"
        Assert ($push -match 'entered TERMINATED and will not reach RUNNING') "push body is the terminal wording"
    } finally { Stop-NtfyCapture $cap }

    # --- Scenario 27: marker write fails, instance goes terminal => honest log ---
    # The terminal branch's marker clause used to claim the marker "was already
    # written" unconditionally (CC26-F3). Point the marker at a path whose parent
    # directory does not exist so the write fails, and pin the honest wording.
    Write-Host "`n[27] WaitForRunning: marker write fails + TERMINATED => log states the relaunch risk"
    $d = New-TestDir '27-marker-write-fails'
    New-TerminatedOci $d; New-Key $d
    ([ordered]@{
        CompartmentId      = 'ocid1.tenancy.oc1.aaaareal'
        SubnetId           = 'ocid1.subnet.oc1.iad.aaaareal'
        ImageId            = 'ocid1.image.oc1.iad.aaaareal'
        AvailabilityDomain = 'abCD:US-ASHBURN-AD-1'
        SshKeyPath         = (Join-Path $d 'key.pub')
        NtfyTopic          = 'hermetic-test-topic'
        NtfyServer         = 'http://127.0.0.1:1'
        Region             = 'us-ashburn-1'
        WaitForRunning     = $true
        WaitTimeoutSeconds = 120
        SuccessMarkerPath  = (Join-Path $d 'missing-dir\provisioner.success')
    } | ConvertTo-Json) | Set-Content -Path (Join-Path $d 'config.json') -Encoding UTF8
    $r = Invoke-Provisioner $d
    Assert ($r.ExitCode -eq 0)                                    "exits 0 (the launch itself was confirmed)"
    Assert ($r.Out -match 'Could not write success marker')       "logged the marker write failure"
    Assert ($r.Out -match 'success marker could not be written before the wait') "marker clause states the unwritten case"
    Assert ($r.Out -notmatch 'success marker was already written') "did NOT claim the marker was written"
}
finally {
    Remove-Item $SandboxRoot -Recurse -Force -ErrorAction SilentlyContinue
}

# ---- summary ---------------------------------------------------------------
Write-Host ("`n================ {0} passed, {1} failed ================" -f $script:Pass, $script:Fail) `
    -ForegroundColor $(if ($script:Fail -eq 0) { 'Green' } else { 'Red' })
if ($script:Fail -gt 0) { exit 1 } else { exit 0 }
