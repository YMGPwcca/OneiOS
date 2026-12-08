#Requires -Version 7.0
<#
.SYNOPSIS
  The SM8850 / Galaxy S26 Ultra qualification transaction: stage the upstream-first runtime, run one
  bounded DRM/KMS takeover session, collect presentation/thermal evidence, and return to One UI.

.DESCRIPTION
  Noninteractive. Every phone change requires -Execute; without it the script prints the plan and verifies
  the bundle only. The deadline is capped at 180 s and is never extended by the script. Any failed preflight
  gate stops before the first change. The return is attempted in a finally block; if it fails, the script
  waits for the return's reboot failsafe and verifies One UI, then restores the previous session config.

  Evidence distinguishes guest flushes (`frame: 10 s:`), KMS submissions and completions
  (`display: 10 s: KMS ... frames by ...`), and the frames replaced before a flip. The sustained figure is
  KMS completions per second, the highest software-verifiable presentation fact; it is not a photon-level
  claim about the panel.

.PARAMETER Bundle
  Directory built by deploy/sm8850-upstream/build-bundle.sh (runtime tar.zst, .sha256,
  oneios-runtime-*.runtime.json, bin/oneios-tool-linux-x86_64, bin/adb-transport.sh, session.conf,
  kb/kernelcache.macho, MANIFEST.sha256).

.PARAMETER Serial
  The phone's adb serial (Windows-native adb).

.PARAMETER Swipes
  Drive a fixed one-finger vertical swipe on the `sec_touchscreen` evdev node during the measurement window
  (sendevent through root, because One UI's framework is stopped). Off by default: an idle lock screen is the
  repeatable baseline. This path is untested until the first run.

.PARAMETER RollbackOnly
  Only ask for the return, verify One UI, and restore the saved session config.
#>
[CmdletBinding()]
param(
    [string]$Bundle,
    [string]$Serial = 'R5GL64LZ9HA',
    [string]$AdbPath = '',
    [string]$AdbPrefix = '',
    [string]$WslDistro = 'archlinux',
    [string]$WslRepo = '/home/pwcca/projects/oneios-upstream',
    [string]$WslTool = '',
    [switch]$Execute,
    [switch]$Swipes,
    [switch]$RollbackOnly,
    [switch]$RetryPreflight,
    [switch]$Retry,
    [switch]$Resume,
    [switch]$AlignRuntimeAddon,
    [switch]$SelfTest,
    [switch]$BundleSelfTest,
    [ValidateRange(60, 180)][int]$DeadlineSeconds = 180,
    [ValidateRange(20, 120)][int]$WarmupSeconds = 45,
    [ValidateRange(20, 120)][int]$MeasureSeconds = 60,
    [string]$EvidenceDir = '',
    [string]$MigrationToken = '',
    [string]$MissingAhb1ReceiptSha256 = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$AppPackage = 'com.fahadali.oneos'
$Stage = '/data/local/tmp/oneios'
$script:Adb = $null
$script:AdbPrefixArgs = @()
$script:WslAdb = $null
$script:WslTransport = $null
$script:WslTmp = $null
$script:Evidence = $null
$script:ReturnDone = $false
$script:ReturnFailed = $false
$script:RecoveryVerified = $false
$script:GuestStarted = $false

function Say([string]$m) { Write-Host "[sm8850] $m" }
function Fail([string]$m) { throw "[sm8850] $m" }

function ConvertTo-WslPath([string]$Path) {
    $p = $Path -replace '\\', '/'
    if ($p -match '^([A-Za-z]):/(.*)$') { return "/mnt/$($Matches[1].ToLower())/$($Matches[2])" }
    if ($p -match '^//wsl(\.localhost)?/[^/]+/(.*)$') { return "/$($Matches[2])" }
    if ($p.StartsWith('/')) { return $p }
    Fail "cannot express '$Path' as a WSL path; give a Windows drive path or a \\wsl.localhost path"
}

function Resolve-Adb {
    $candidates = @($env:ADB, (Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe'))
    $cmd = Get-Command adb.exe -ErrorAction SilentlyContinue
    if ($cmd) { $candidates += $cmd.Source }
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return (Resolve-Path -LiteralPath $c).Path }
    }
    Fail 'adb.exe not found: install Android platform-tools, or set ADB to adb.exe'
}

function Invoke-Bounded {
    param([string]$File, [string[]]$ArgList, [int]$TimeoutSeconds = 120)
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $File
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    foreach ($a in $ArgList) { $psi.ArgumentList.Add($a) }
    $p = [Diagnostics.Process]::Start($psi)
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($TimeoutSeconds * 1000)) {
        try { $p.Kill($true) } catch { }
        return [pscustomobject]@{ Code = 124; Text = "timed out after ${TimeoutSeconds}s: $File $($ArgList -join ' ')" }
    }
    $p.WaitForExit()
    $text = (($outTask.Result + $errTask.Result) -replace "`r", '').Trim()
    [pscustomobject]@{ Code = $p.ExitCode; Text = $text }
}

function Invoke-Adb {
    param([string[]]$AdbArgs, [int]$TimeoutSeconds = 90, [switch]$AllowFail)
    $r = Invoke-Bounded $script:Adb ($script:AdbPrefixArgs + @('-s', $Serial) + $AdbArgs) $TimeoutSeconds
    if ($r.Code -ne 0 -and -not $AllowFail) {
        Fail "adb $($AdbArgs -join ' ') failed ($($r.Code)): $($r.Text)"
    }
    [pscustomobject]@{ Code = $r.Code; Text = $r.Text }
}

function Invoke-Root([string]$Command, [int]$TimeoutSeconds = 90) {
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Command))
    (Invoke-Adb @('shell', "su -c 'echo $b64 | base64 -d | sh'") -TimeoutSeconds $TimeoutSeconds).Text
}

function Get-Prop([string]$Name) {
    (Invoke-Adb @('shell', 'getprop', $Name)).Text.Trim()
}

function Invoke-OneiosTool {
    param([string[]]$ToolArgs, [switch]$AllowFail, [int]$TimeoutSeconds = 300)
    $r = Invoke-Bounded 'wsl.exe' (@('-d', $WslDistro, '--', 'env', "ADB=$script:WslTransport", "ONEIOS_WINDOWS_ADB=$script:WslAdb", "ONEIOS_ADB_TMP=$script:WslTmp", "ANDROID_SERIAL=$Serial", $script:WslTool) + $ToolArgs) $TimeoutSeconds
    if ($r.Code -ne 0 -and -not $AllowFail) {
        Fail "oneios-tool $($ToolArgs -join ' ') failed ($($r.Code)): $($r.Text)"
    }
    [pscustomobject]@{ Code = $r.Code; Text = $r.Text }
}

function Save-Evidence([string]$Name, [string]$Text) {
    $path = Join-Path $script:Evidence $Name
    Set-Content -LiteralPath $path -Value $Text -Encoding utf8
    $path
}

function Assert-Device {
    Say 'preflight: device identity'
    $model = Get-Prop 'ro.product.model'
    $device = Get-Prop 'ro.product.device'
    $soc = Get-Prop 'ro.soc.model'
    $fp = Get-Prop 'ro.build.fingerprint'
    if ($model -ne 'SM-S948B') { Fail "this transaction only runs on SM-S948B, not '$model'" }
    if ($device -ne 'm3q') { Fail "expected device m3q, got '$device'" }
    if ($soc -ne 'SM8850') { Fail "expected SM8850, got '$soc'" }
    if ($fp -notmatch 'S948BXXS4BZIG') { Fail "expected firmware S948BXXS4BZIG, got '$fp'" }
    $sep = (Invoke-Root 'getenforce').Trim()
    if ($sep -ne 'Enforcing') { Fail "SELinux must be Enforcing, got '$sep'" }
    $uid = (Invoke-Root 'id -u').Trim()
    if ($uid -ne '0') { Fail "root is required, su -c id -u said '$uid'" }
    $temp = (Invoke-Root 'cat /sys/class/power_supply/battery/temp').Trim()
    $tempNum = 0
    if (-not [int]::TryParse($temp, [ref]$tempNum)) { Fail "battery temperature is not a number: '$temp'" }
    if ($tempNum -gt 450) { Fail "battery is $([math]::Round($tempNum / 10, 1)) C; cool the phone below 45 C before a session" }
    $boot = (Invoke-Root 'cat /proc/sys/kernel/random/boot_id').Trim()
    [pscustomobject]@{ Model = $model; Device = $device; Soc = $soc; Fingerprint = $fp; BatteryC = $tempNum / 10; BootId = $boot }
}

function Assert-Bundle {
    Say 'verifying the bundle'
    if (-not (Test-Path -LiteralPath $Bundle)) { Fail "bundle not found: $Bundle" }
    $manifestPath = Join-Path $Bundle 'MANIFEST.sha256'
    if (-not (Test-Path -LiteralPath $manifestPath)) { Fail 'the bundle has no MANIFEST.sha256' }
    $entries = @()
    $seen = @{}
    foreach ($line in Get-Content -LiteralPath $manifestPath) {
        if (-not $line.Trim()) { continue }
        $m = [regex]::Match($line, '^([0-9a-fA-F]{64})  (.+)$')
        if (-not $m.Success) { Fail "MANIFEST.sha256 has a malformed line: $line" }
        $rel = $m.Groups[2].Value.Trim()
        if ($seen.ContainsKey($rel)) { Fail "MANIFEST.sha256 names $rel twice" }
        $seen[$rel] = $true
        $fp = Join-Path $Bundle $rel
        if (-not (Test-Path -LiteralPath $fp -PathType Leaf)) { Fail "MANIFEST.sha256 names a missing file: $rel" }
        $h = (Get-FileHash -LiteralPath $fp -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($h -ne $m.Groups[1].Value.ToLowerInvariant()) { Fail "MANIFEST.sha256 hash mismatch: $rel" }
        $entries += $rel
    }
    if ($entries.Count -lt 1) { Fail 'MANIFEST.sha256 is empty' }
    $switchPath = Join-Path $Bundle 'scripts/oneios_switch.sh'
    $keyReaderPath = Join-Path $Bundle 'scripts/oneios-keyevent'
    $needsKeyReader = (Test-Path -LiteralPath $switchPath) -and
        ((Get-Content -LiteralPath $switchPath -Raw) -match '(?m)^key_event_stream\(\)')
    if ($needsKeyReader -or (Test-Path -LiteralPath $keyReaderPath)) {
        if (-not $seen.ContainsKey('scripts/oneios_switch.sh') -or
            -not $seen.ContainsKey('scripts/oneios-keyevent') -or -not $needsKeyReader) {
            Fail 'the hardened key reader and matching switch script must both be manifest-admitted'
        }
    }
    $runtimeJsons = @($entries | Where-Object { $_ -match '(^|/)oneios-runtime-[^/]*\.runtime\.json$' })
    if ($runtimeJsons.Count -ne 1) {
        Fail "MANIFEST.sha256 must admit exactly one oneios-runtime-*.runtime.json (found $($runtimeJsons.Count))"
    }
    $runtimeJson = Join-Path $Bundle $runtimeJsons[0]
    $manifest = Get-Content -LiteralPath $runtimeJson -Raw | ConvertFrom-Json
    if (-not $manifest.session_abi -or [int]$manifest.session_abi -ne 1) { Fail "the runtime manifest's session_abi is not 1" }
    $runtimeTars = @($entries | Where-Object { $_ -match '(^|/)oneios-runtime-[^/]*\.tar\.zst$' })
    if ($runtimeTars.Count -ne 1) { Fail "MANIFEST.sha256 must admit exactly one runtime tar.zst" }
    $tar = Join-Path $Bundle $runtimeTars[0]
    $shaPath = "$tar.sha256"
    if (-not (Test-Path -LiteralPath $shaPath)) { Fail 'the manifest-admitted runtime tar has no .sha256 beside it' }
    $expected = ((Get-Content -LiteralPath $shaPath -Raw) -split '\s+')[0].ToLowerInvariant()
    $actual = (Get-FileHash -LiteralPath $tar -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($expected -ne $actual) { Fail "runtime sha256 mismatch: .sha256 says $expected, file is $actual" }
    foreach ($f in 'session.conf', 'session.max', 'migrate-ahb1.sh', 'bin/adb-transport.sh') {
        if (-not (Test-Path -LiteralPath (Join-Path $Bundle $f))) { Fail "the bundle has no $f" }
    }
    $max = (Get-Content -LiteralPath (Join-Path $Bundle 'session.max') -Raw).Trim()
    if ($max -ne '180') { Fail "session.max is '$max', not the qualification 180" }
    if (-not (Test-Path -LiteralPath (Join-Path $Bundle 'bin/oneios-tool-linux-x86_64'))) {
        Fail 'the bundle has no bin/oneios-tool-linux-x86_64'
    }
    $conf = @(Get-Content -LiteralPath (Join-Path $Bundle 'session.conf') | Where-Object { $_ -match '^\s*[a-z-]+=' })
    foreach ($w in @('session-mode=takeover', 'display=drm', 'hz=60')) {
        if (-not ($conf | Where-Object { $_.Trim() -eq $w })) { Fail "session.conf does not pin $w" }
    }
    $kc = Join-Path $Bundle 'kb/kernelcache.macho'
    $kcSha = Join-Path $Bundle 'kb/kernelcache.sha256'
    if (-not (Test-Path -LiteralPath $kc) -or -not (Test-Path -LiteralPath $kcSha)) {
        Fail 'the bundle has no manifest-admitted kb/kernelcache.macho + kernelcache.sha256'
    }
    $kcWant = (Get-Content -LiteralPath $kcSha -Raw).Trim().ToLowerInvariant()
    $kcGot = (Get-FileHash -LiteralPath $kc -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($kcWant -ne $kcGot) { Fail "kb/kernelcache.macho is not its recorded kernelcache.sha256 ($kcGot vs $kcWant)" }
    $buildJson = Join-Path $Bundle 'kernel/kernel.kc.build.json'
    if (-not (Test-Path -LiteralPath $buildJson)) { Fail 'the bundle has no kernel/kernel.kc.build.json' }
    $build = Get-Content -LiteralPath $buildJson -Raw | ConvertFrom-Json
    $buildKcSha = if ($build.inputs.PSObject.Properties.Name -contains 'kernelcache') { $build.inputs.kernelcache.sha256 } else { $null }
    if ($buildKcSha -ne $kcGot) {
        Fail "the bundle kernel was not built from kb/kernelcache.macho ($buildKcSha vs $kcGot)"
    }
    $manifestKernelSha = if ($manifest.kernel -and $manifest.kernel.PSObject.Properties.Name -contains 'sha256') { $manifest.kernel.sha256 } else { $null }
    if ($manifestKernelSha) {
        $buildKernelSha = if ($build.inputs.PSObject.Properties.Name -contains 'kernel') { $build.inputs.kernel.sha256 } else { $null }
        if ($buildKernelSha -ne $manifestKernelSha) {
            Fail "kernel.kc.build.json links xnu $buildKernelSha, the runtime manifest expects $manifestKernelSha"
        }
    }
    [pscustomobject]@{
        Tar = $tar
        Sha256 = $actual
        RuntimeJson = $runtimeJson
        Manifest = $manifest
        Entries = $entries.Count
    }
}

function Assert-AndroidHealthy {
    $boot = (Invoke-Adb @('shell', 'getprop', 'sys.boot_completed')).Text.Trim()
    $zygote = (Invoke-Adb @('shell', 'getprop', 'init.svc.zygote')).Text.Trim()
    $server = (Invoke-Adb @('shell', 'pidof', 'system_server') -AllowFail).Text.Trim()
    if ($boot -ne '1' -or $zygote -ne 'running' -or -not $server) {
        Fail "Android is not healthy (boot_completed='$boot', zygote='$zygote', system_server='$server')"
    }
    $guest = (Invoke-Adb @('shell', 'pidof', 'xnuhost oneios-display OneiOSDisplay') -AllowFail).Text.Trim()
    if ($guest) { Fail "an iOS guest or display helper is still running ($guest)" }
}

function Get-RetryPreflight {
    $ahb1 = '/data/adb/oneios-m3q-framework'
    Assert-AndroidHealthy
    $state = (Invoke-Root "cat $Stage/control/state 2>/dev/null").Trim()
    if ($state -in @('starting', 'running', 'returning')) { Fail "the stage reports an open session ($state); return to One UI before retrying" }
    $stageImage = (Invoke-Root "if [ -d '$Stage/image' ]; then echo yes; else echo no; fi").Trim()
    if ($stageImage -ne 'no') { Fail "the active stage already holds an image set; this is not a rolled-back failed transaction" }
    $stat = (Invoke-Root "stat -c '%u %a' '$ahb1'").Trim()
    if ($stat -notmatch '^([0-9]+) ([0-7]{3,4})$') { Fail "cannot read the AHB1 owner and mode: '$stat'" }
    $owner = $Matches[1]
    $mode = $Matches[2]
    if ($mode.Length -eq 4) {
        if ($mode[0] -ne '0') { Fail "the AHB1 mode has unsupported special bits: $mode" }
        $mode = $mode.Substring(1)
    }
    if ($owner -ne '0') { Fail "the AHB1 stage is not root-owned (uid $owner)" }
    if ("$($mode.Substring(1, 1))$($mode.Substring(2, 1))" -match '[2367]') { Fail "the AHB1 stage is group/other-writable ($mode)" }
    foreach ($rel in @('image.conf', 'image.sha256', 'image.ids', 'image/manifest.json', 'data/data.img', 'data.consumed')) {
        $ok = (Invoke-Root "if [ -f '$ahb1/$rel' ] && [ ! -L '$ahb1/$rel' ]; then echo yes; fi").Trim()
        if ($ok -ne 'yes') { Fail "the AHB1 stage lacks $rel or it is a link" }
    }

    $failed = @(((Invoke-Adb @('shell', 'ls', '-d', '/data/local/tmp/oneios.failed.*') -AllowFail).Text -split "`n") |
        ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^/data/local/tmp/oneios\.failed\.[A-Za-z0-9._-]+$' })
    $journalDirs = @(((Invoke-Adb @('shell', 'ls', '-d', '/data/local/tmp/oneios.migration.*') -AllowFail).Text -split "`n") |
        ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^/data/local/tmp/oneios\.migration\.[A-Za-z0-9._-]+$' })
    $journals = @()
    foreach ($d in $journalDirs) {
        try {
            $text = (Invoke-Root "cat $d/journal").Trim()
            $kv = @{}
            foreach ($line in ($text -split "`n")) {
                if ($line -match '^([a-z0-9_]+)=(.*)$') { $kv[$Matches[1]] = $Matches[2] }
            }
            if ($kv['stage'] -eq $Stage -and $kv['token']) {
                $journals += [pscustomobject]@{ Dir = $d; Token = $kv['token']; Fields = $kv }
            }
        } catch { }
    }
    $token = $MigrationToken
    if (-not $token) {
        if ($journals.Count -eq 1) { $token = $journals[0].Token }
        elseif ($failed.Count -eq 1) { $token = $failed[0] -replace '^/data/local/tmp/oneios\.failed\.', '' }
        elseif ($journals.Count -eq 0 -and $failed.Count -eq 0) { $token = '' }
        else { Fail 'multiple failed/journal copies match; pass -MigrationToken explicitly' }
    }
    if ($token -and $token -notmatch '^[A-Za-z0-9._-]+$') { Fail "MigrationToken is not a safe token: '$token'" }
    $failedPath = if ($token) { "$Stage.failed.$token" } else { '' }
    $journal = @($journals | Where-Object { $_.Token -eq $token }) | Select-Object -First 1
    if ($failedPath -and ($failed -contains $failedPath)) {
        if (-not $journal) { Fail "the failed copy $failedPath has no matching migration journal; refusing cleanup" }
        if ($journal.Fields['token'] -ne $token -or $journal.Fields['stage'] -ne $Stage) { Fail "the failed copy's journal does not match this stage and token" }
    }
    elseif ($MigrationToken) { Fail "the explicit failed copy $failedPath is not on the phone" }

    $imageKb = (Invoke-Root "du -sk '$ahb1/image' | awk '{print `$1}'").Trim()
    $dataBytes = (Invoke-Root "stat -c %s '$ahb1/data/data.img'").Trim()
    $free = (Invoke-Root "df -Pk /data/local/tmp | awk 'NR == 2 {print `$4}'").Trim()
    foreach ($v in @(@{ n = 'image size'; v = $imageKb }, @{ n = 'Data size'; v = $dataBytes }, @{ n = 'free space'; v = $free })) {
        if ($v.v -notmatch '^[0-9]+$') { Fail "cannot read the $($v.n): '$($v.v)'" }
    }
    $imageKb64 = [int64]$imageKb
    $dataBytes64 = [int64]$dataBytes
    $free64 = [int64]$free
    $need64 = $imageKb64 + [int64][math]::Ceiling([double]$dataBytes64 / 1024.0) + 2097152
    $failedKb = 0
    if ($failedPath -and ($failed -contains $failedPath)) {
        $failedKbText = (Invoke-Root "du -sk '$failedPath' | awk '{print `$1}'").Trim()
        if ($failedKbText -notmatch '^[0-9]+$') { Fail "cannot read the failed copy size" }
        $failedKb = [int64]$failedKbText
    }
    $cleanup = $free64 -lt $need64
    $stateText = if ($state) { $state } else { 'none' }
    $tokenText = if ($token) { $token } else { 'none' }
    $failedText = if ($failedPath) { $failedPath } else { 'none' }
    $journalText = if ($journal) { $journal.Dir } else { 'none' }
    $summary = @(
        "retry-preflight: stage=$Stage image=$stageImage state=$stateText",
        "retry-preflight: ahb1=$ahb1 owner=$owner mode=$mode",
        "retry-preflight: token=$tokenText failed=$failedText journal=$journalText",
        "retry-preflight: failed_kb=$failedKb free_kb=$free64 need_kb=$need64",
        "retry-preflight: cleanup_required=$([bool]$cleanup)"
    ) -join "`n"
    Save-Evidence 'retry-preflight.txt' $summary | Out-Null
    Say $summary
    if ($cleanup) {
        if ($failedPath -and ($failed -contains $failedPath)) {
            Say "retry-preflight: operator approval required before deleting the redundant failed copy $failedPath"
        } else {
            Fail "not enough free space for another migration (${free64} KiB free, ${need64} KiB needed); no failed copy to clean"
        }
    }
    [pscustomobject]@{ CleanupRequired = [bool]$cleanup; FailedPath = $failedPath; FreeKb = $free64; NeedKb = $need64; Token = $token }
}

function Test-ActiveSession {
    $state = ''
    try { $state = (Invoke-Root "cat $Stage/control/state 2>/dev/null").Trim() } catch { }
    if ($state -in @('starting','running','returning')) { return $true }
    $guest = (Invoke-Adb @('shell', 'pidof', 'xnuhost oneios-display OneiOSDisplay') -AllowFail).Text.Trim()
    return [bool]$guest
}

function Get-AppVersionCode {
    $d = (Invoke-Adb @('shell', "dumpsys package $AppPackage")).Text
    $m = [regex]::Match($d, 'versionCode=(\d+)')
    if (-not $m.Success) { Fail "OneOS ($AppPackage) is not installed" }
    [int]$m.Groups[1].Value
}

function Start-Swipes {
    $script = @'
#!/system/bin/sh
# One-finger vertical swipe on the phone's direct touchscreen; the framework is stopped, so evdev only.
for e in /dev/input/event*; do
  [ -e "$e" ] || continue
  [ "$(cat /sys/class/input/${e##*/}/device/name 2>/dev/null)" = "sec_touchscreen" ] && D=$e && break
done
[ -n "$D" ] || exit 1
while [ -e "$1" ]; do
  sendevent "$D" 3 47 0
  sendevent "$D" 3 57 1001
  sendevent "$D" 1 330 1
  y=600
  while [ "$y" -le 2400 ]; do
    sendevent "$D" 3 53 2048
    sendevent "$D" 3 54 "$y"
    sendevent "$D" 0 0 0
    y=$((y + 60))
    sleep 0.01
  done
  sendevent "$D" 3 57 -1
  sendevent "$D" 1 330 0
  sendevent "$D" 0 0 0
  sleep 0.25
done
'@
    $local = Join-Path ([IO.Path]::GetTempPath()) 'oneios_swipe.sh'
    Set-Content -LiteralPath $local -Value $script -Encoding ascii -NoNewline
    $remote = "$Stage/control/oneios_swipe.sh"
    $run = "$Stage/control/oneios_swipe.run"
    $tmp = "/data/local/tmp/oneios-swipe.sh"
    (Invoke-Adb @('push', $local, $tmp)).Text | Out-Null
    $want = (Get-FileHash -LiteralPath $local -Algorithm SHA256).Hash.ToLowerInvariant()
    $prep = Invoke-Root "set -e; cp $tmp $remote; chown 0:0 $remote; chmod 0500 $remote; rm -f $tmp; sha256sum $remote"
    Save-Evidence 'swipe-admission.txt' $prep | Out-Null
    if ($prep -notmatch [regex]::Escape($want)) { Fail "the admitted swipe helper is not the generated one ($prep)" }
    Invoke-Root "rm -f $run; touch $run; chown 0:0 $run; chmod 0600 $run; setsid sh $remote $run >/dev/null 2>&1 &" | Out-Null
    Say 'interaction: fixed vertical swipes started from the trusted control file'
}

function Stop-Swipes {
    Invoke-Root "rm -f $Stage/control/oneios_swipe.run" | Out-Null
    Say 'interaction: swipes stopped'
}

function Test-ReceiptText([string]$Text, [string]$Boot, [string]$Token, [int]$MaxSeconds) {
    if (-not $Boot -or -not $Token) { return 'the expected boot/token is missing' }
    $fields = @{}
    foreach ($line in ($Text -split "`n")) {
        if ($line -notmatch '^([a-z0-9_]+)=(.*)$') { continue }
        if ($fields.ContainsKey($Matches[1])) { return "the receipt repeats $($Matches[1])" }
        $fields[$Matches[1]] = $Matches[2]
    }
    foreach ($k in 'boot','token','start','max','end','reason','watcher_pid','watcher_birth','xnuhost_pid','xnuhost_birth','result','outcome') {
        if (-not $fields.ContainsKey($k)) { return "the receipt lacks $k" }
    }
    if ($fields['boot'] -ne $Boot) { return "the receipt names boot $($fields['boot']), not $Boot" }
    if ($fields['token'] -ne $Token) { return "the receipt names token $($fields['token']), not $Token" }
    if ($fields['result'] -notin @('inplace','failsafe')) { return "the receipt result is '$($fields['result'])'" }
    if ($fields['outcome'] -notmatch ('^' + [regex]::Escape($fields['result']) + '( |$)')) {
        return "the receipt outcome '$($fields['outcome'])' is not a $($fields['result']) outcome"
    }
    if ($fields['reason'] -notmatch '^[A-Za-z0-9._:-]+') { return 'the receipt reason is empty or malformed' }
    foreach ($k in 'start','max','end','watcher_pid','watcher_birth') {
        if ($fields[$k] -notmatch '^[0-9]+$') { return "the receipt $k is not numeric" }
    }
    if ([int]$fields['max'] -ne $MaxSeconds) { return "the receipt max is $($fields['max']), not $MaxSeconds" }
    if ([long]$fields['end'] -lt [long]$fields['start']) { return 'the receipt end precedes its start' }
    if ([long]$fields['watcher_pid'] -le 1 -or [long]$fields['watcher_birth'] -le 0) { return 'the receipt watcher identity is invalid' }
    if ($fields['xnuhost_pid'] -notmatch '^([0-9]+|unknown)$' -or $fields['xnuhost_birth'] -notmatch '^([0-9]+|unknown)$') {
        return 'the receipt xnuhost identity is malformed'
    }
    return $null
}

function Get-RecoveryClassification([bool]$Verified, [bool]$GuestStarted, [bool]$HealthOk, [string]$Result, [string]$BootNow, [string]$ExpectedBoot) {
    if (-not $Verified -or -not $GuestStarted -or -not $HealthOk) { return 'RECOVERY_NOT_VERIFIED' }
    if ($Result -eq 'inplace' -and $BootNow -eq $ExpectedBoot) { return 'PHYSICAL_INPLACE_RETURN_PASS' }
    if ($Result -eq 'failsafe' -and $BootNow -and $BootNow -ne $ExpectedBoot) { return 'PHYSICAL_REBOOT_RETURN_PASS' }
    return 'RECOVERY_NOT_VERIFIED'
}

function Assert-RecoveryHealthy([string]$ExpectedBoot = '') {
    $bootDone = (Invoke-Adb @('shell', 'getprop', 'sys.boot_completed')).Text.Trim()
    $zygote = (Invoke-Adb @('shell', 'getprop', 'init.svc.zygote')).Text.Trim()
    $zygote2 = (Invoke-Adb @('shell', 'getprop', 'init.svc.zygote_secondary') -AllowFail).Text.Trim()
    $server = (Invoke-Adb @('shell', 'pidof', 'system_server') -AllowFail).Text.Trim()
    $selinux = (Invoke-Root 'getenforce').Trim()
    $boot = (Invoke-Root 'cat /proc/sys/kernel/random/boot_id').Trim()
    $guest = (Invoke-Adb @('shell', 'pidof', 'xnuhost oneios-display OneiOSDisplay') -AllowFail).Text.Trim()
    if ($bootDone -ne '1' -or $zygote -ne 'running' -or -not $server) {
        Fail "One UI is not healthy (boot_completed='$bootDone', zygote='$zygote', system_server='$server')"
    }
    if ($zygote2 -and $zygote2 -ne 'running') { Fail "One UI's secondary zygote is '$zygote2'" }
    if ($selinux -ne 'Enforcing') { Fail "SELinux is '$selinux', not Enforcing" }
    if ($ExpectedBoot -and $boot -ne $ExpectedBoot) { Fail "the boot id changed to '$boot', expected '$ExpectedBoot'" }
    if ($guest) { Fail "a guest or display helper is still running ($guest)" }
    Save-Evidence 'recovery-health.txt' "boot=$boot selinux=$selinux boot_completed=$bootDone zygote=$zygote zygote_secondary=$(if ($zygote2) { $zygote2 } else { 'absent' }) system_server=$server guest=none" | Out-Null
}

function Assert-RecoveryReceipt([string]$Boot, [string]$Token, [int]$MaxSeconds) {
    $text = ''
    try { $text = Invoke-Root "cat $Stage/control/deadline.receipt" } catch { Fail "the recovery receipt is unreadable: $_" }
    Save-Evidence 'deadline-receipt.txt' $text | Out-Null
    $why = Test-ReceiptText $text $Boot $Token $MaxSeconds
    if ($why) { Fail "the recovery receipt is invalid: $why" }
    Say "return: receipt validated (boot $Boot, token $Token, watcher identity present)"
}

# One bounded read-only probe. A receipt is written in two phases: its
# identity/reason when return starts, then result/outcome when return finishes.
# Android may already report boot_completed=1 while the USB re-arm and final
# receipt publication are still in progress.
function Get-RecoverySnapshot([int]$TimeoutSeconds = 5) {
    $cmd = @'
S=__STAGE__
printf 'STATE='; cat "$S/control/state" 2>/dev/null; echo
printf 'BOOT='; cat /proc/sys/kernel/random/boot_id; echo
printf 'TOKEN='; sed -n 's/^token=//p' "$S/control/deadline" 2>/dev/null | head -n 1; echo
printf 'DBOOT='; sed -n 's/^boot=//p' "$S/control/deadline" 2>/dev/null | head -n 1; echo
printf 'REQUEST='; if [ -e "$S/session/return.request" ]; then echo yes; else echo no; fi
printf 'BOOT_COMPLETED='; getprop sys.boot_completed
printf 'ZYGOTE='; getprop init.svc.zygote
printf 'ZYGOTE_SECONDARY='; getprop init.svc.zygote_secondary
printf 'ZYGOTE_NEXT='; getprop init.svc.zygote_next
printf 'SYSTEM_SERVER='; pidof system_server || true; echo
printf 'SELINUX='; getenforce
printf 'GUEST='; pidof xnuhost oneios-display OneiOSDisplay; rc=$?; echo
printf 'GUEST_STATUS=%s\n' "$rc"
echo '@@RECEIPT@@'
cat "$S/control/deadline.receipt" 2>/dev/null || true
'@
    $text = Invoke-Root $cmd.Replace('__STAGE__', $Stage) $TimeoutSeconds
    $parts = $text -split '(?m)^@@RECEIPT@@[ \t]*\n?', 2
    if ($parts.Count -ne 2) { Fail 'recovery probe did not produce its receipt boundary' }
    $fields = @{}
    foreach ($line in ($parts[0] -split "`n")) {
        if ($line -match '^([A-Z_]+)=(.*)$') { $fields[$Matches[1]] = $Matches[2].Trim() }
    }
    [pscustomobject]@{ Fields = $fields; Receipt = $parts[1].Trim() }
}

function Get-RecoveryDecision($Snapshot, [string]$ExpectedBoot, [string]$ExpectedToken, [int]$MaxSeconds) {
    $f = $Snapshot.Fields
    $receipt = $Snapshot.Receipt
    # Ignore a previous generation's receipt; a partial current receipt is
    # pending, even if system_server and zygote are already running.
    if (-not $ExpectedBoot -or -not $ExpectedToken) { return 'pending' }
    $r = @{}
    foreach ($line in ($receipt -split "`n")) {
        if ($line -match '^([a-z0-9_]+)=(.*)$') { $r[$Matches[1]] = $Matches[2] }
    }
    if ($r['boot'] -ne $ExpectedBoot -or $r['token'] -ne $ExpectedToken -or
        -not $r.ContainsKey('result') -or -not $r.ContainsKey('outcome')) { return 'pending' }
    $why = Test-ReceiptText $receipt $ExpectedBoot $ExpectedToken $MaxSeconds
    if ($why) { Fail "the recovery receipt is invalid: $why" }
    if ($r['result'] -eq 'inplace') {
        if ($f['BOOT'] -ne $ExpectedBoot -or $f['STATE'] -ne 'returned') { return 'pending' }
    } elseif ($r['result'] -eq 'failsafe') {
        if (-not $f['BOOT'] -or $f['BOOT'] -eq $ExpectedBoot) { return 'pending' }
    }
    if ($f['BOOT_COMPLETED'] -ne '1' -or $f['ZYGOTE'] -ne 'running' -or
        $f['SYSTEM_SERVER'] -notmatch '^[0-9]+(?: [0-9]+)*$' -or $f['SELINUX'] -ne 'Enforcing' -or
        $f['GUEST'] -or $f['GUEST_STATUS'] -ne '1') { return 'pending' }
    foreach ($key in 'ZYGOTE_SECONDARY','ZYGOTE_NEXT') {
        if ($f[$key] -and $f[$key] -ne 'running') { return 'pending' }
    }
    return [string]$r['result']
}

function Invoke-ReturnAndVerify {
    param([int]$TimeoutSeconds = 180, [string]$ExpectedBoot = '', [string]$ExpectedToken = '')
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $asked = $false
    $pendingReported = $false
    $last = $null
    Say 'return: waiting for the current generation receipt and completed Android recovery'
    while ($timer.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        $left = [int][math]::Floor($TimeoutSeconds - $timer.Elapsed.TotalSeconds)
        if ($left -lt 1) { break }
        try { $last = Get-RecoverySnapshot ([math]::Min(5, $left)) }
        catch {
            Add-Content -LiteralPath (Join-Path $script:Evidence 'recovery-poll.txt') -Value "probe error: $_"
            Start-Sleep -Milliseconds 500
            continue
        }
        $f = $last.Fields
        $decision = Get-RecoveryDecision $last $ExpectedBoot $ExpectedToken 180
        Add-Content -LiteralPath (Join-Path $script:Evidence 'recovery-poll.txt') -Value "state=$($f['STATE']) boot=$($f['BOOT']) token=$($f['TOKEN']) health=$($f['BOOT_COMPLETED']) zygote=$($f['ZYGOTE']) decision=$decision"
        if ($decision -in @('inplace','failsafe')) {
            Save-Evidence 'deadline-receipt.txt' $last.Receipt | Out-Null
            Save-Evidence 'recovery-health.txt' "boot=$($f['BOOT']) selinux=$($f['SELINUX']) boot_completed=$($f['BOOT_COMPLETED']) zygote=$($f['ZYGOTE']) zygote_secondary=$($f['ZYGOTE_SECONDARY']) zygote_next=$($f['ZYGOTE_NEXT']) system_server=$($f['SYSTEM_SERVER']) guest=none" | Out-Null
            $script:RecoveryVerified = $true
            $script:ReturnDone = $true
            Say "return: $decision receipt and Android health verified"
            if ($decision -eq 'inplace') { return 'in-place' }
            return 'reboot'
        }
        # A watcher/thermal/deadline return already in progress owns the
        # request. Do not replace it with an operator request or race it.
        if (-not $asked -and $f['STATE'] -in @('starting','running') -and $f['REQUEST'] -eq 'no' -and
            $ExpectedToken -and $f['TOKEN'] -eq $ExpectedToken -and $f['DBOOT'] -eq $ExpectedBoot -and $f['BOOT'] -eq $ExpectedBoot) {
            $left = [int][math]::Floor($TimeoutSeconds - $timer.Elapsed.TotalSeconds)
            if ($left -lt 2) { break }
            $asked = $true
            $call = [math]::Min(20, $left)
            Say 'return: asking the active session to return; completion will be verified independently'
            $r = Invoke-OneiosTool @('phone', 'return', '--timeout', "$call", '--note', 'sm8850-upstream-qualification') -AllowFail -TimeoutSeconds $call
            Save-Evidence 'return.txt' $r.Text | Out-Null
            if ($r.Text -match 'no session is open: nothing to return from') { Say 'return: no open session reported; still waiting for matching receipt' }
        }
        elseif (-not $pendingReported -and ($f['STATE'] -eq 'returning' -or $f['REQUEST'] -eq 'yes')) {
            Say 'return: device-side return is pending; waiting for final receipt (not a recovery failure)'
            $pendingReported = $true
        }
        Start-Sleep -Milliseconds 500
    }
    if ($last) { Save-Evidence 'deadline-receipt-partial.txt' $last.Receipt | Out-Null }
    Fail 'return: timed out waiting for a complete current-generation receipt and verified Android health; no recovery PASS is claimed'
}

# A package either has the full upstream boot-addon pair or is a legacy
# qualification package. A partial pair is never admitted.
function Get-PackagedRuntimeAddon {
    $prop = $script:RuntimeManifest.PSObject.Properties['files']
    if (-not $prop) { return $false }
    $files = @($prop.Value)
    $pair = @($files | Where-Object { $_.path -in @('kernel/gpuaddon','kernel/gpuaddon.cdhashes') })
    if ($pair.Count -eq 0) { return $false }
    if ($pair.Count -ne 2 -or @($pair | Select-Object -ExpandProperty path -Unique).Count -ne 2) {
        Fail 'runtime manifest: incomplete boot-addon pair'
    }
    if (@($files | Where-Object { $_.path -in @('kernel/24A446/gpuaddon','kernel/24A446/gpuaddon.cdhashes') }).Count) {
        Fail 'runtime manifest: ambiguous 24A446 boot-addon selection'
    }
    foreach ($entry in $pair) {
        $p = Join-Path $Bundle $entry.path
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { Fail "missing standalone package input $($entry.path)" }
        if ((Get-FileHash -LiteralPath $p).Hash.ToLowerInvariant() -ne $entry.sha256 -or (Get-Item -LiteralPath $p).Length -ne [int64]$entry.size) {
            Fail "runtime manifest: standalone $($entry.path) differs from packaged input"
        }
    }
    return $true
}

function Assert-RuntimeAddon {
    if (-not (Get-PackagedRuntimeAddon)) { Fail 'the runtime package does not contain the upstream addon pair' }
    foreach ($name in 'kernel/gpuaddon','kernel/gpuaddon.cdhashes') {
        $want = (Get-FileHash -LiteralPath (Join-Path $Bundle $name)).Hash.ToLowerInvariant()
        $got = (Invoke-Root "sha256sum $Stage/runtime/$name | cut -d' ' -f1").Trim()
        if ($got -ne $want) { Fail "staged runtime addon $name differs from the admitted bundle" }
    }
    $r = Invoke-Root "set -e; test ! -e $Stage/runtime/kernel/24A446/gpuaddon; test ! -L $Stage/runtime/kernel/24A446/gpuaddon; test ! -e $Stage/runtime/kernel/24A446/gpuaddon.cdhashes; test ! -L $Stage/runtime/kernel/24A446/gpuaddon.cdhashes; echo DEFAULT_PAIR_OK"
    if ($r -notmatch 'DEFAULT_PAIR_OK') { Fail 'an unexpected build-specific addon would shadow the packaged pair' }
}

# Only use the upstream remove operation after the runtime pair has been
# verified. A hardlink backup retains the old image-side inode for rollback.
function Enable-RuntimeAddon {
    Assert-RuntimeAddon
    if (Test-ActiveSession) { Fail 'cannot align the addon during a session' }
    $present = (Invoke-Root "if [ -e $Stage/image/kernel.kc.gpuaddon ] || [ -L $Stage/image/kernel.kc.gpuaddon ]; then echo yes; else echo no; fi").Trim()
    if ($present -eq 'yes') {
        $backup = "$Stage/rollback/runtime-addon-$([guid]::NewGuid().ToString('N'))"
        $cmd = @'
set -e
umask 077
S=__STAGE__
B=__BACKUP__
test -f "$S/image/kernel.kc.gpuaddon"
test ! -L "$S/image/kernel.kc.gpuaddon"
mkdir -p "$S/rollback"
mkdir "$B"
chmod 0700 "$B"
ln "$S/image/kernel.kc.gpuaddon" "$B/kernel.kc.gpuaddon"
cp -p "$S/image.sha256" "$S/image.ids" "$B/"
echo BACKED_UP
'@
        $bk = Invoke-Root $cmd.Replace('__STAGE__',$Stage).Replace('__BACKUP__',$backup)
        if ($bk -notmatch 'BACKED_UP') { Fail 'could not preserve the image override and its stage records' }
        Save-Evidence 'runtime-addon-backup.txt' $backup | Out-Null
        try {
            $r = Invoke-OneiosTool @('phone','addon','--remove')
            Save-Evidence 'runtime-addon-remove.txt' $r.Text | Out-Null
            $ok = Invoke-Root "set -e; test ! -e $Stage/image/kernel.kc.gpuaddon; test ! -L $Stage/image/kernel.kc.gpuaddon; echo NO_OVERRIDE"
            if ($ok -notmatch 'NO_OVERRIDE') { Fail 'image-side addon still shadows the runtime pair' }
        } catch {
            $restore = Invoke-Root "set -e; if [ ! -e $Stage/image/kernel.kc.gpuaddon ]; then ln $backup/kernel.kc.gpuaddon $Stage/image/kernel.kc.gpuaddon; fi; cp -p $backup/image.sha256 $backup/image.ids $Stage/; sync; echo RESTORED"
            Save-Evidence 'runtime-addon-restore.txt' $restore | Out-Null
            throw
        }
    } elseif ($present -ne 'no') { Fail "unexpected image override state: $present" }
    $check = Invoke-OneiosTool @('phone','image-check')
    Save-Evidence 'runtime-addon-image-check.txt' $check.Text | Out-Null
    Say 'runtime addon: verified packaged pair; no image-side override; upstream loader selects it'
}

# Data itself is writable during guest sessions; its migration-time hash is historical.
function Get-ResumeProvenance([string]$Journal, [string]$Token, [string]$Receipt,
    [string]$ReceiptSha, [string]$SourceState, [string]$SourceSha, [string]$MissingPin) {
    $kv = @{}
    foreach ($line in ($Journal -split '\r?\n')) {
        if (-not $line) { continue }
        if ($line -notmatch '^([a-z0-9_]+)=(.*)$') { Fail 'resume: malformed migration journal' }
        if ($kv.ContainsKey($Matches[1])) { Fail 'resume: duplicate migration journal field' }
        $kv[$Matches[1]] = $Matches[2]
    }
    if ($Token -notmatch '^[A-Za-z0-9._-]+$' -or $kv['token'] -cne $Token -or
        $kv['stage'] -cne $Stage -or $kv['ahb1'] -cne '/data/adb/oneios-m3q-framework' -or
        $kv['new'] -cne "$Stage.new.$Token" -or $kv['old'] -cne "$Stage.pre-migration.$Token" -or
        $kv['data_status'] -cne 'consumed-copy-not-rearmed') {
        Fail 'resume: migration journal identity or consumed Data state does not match'
    }
    if ($Receipt -notmatch '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12} [0-9a-fA-F]{32,64}$') {
        Fail 'resume: data.consumed is malformed'
    }
    if ($ReceiptSha -notmatch '^[0-9a-fA-F]{64}$' -or
        $kv['data_receipt_sha256'] -notmatch '^[0-9a-fA-F]{64}$' -or
        $ReceiptSha -ne $kv['data_receipt_sha256']) {
        Fail 'resume: data.consumed SHA-256 differs from the migration journal'
    }
    if ($SourceState -ceq 'present') {
        if ($SourceSha -ne $ReceiptSha) { Fail 'resume: the copied data.consumed receipt differs from AHB1' }
        return 'source-and-journal'
    }
    if ($SourceState -cne 'missing') { Fail 'resume: AHB1 source state is invalid' }
    if ($MissingPin -notmatch '^[0-9a-fA-F]{64}$' -or $MissingPin -ne $ReceiptSha) {
        Fail 'resume: AHB1 is missing; an exact -MissingAhb1ReceiptSha256 pin from the migration journal is required'
    }
    return 'journal-and-operator-pin'
}

# Accept the transport's CRLF normalization and final Trim(), not missing
# boundaries, duplicate keys, partial journal, or stdout/stderr noise.
function ConvertFrom-ResumeProbe([string]$Text) {
    $lines = @($Text -split '\r?\n')
    $begin = [Array]::IndexOf($lines, '@@RESUME_PROBE_BEGIN@@')
    $journal = [Array]::IndexOf($lines, '@@JOURNAL@@')
    $end = [Array]::IndexOf($lines, '@@RESUME_PROBE_END@@')
    if ($begin -ne 0 -or $journal -le $begin -or $end -le $journal -or $end -ne ($lines.Count - 1)) {
        Fail "resume: incomplete provenance probe frame (begin=$begin journal=$journal end=$end lines=$($lines.Count)); see resume-provenance-probe.txt"
    }
    $fields = @{}
    for ($i = $begin + 1; $i -lt $journal; $i++) {
        if ($lines[$i] -notmatch '^(RECEIPT_SHA|RECEIPT|SOURCE|SOURCE_SHA)=(.*)$') { Fail 'resume: unexpected provenance probe output' }
        if ($fields.ContainsKey($Matches[1])) { Fail 'resume: duplicate provenance probe field' }
        $fields[$Matches[1]] = $Matches[2]
    }
    foreach ($key in 'RECEIPT_SHA','RECEIPT','SOURCE','SOURCE_SHA') {
        if (-not $fields.ContainsKey($key)) { Fail "resume: missing provenance field $key" }
    }
    $body = @()
    for ($i = $journal + 1; $i -lt $end; $i++) {
        if ($lines[$i] -match '^@@') { Fail 'resume: unexpected marker inside provenance journal' }
        $body += $lines[$i]
    }
    if (-not ($body -join [char]10).Trim()) { Fail 'resume: empty provenance journal' }
    [pscustomobject]@{ Fields = $fields; Journal = ($body -join [char]10) }
}

function Assert-ResumeProvenance([string]$Token) {
    if (-not $Token -or $Token -notmatch '^[A-Za-z0-9._-]+$') { Fail 'resume: a safe -MigrationToken is required' }
    $journalDir = "$Stage.migration.$Token"
    $old = "$Stage.pre-migration.$Token"
    # Private directories, single-link receipt files. Existing invalid AHB1 is not "missing".
    $probe = @'
set -e
S='__ONEIOS_PROBE_STAGE_PATH__'
J='__ONEIOS_PROBE_JOURNAL_PATH__'
O='__ONEIOS_PROBE_OLD_PATH__'
A=/data/adb/oneios-m3q-framework
echo '@@RESUME_PROBE_BEGIN@@'
bad() { echo "resume provenance: $*" >&2; exit 1; }
private_dir() {
    [ -d "$1" ] && [ ! -L "$1" ] && [ "$(stat -c '%u %a' "$1")" = '0 700' ]
}
private_file() {
    [ -f "$1" ] && [ ! -L "$1" ] && [ "$(stat -c '%u %a %h' "$1")" = '0 600 1' ]
}
for d in "$S" "$S/image" "$S/data" "$J" "$O"; do
    private_dir "$d" || bad "missing or unsafe directory $d"
done
for f in "$J/journal" "$S/data.consumed" "$S/data/data.img" "$S/data/unique-chip-id"; do
    private_file "$f" || bad "missing or unsafe file $f"
done
[ "$(stat -c %s "$S/data/data.img")" = 8589934592 ] || bad 'Data is not 8 GiB'
[ "$(stat -c %s "$S/data/unique-chip-id")" = 8 ] || bad 'unique-chip-id is not 8 bytes'
hash=$(sha256sum "$S/data.consumed") || bad 'cannot hash Data receipt'
printf 'RECEIPT_SHA=%s\n' "${hash%% *}"
printf 'RECEIPT=%s\n' "$(cat "$S/data.consumed")"
if [ -e "$A" ] || [ -L "$A" ]; then
    private_dir "$A" || bad 'AHB1 is not a private directory'
    private_file "$A/data.consumed" || bad 'AHB1 receipt missing or unsafe'
    hash=$(sha256sum "$A/data.consumed") || bad 'cannot hash AHB1 receipt'
    printf 'SOURCE=present\nSOURCE_SHA=%s\n' "${hash%% *}"
else
    printf 'SOURCE=missing\nSOURCE_SHA=\n'
fi
echo '@@JOURNAL@@'
cat "$J/journal"
printf '\n@@RESUME_PROBE_END@@\n'
'@
    # Replace whole assignments only; protocol markers must never be interpolated.
    $probe = $probe.Replace("S='__ONEIOS_PROBE_STAGE_PATH__'", "S='$Stage'")
    $probe = $probe.Replace("J='__ONEIOS_PROBE_JOURNAL_PATH__'", "J='$journalDir'")
    $probe = $probe.Replace("O='__ONEIOS_PROBE_OLD_PATH__'", "O='$old'")
    if ($probe -match '__ONEIOS_PROBE_[A-Z_]+__') { Fail 'resume: unresolved provenance probe path' }
    # Android's shell must receive a terminated final command; require the
    # completion marker even if the su/ADB wrapper returns zero on failure.
    $probe = $probe.Replace([string][char]13, '') + [char]10
    $result = Invoke-Root $probe
    $safe = ($result -replace '(?m)^RECEIPT=.*$', 'RECEIPT=<redacted>')
    Save-Evidence 'resume-provenance-probe.txt' $safe | Out-Null
    $parsed = ConvertFrom-ResumeProbe $result
    $fields = $parsed.Fields
    $mode = Get-ResumeProvenance $parsed.Journal $Token $fields['RECEIPT'] $fields['RECEIPT_SHA'] $fields['SOURCE'] $fields['SOURCE_SHA'] $MissingAhb1ReceiptSha256
    $evidence = @("migration=$Token", "source=$($fields['SOURCE'])", "receipt_sha256=$($fields['RECEIPT_SHA'])", "verification=$mode", 'data_rearm=none') -join [char]10
    Save-Evidence 'resume-provenance.txt' $evidence | Out-Null
    if ($mode -eq 'journal-and-operator-pin') {
        Say 'resume: AHB1 is absent; Data receipt matches the private journal and explicit operator pin. No AHB1 rollback copy remains.'
    } else { Say 'resume: Data receipt matches both AHB1 and the migration journal' }
}

# A watcher-driven return after guest exit need not leave return.request.
# Absence is normal; failed reads and transport errors remain failures.
function Assert-ResumeReturnRequest([string]$State) {
    if ($Stage -notmatch '^/[A-Za-z0-9_./-]+$') { Fail 'resume: invalid stage path for return request check' }
    $probe = @'
set -e
S='__ONEIOS_RETURN_PROBE_STAGE__'
D="$S/session"
P="$D/return.request"
[ -d "$D" ] && [ ! -L "$D" ] && [ -r "$D" ] && [ -x "$D" ] || { echo 'resume: session directory missing or unsafe' >&2; exit 1; }
if [ -L "$P" ]; then
    echo 'resume: return.request is a symlink' >&2
    exit 1
elif [ -e "$P" ]; then
    [ -f "$P" ] || { echo 'resume: return.request is not a regular file' >&2; exit 1; }
    cat "$P" >/dev/null
    echo RETURN_REQUEST_PRESENT
else
    echo RETURN_REQUEST_ABSENT
fi
'@
    $probe = $probe.Replace("S='__ONEIOS_RETURN_PROBE_STAGE__'", "S='$Stage'").Replace([string][char]13, '') + [char]10
    $request = (Invoke-Root $probe).Trim()
    switch -CaseSensitive ($request) {
        'RETURN_REQUEST_ABSENT' { return }
        'RETURN_REQUEST_PRESENT' {
            # An old marker is harmless after a completed return. The other
            # Resume checks still require healthy idle Android.
            if ($State -cne 'returned') { Fail 'resume: a return request is pending' }
            return
        }
        default { Fail "resume: unexpected return.request probe result: '$request'" }
    }
}

function Assert-ResumeStage([string]$Token, [switch]$LegacyAddon) {
    if (-not $Token) { Fail '-Resume requires -MigrationToken' }
    if ($Token -notmatch '^[A-Za-z0-9._-]+$') { Fail "MigrationToken is not a safe token: '$Token'" }
    $state = (Invoke-Root "cat $Stage/control/state 2>/dev/null").Trim()
    if ($state -in @('starting', 'running', 'returning')) { Fail "resume: a switch is active or pending (state '$state')" }
    $keys = (Invoke-Root "cat $Stage/control/keys/session 2>/dev/null").Trim()
    if ($keys) { Fail "resume: a session token is still present ('$keys'); recovery has not completed" }
    Assert-ResumeReturnRequest $state
    $guest = (Invoke-Adb @('shell', 'pidof', 'xnuhost oneios-display OneiOSDisplay') -AllowFail).Text.Trim()
    if ($guest) { Fail "resume: a guest or display helper is running ($guest)" }
    Assert-AndroidHealthy

    Assert-ResumeProvenance $Token
    $status = Invoke-OneiosTool @('phone', 'status') -AllowFail
    Save-Evidence 'resume-status.txt' $status.Text | Out-Null
    $imageCheck = Invoke-OneiosTool @('phone', 'image-check')
    Save-Evidence 'resume-image-check.txt' $imageCheck.Text | Out-Null

    $checks = @(
        @{ Remote = "$Stage/image/kernel.kc"; Local = (Join-Path $Bundle 'kernel/kernel.kc'); What = 'kernel.kc' },
        @{ Remote = "$Stage/image/kernel.kc.hashes"; Local = (Join-Path $Bundle 'kernel/kernel.kc.hashes'); What = 'kernel.kc.hashes' },
        @{ Remote = "$Stage/kb/kernelcache.macho"; Local = (Join-Path $Bundle 'kb/kernelcache.macho'); What = 'Apple kernelcache' }
    )
    if ($LegacyAddon -or -not (Get-PackagedRuntimeAddon)) {
        $checks += @{ Remote = "$Stage/image/kernel.kc.gpuaddon"; Local = (Join-Path $Bundle 'kernel/gpuaddon'); What = 'legacy Metal add-on' }
    } else {
        Assert-RuntimeAddon
        $override = Invoke-Root "set -e; test ! -e $Stage/image/kernel.kc.gpuaddon; test ! -L $Stage/image/kernel.kc.gpuaddon; echo NO_OVERRIDE"
        if ($override -notmatch 'NO_OVERRIDE') { Fail 'resume: remove the shadowing image override through -AlignRuntimeAddon first' }
    }
    foreach ($c in $checks) {
        $want = (Get-FileHash -LiteralPath $c.Local -Algorithm SHA256).Hash.ToLowerInvariant()
        $got = (Invoke-Root "sha256sum $($c.Remote) 2>/dev/null | cut -d' ' -f1").Trim().ToLowerInvariant()
        if ($got -ne $want) { Fail "resume: $($c.What) is $got, not the bundle's $want" }
    }
    $runtimeHash = (Invoke-Bounded 'wsl.exe' @('-d', $WslDistro, '--', 'sha256sum', "$WslRepo/out/sm8850-qual/runtime/bin/xnuhost") 60).Text
    if ($runtimeHash -notmatch '^([0-9a-f]{64})') { Fail 'resume: the staged runtime copy is not available in WSL' }
    $wantRuntime = $Matches[1]
    $gotRuntime = (Invoke-Root "sha256sum $Stage/runtime/bin/xnuhost 2>/dev/null | cut -d' ' -f1").Trim().ToLowerInvariant()
    if ($gotRuntime -ne $wantRuntime) { Fail "resume: runtime/bin/xnuhost is $gotRuntime, not the preserved $wantRuntime" }

    $pre = Invoke-Root "ONEIOS_ACK_EXPERIMENTAL=1 sh $Stage/oneios_switch.sh --check"
    Save-Evidence 'resume-root-preflight.txt' $pre | Out-Null
    if ($pre -notmatch 'PREFLIGHT OK') { Fail "resume: upstream root preflight refused: $pre" }
    Say "resume: migration $Token, runtime/kernel/Metal/kernelcache/image and data receipt verified"
}

function Install-SessionScripts {
    $dir = Join-Path $Bundle 'scripts'
    $files = @('oneios_root.sh', 'oneios_switch.sh', 'oneios_return.sh')
    $keyInstall = ''
    if (Test-Path -LiteralPath (Join-Path $dir 'oneios-keyevent')) {
        $files += 'oneios-keyevent'
        $keyInstall = @'
[ ! -f "$ST/bin/oneios-keyevent" ] || cp -p "$ST/bin/oneios-keyevent" "$BK/oneios-keyevent"
cp "$IN/oneios-keyevent" "$ST/bin/oneios-keyevent.new"
chmod 0755 "$ST/bin/oneios-keyevent.new"
chown 0:0 "$ST/bin/oneios-keyevent.new"
"$ST/bin/oneios-keyevent.new" --self-test
mv -f "$ST/bin/oneios-keyevent.new" "$ST/bin/oneios-keyevent"
sha256sum "$ST/bin/oneios-keyevent"
'@
    }
    foreach ($f in $files) {
        if (-not (Test-Path -LiteralPath (Join-Path $dir $f))) { Fail "the bundle has no scripts/$f" }
    }
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
    $inc = "/data/local/tmp/oneios-incoming.$stamp"
    $stageDir = "/data/local/tmp/oneios-incoming-stage.$stamp"
    (Invoke-Adb @('shell', "rm -rf $stageDir && mkdir -m 700 $stageDir")).Text | Out-Null
    foreach ($f in $files) {
        (Invoke-Adb @('push', (Join-Path $dir $f), "$stageDir/$f")).Text | Out-Null
    }
    $installer = @"
#!/system/bin/sh
set -e
ST=$Stage
IN=$inc
BK=`$ST/rollback/session-$stamp
mkdir -p "`$BK" "`$ST/bin"
for f in oneios_root.sh oneios_switch.sh oneios_return.sh; do
  [ -f "`$ST/`$f" ] && cp -p "`$ST/`$f" "`$BK/`$f" || true
done
[ -f "`$ST/bin/oneios_root.sh" ] && cp -p "`$ST/bin/oneios_root.sh" "`$BK/bin-oneios_root.sh" || true
$keyInstall
cp "`$IN/oneios_root.sh" "`$ST/bin/oneios_root.sh"
cp "`$IN/oneios_switch.sh" "`$IN/oneios_return.sh" "`$ST/"
chmod 0755 "`$ST/bin/oneios_root.sh" "`$ST/oneios_switch.sh" "`$ST/oneios_return.sh"
chown 0:0 "`$ST/bin/oneios_root.sh" "`$ST/oneios_switch.sh" "`$ST/oneios_return.sh"
sh -n "`$ST/oneios_switch.sh"
sh -n "`$ST/oneios_return.sh"
sh -n "`$ST/bin/oneios_root.sh"
sha256sum "`$ST/bin/oneios_root.sh" "`$ST/oneios_switch.sh" "`$ST/oneios_return.sh"
echo "@@OK session scripts"
"@
    $local = Join-Path ([IO.Path]::GetTempPath()) 'oneios_install_scripts.sh'
    Set-Content -LiteralPath $local -Value $installer -Encoding ascii
    (Invoke-Adb @('push', $local, "$stageDir/install-session-scripts.sh")).Text | Out-Null
    $expected = @{}
    foreach ($f in $files) {
        $expected[$f] = (Get-FileHash -LiteralPath (Join-Path $dir $f) -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    $expected['install-session-scripts.sh'] = (Get-FileHash -LiteralPath $local -Algorithm SHA256).Hash.ToLowerInvariant()
    $prep = Invoke-Root "set -e; rm -rf $inc; mkdir -m 700 $inc; cp $stageDir/* $inc/; chown 0:0 $inc/*; chmod 0500 $inc/*; rm -rf $stageDir; sha256sum $inc/*"
    Save-Evidence 'session-scripts-admission.txt' $prep | Out-Null
    foreach ($f in $expected.Keys) {
        if ($prep -notmatch ([regex]::Escape($expected[$f]) + '\s+.*/' + [regex]::Escape($f))) {
            Fail "the admitted $f is not the bundle's ($prep)"
        }
    }
    $r = Invoke-Root "sh $inc/install-session-scripts.sh"
    Save-Evidence 'session-scripts.txt' $r | Out-Null
    if ($r -notmatch '@@OK session scripts') { Fail "installing the upstream session scripts failed: $r" }
    if ($files -contains 'oneios-keyevent') {
        if ($r -notmatch 'KEYEVENT_SELFTEST=PASS' -or
            $r -notmatch ([regex]::Escape($expected['oneios-keyevent']) + '\s+.*/bin/oneios-keyevent')) {
            Fail 'the installed recovery key reader did not pass its self-test or hash check'
        }
    }
    Say "session scripts: upstream oneios_root.sh / oneios_switch.sh / oneios_return.sh installed (old copies in $Stage/rollback/session-$stamp)"
}

function Install-GpuAddon([string]$RuntimeDir) {
    if (Get-PackagedRuntimeAddon) {
        Enable-RuntimeAddon
        return
    }
    $addon = "$RuntimeDir/kernel/gpuaddon"
    $hashes = "$addon.cdhashes"
    & wsl.exe -d $WslDistro -- test -f $addon 2>$null
    if ($LASTEXITCODE -ne 0) {
        $addonWin = Join-Path $Bundle 'kernel/gpuaddon'
        $hashesWin = "$addonWin.cdhashes"
        if (-not (Test-Path -LiteralPath $addonWin)) {
            Fail 'neither the runtime package nor the bundle carries kernel/gpuaddon'
        }
        $addon = ConvertTo-WslPath $addonWin
        $hashes = ConvertTo-WslPath $hashesWin
    }
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
    # This runtime's oneios-tool has no `addon --backup` (it is newer than this pin); the files phone addon rewrites
    # are copied aside here, so a failed install can be put back byte for byte.
    $backup = "$Stage/rollback/addon-$stamp"
    $bk = Invoke-Root "set -e; mkdir -p $backup; cd $Stage/image; for f in kernel.kc.gpuaddon overlay/userland/owner-trust.json manifest.json image.sha256 image.ids; do if [ -f `$f ]; then cp -p `$f $backup/`$(echo `$f | tr / _); echo kept `$f; else echo absent `$f; fi; done; echo BACKED_UP"
    Save-Evidence 'addon-backup.txt' $bk | Out-Null
    if ($bk -notmatch 'BACKED_UP') { Fail "backing up the add-on state failed: $bk" }
    $script:AddonBackup = $backup
    $r = Invoke-OneiosTool @('phone', 'addon', $addon, '--cdhashes', $hashes)
    Save-Evidence 'addon.txt' $r.Text | Out-Null
    $script:AddonUpdated = $true
    Say "GPU add-on: staged from $addon (previous add-on state in $backup)"
}

function Restore-GpuAddon {
    if (-not $script:AddonBackup) { return }
    $b = $script:AddonBackup
    $r = Invoke-Root "set -e; cd $Stage/image; for f in kernel.kc.gpuaddon overlay/userland/owner-trust.json manifest.json image.sha256 image.ids; do n=`$(echo `$f | tr / _); if [ -f $b/`$n ]; then cp -p $b/`$n `$f; else rm -f `$f; fi; done; echo RESTORED"
    Save-Evidence 'addon-restore.txt' $r | Out-Null
    if ($r -notmatch 'RESTORED') { Say "add-on restore failed: $r" } else { Say 'GPU add-on state restored from the pre-change copy' }
}

function Install-Kernelcache {
    $kc = Join-Path $Bundle 'kb/kernelcache.macho'
    $kcShaFile = Join-Path $Bundle 'kb/kernelcache.sha256'
    if (-not (Test-Path -LiteralPath $kc) -or -not (Test-Path -LiteralPath $kcShaFile)) {
        Fail 'the bundle has no kb/kernelcache.macho + kernelcache.sha256'
    }
    $sha = (Get-Content -LiteralPath $kcShaFile -Raw).Trim().ToLowerInvariant()
    $got = (Get-FileHash -LiteralPath $kc -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($sha -ne $got) { Fail "the bundle kernelcache is not its recorded hash ($got vs $sha)" }
    $size = (Get-Item -LiteralPath $kc).Length
    $state = Invoke-Root "if [ -L $Stage/kb/kernelcache.macho ]; then echo SYMLINK; elif [ -f $Stage/kb/kernelcache.macho ]; then stat -c '%u:%a:%h:%s' $Stage/kb/kernelcache.macho; fi"
    Save-Evidence 'kernelcache-before.txt' $state | Out-Null
    if ($state -match 'SYMLINK') { Fail "$Stage/kb/kernelcache.macho is a symlink" }
    if ($state -match '^[0-9]+:[0-9]+:[0-9]+:[0-9]+$') {
        $phoneSha = (Invoke-Root "sha256sum $Stage/kb/kernelcache.macho 2>/dev/null | cut -d' ' -f1").Trim().ToLowerInvariant()
        $phoneRec = (Invoke-Root "cat $Stage/kb/kernelcache.sha256 2>/dev/null").Trim().ToLowerInvariant()
        if ($phoneSha -ne $sha) { Fail "the phone's kernelcache is ${phoneSha}, not the bundle's $sha; refusing to replace an unverified input" }
        if ($state -notmatch '^0:600:1:') { Fail "the phone's kernelcache is not root-owned 0600 single-link: $state" }
        if ($phoneRec -ne $sha) { Fail "the phone's kernelcache receipt does not match its bytes" }
        Say "kernelcache: the phone already has the receipt-bound $sha"
        return
    }
    $tmp = "/data/local/tmp/oneios-kc.$([guid]::NewGuid().ToString('N')).macho"
    (Invoke-Adb @('push', $kc, $tmp) -TimeoutSeconds 300).Text | Out-Null
    $pushed = (Invoke-Root "sha256sum $tmp | cut -d' ' -f1").Trim().ToLowerInvariant()
    if ($pushed -ne $sha) { Fail "the pushed kernelcache is $pushed, not $sha" }
    $r = Invoke-Root "sh $Stage/bin/oneios_root.sh kbinput kernelcache.macho $size $sha < $tmp" 900
    Save-Evidence 'kernelcache-admission.txt' $r | Out-Null
    Invoke-Root "rm -f $tmp" | Out-Null
    if ($r -notmatch '@@OK kbinput kernelcache.macho') { Fail "upstream kernelcache admission failed: $r" }
    $after = Invoke-Root "set -e; [ -f $Stage/kb/kernelcache.macho ] && [ ! -L $Stage/kb/kernelcache.macho ]; stat -c '%u:%a:%h:%s' $Stage/kb/kernelcache.macho; sha256sum $Stage/kb/kernelcache.macho | cut -d' ' -f1; cat $Stage/kb/kernelcache.sha256"
    Save-Evidence 'kernelcache-after.txt' $after | Out-Null
    if ($after -notmatch "^0:600:1:$size") { Fail "the admitted kernelcache has the wrong ownership/size: $after" }
    if ($after -notmatch $sha) { Fail "the admitted kernelcache does not hash to ${sha}: $after" }
    Say "kernelcache: admitted $sha through oneios_root.sh kbinput"
}

function Push-RootFiles([string]$LocalDir, [string[]]$Names, [string]$RootIncoming) {
    $token = [guid]::NewGuid().ToString('N')
    $shellIn = "/data/local/tmp/oneios-incoming.$token"
    $r = (Invoke-Adb @('shell', "rm -rf $shellIn && mkdir -m 755 $shellIn")).Text
    $want = @{}
    foreach ($n in $Names) {
        $src = Join-Path $LocalDir $n
        if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { Fail "missing local file $src" }
        $want[$n] = (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash.ToLowerInvariant()
        (Invoke-Adb @('push', $src, "$shellIn/$n")).Text | Out-Null
    }
    $prep = Invoke-Root "set -e; rm -rf $RootIncoming; mkdir -m 700 $RootIncoming; for f in $($Names -join ' '); do cp $shellIn/`$f $RootIncoming/`$f; chmod 600 $RootIncoming/`$f; chown 0:0 $RootIncoming/`$f; done; sha256sum $RootIncoming/*; rm -rf $shellIn"
    Save-Evidence "incoming-$([IO.Path]::GetFileName($RootIncoming)).txt" $prep | Out-Null
    $got = @{}
    foreach ($line in ($prep -split "`n")) {
        if ($line -match '^([0-9a-f]{64})  (.+)$') {
            $got[[IO.Path]::GetFileName($Matches[2])] = $Matches[1]
        }
    }
    foreach ($n in $Names) {
        if (-not $got.ContainsKey($n) -or $got[$n] -ne $want[$n]) {
            Fail "incoming $RootIncoming/$n is not the bundle's ${n} (got $($got[$n]), want $($want[$n]))"
        }
    }
    $RootIncoming
}

function Remove-RootIncoming([string]$Path) {
    try { Invoke-Root "rm -rf $Path" | Out-Null } catch { }
}

function Update-KernelIfNeeded {
    $manifest = $script:RuntimeManifest
    if (-not $manifest) { Fail 'the runtime manifest was not admitted' }
    $want = $null
    if ($manifest.PSObject.Properties.Name -contains 'kernels' -and $manifest.kernels.Count -gt 0) {
        $want = $manifest.kernels[0]
    }
    elseif ($manifest.PSObject.Properties.Name -contains 'kernel' -and $manifest.kernel) {
        $want = $manifest.kernel
    }
    if (-not $want) { Fail 'the runtime carries no kernel: refusing to boot the preserved image kernel (a mixed generation)' }
    $wantBid = if ($want -is [string]) { $null } else { $want.build_id }
    if (-not $wantBid) { Fail 'the runtime manifest names no kernel build id: cannot check the image''s generation' }
    $phoneBid = (Invoke-Root "sed -n 's/^kernel_build_id=//p' $Stage/image.conf | tail -n 1").Trim()
    if ($phoneBid -eq $wantBid) {
        Say "kernel: the staged image already has $wantBid"
        return
    }
    $k = Join-Path $Bundle 'kernel'
    foreach ($f in 'kernel.kc', 'kernel.kc.hashes', 'kernel.kc.build.json') {
        if (-not (Test-Path -LiteralPath (Join-Path $k $f))) { Fail "the bundle has no kernel/$f; refusing to switch on a mixed runtime/kernel generation" }
    }
    Install-Kernelcache
    $kb = Join-Path $Bundle 'kb'
    $kbNames = @('reviewed.json', 'pairs.json', 'stubs.json', 'lead.json', 'user.json', 'profile.toml')
    foreach ($f in $kbNames) {
        if (-not (Test-Path -LiteralPath (Join-Path $kb $f))) { Fail "the bundle has no kb/$f" }
    }
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
    $kbIn = Push-RootFiles $kb $kbNames "$Stage/.kb-incoming.$stamp"
    $kbBackup = "$Stage/rollback/kb-$stamp"
    $stageKb = Invoke-Root "set -e; mkdir -p $kbBackup; for f in $Stage/kb/*.json $Stage/kb/profile.toml; do [ -f `$f ] && cp -p `$f $kbBackup/ || true; done; cp -p $kbIn/* $Stage/kb/; chmod 0600 $Stage/kb/*.json $Stage/kb/profile.toml; chown 0:0 $Stage/kb/*.json $Stage/kb/profile.toml; echo STAGED"
    Save-Evidence 'kb-stage.txt' $stageKb | Out-Null
    if ($stageKb -notmatch 'STAGED') { Fail "staging the prelink inputs failed: $stageKb" }
    Remove-RootIncoming $kbIn
    Say 'kernel: replacing the image kernel with the bundle''s (upstream finish kernel, old set kept in kernel.prev)'
    $kNames = @(Get-ChildItem -LiteralPath $k -File | ForEach-Object Name)
    $kIn = Push-RootFiles $k $kNames "$Stage/.kernel-incoming.$stamp"
    Invoke-Root "set -e; rm -rf $Stage/make-kernel/out && mkdir -p $Stage/make-kernel/out && cp -p $kIn/* $Stage/make-kernel/out/" | Out-Null
    Remove-RootIncoming $kIn
    $kcSha = (Invoke-Root "sha256sum $Stage/make-kernel/out/kernel.kc | cut -d' ' -f1").Trim()
    $r = Invoke-Root "cd $Stage && sh bin/oneios_root.sh finish kernel $kcSha $wantBid" 900
    Save-Evidence 'kernel-update.txt' $r | Out-Null
    if ($r -notmatch '@@OK finish kernel') { Fail "the kernel update failed: $r" }
    $after = (Invoke-Root "sed -n 's/^kernel_build_id=//p' $Stage/image.conf | tail -n 1").Trim()
    if ($after -ne $wantBid) { Fail "the image still reports kernel $after, not $wantBid" }
    $script:KernelUpdated = $true
}

function Install-MigrationScript([string]$Token) {
    $dir = "/data/local/tmp/oneios-migration.$Token"
    $tmp = "/data/local/tmp/oneios-migration-$Token.sh"
    $script:MigrationDir = $dir
    $local = Join-Path $Bundle 'migrate-ahb1.sh'
    (Invoke-Adb @('push', $local, $tmp) 120).Text | Out-Null
    $want = (Get-FileHash -LiteralPath $local -Algorithm SHA256).Hash.ToLowerInvariant()
    $prep = Invoke-Root "set -e; rm -rf $dir; mkdir -m 700 $dir; cp $tmp $dir/migrate-ahb1.sh; chown 0:0 $dir/migrate-ahb1.sh; chmod 0500 $dir/migrate-ahb1.sh; rm -f $tmp; echo PREP_OK"
    if ($prep -notmatch 'PREP_OK') { Fail "could not install the migration helper: $prep" }
    $got = (Invoke-Root "sha256sum $dir/migrate-ahb1.sh | cut -d' ' -f1").Trim().ToLowerInvariant()
    if ($want -ne $got) { Fail "the installed migration script is not the bundle's ($got vs $want)" }
    $dir
}

function Invoke-Migration([string]$Verb, [string]$Token, [switch]$AllowFail) {
    $r = Invoke-Root "sh $script:MigrationDir/migrate-ahb1.sh $Verb $Token" 1800
    Save-Evidence "migration-$Verb.txt" $r | Out-Null
    if (-not $AllowFail) {
        switch ($Verb) {
            'inventory' { if ($r -notmatch 'MIGRATION_INVENTORY=OK') { Fail "migration inventory refused: $r" } }
            'apply' { if ($r -notmatch 'MIGRATION=APPLIED') { Fail "migration apply failed: $r" } }
            'rollback' { if ($r -notmatch 'MIGRATION=ROLLED_BACK') { Fail "migration rollback failed: $r" } }
            default { }
        }
    }
    $r
}

function Show-Summary([string]$Result) {
    $lines = @(
        "SM8850 qualification: $Result",
        "serial: $Serial",
        "oneios: 5c5f54c9 (runtime 963c0072)",
        "bundle: $Bundle",
        "evidence: $script:Evidence"
    )
    if (Test-Path -LiteralPath (Join-Path $script:Evidence 'measure.json')) {
        $lines += (Get-Content -LiteralPath (Join-Path $script:Evidence 'measure.json') -Raw).Trim()
    }
    $text = $lines -join "`n"
    try { Set-Clipboard -Value $text } catch { Say "clipboard unavailable: $_" }
    Save-Evidence 'summary.txt' $text | Out-Null
    Say 'summary copied to the Windows clipboard'
}

# Snapshot complete lines on the device, before the expensive log transfer.
# The marker records the log's inode and the session/boot identity.
function Get-MeasurementMark {
    $cmd = @'
set -e
S=__STAGE__
L="$S/session/xnuhost.log"
test "$(cat "$S/control/state")" = running
test -f "$L"
test ! -L "$L"
# phone log chooses the newer of the OneOS and Treble paths. Refuse a
# competing path instead of applying these line markers to another log.
if [ -e "$S/logs/xnuhost.log" ] || [ -L "$S/logs/xnuhost.log" ]; then
    test ! -L "$S/logs/xnuhost.log"
    test "$(stat -c %Y "$S/logs/xnuhost.log")" -le "$(stat -c %Y "$L")"
fi
printf 'BOOT=%s\n' "$(cat /proc/sys/kernel/random/boot_id)"
printf 'TOKEN=%s\n' "$(sed -n 's/^token=//p' "$S/control/deadline")"
printf 'INODE=%s\n' "$(stat -c '%d:%i' "$L")"
printf 'LINES=%s\n' "$(wc -l < "$L" | tr -d '[:space:]')"
printf 'UPTIME=%s\n' "$(cut -d' ' -f1 /proc/uptime)"
'@
    $raw = Invoke-Root $cmd.Replace('__STAGE__',$Stage) 5
    $f = @{}
    foreach ($line in ($raw -split '\n')) {
        if ($line -match '^([A-Z]+)=(.*)$') { $f[$Matches[1]] = $Matches[2].Trim() }
    }
    if ($f['BOOT'] -ne $script:ExpectedBoot -or $f['TOKEN'] -ne $script:SessionToken -or
        $f['INODE'] -notmatch '^[0-9]+:[0-9]+$' -or $f['LINES'] -notmatch '^[0-9]+$' -or
        $f['UPTIME'] -notmatch '^[0-9]+(?:\.[0-9]+)?$') {
        Fail "invalid measurement mark: $raw"
    }
    [pscustomobject]@{
        Boot = $f['BOOT']; Token = $f['TOKEN']; Inode = $f['INODE']
        Lines = [int]$f['LINES']
        Uptime = [double]::Parse($f['UPTIME'], [Globalization.CultureInfo]::InvariantCulture)
    }
}

function Measure-Log([string]$Path, [int]$StartLine = -1, [int]$EndLine = -1, [double]$WallSeconds = 0) {
    $all = @(Get-Content -LiteralPath $Path -ErrorAction Stop)
    if ($StartLine -ge 0) {
        if ($EndLine -lt $StartLine -or $EndLine -gt $all.Count) { Fail "measurement interval [$StartLine,$EndLine) is outside the log's $($all.Count) lines" }
        $lines = if ($EndLine -gt $StartLine) { @($all[$StartLine..($EndLine - 1)]) } else { @() }
    }
    else { $lines = $all }
    $kr = 'display: 10 s: KMS (\d+) queued, (\d+) committed, (\d+) completed, (\d+) replaced before completion, (\d+) stale, (\d+) duplicate events, (\d+) failed fences,[^\n]*?over ([0-9.]+) s[^\n]*'
    $gr = 'frame: 10 s: (\d+) guest frames \(([0-9.]+)/s\)'
    $k = @([regex]::Matches(($lines -join "`n"), $kr))
    $g = @([regex]::Matches(($lines -join "`n"), $gr))
    # Each stream has its own reporting boundaries. The first row of each
    # may include activity before the mark, regardless of intervening logs.
    if ($StartLine -ge 0) {
        $k = @($k | Select-Object -Skip 1)
        $g = @($g | Select-Object -Skip 1)
    }
    $n = if ($StartLine -ge 0) { [math]::Max(1, [math]::Floor($MeasureSeconds / 10) - 1) } else { [math]::Max(1, [math]::Floor($MeasureSeconds / 10)) }
    $queued = 0; $committed = 0; $completed = 0; $replaced = 0; $stale = 0; $duplicate = 0; $fenceErrors = 0; $seconds = 0.0
    $validRows = $true
    foreach ($m in $k) {
        $dt = [double]::Parse($m.Groups[8].Value, [Globalization.CultureInfo]::InvariantCulture)
        if ($dt -le 0) { $validRows = $false }
        $queued += [int]$m.Groups[1].Value
        $committed += [int]$m.Groups[2].Value
        $completed += [int]$m.Groups[3].Value
        $replaced += [int]$m.Groups[4].Value
        $stale += [int]$m.Groups[5].Value
        $duplicate += [int]$m.Groups[6].Value
        $fenceErrors += [int]$m.Groups[7].Value
        $seconds += $dt
    }
    # Guest frame windows need not coincide with KMS windows. Estimate their
    # own durations using the rate already emitted by xnuhost, not KMS time.
    $gFrames = 0; $gSeconds = 0.0; $validGuest = $true
    foreach ($m in $g) {
        $frames = [int]$m.Groups[1].Value
        $rate = [double]::Parse($m.Groups[2].Value, [Globalization.CultureInfo]::InvariantCulture)
        $gFrames += $frames
        if ($rate -gt 0) { $gSeconds += $frames / $rate } else { $validGuest = $false }
    }
    $boundOk = $validRows -and $seconds -gt 0
    $coverage = $null
    if ($StartLine -ge 0 -and $WallSeconds -gt 0) {
        $coverage = [math]::Round($seconds / $WallSeconds, 3)
        # The device prints durations rounded to tenths. Allow only a small
        # accumulated rounding tolerance, not extra seconds of log transfer.
        $boundOk = $boundOk -and $seconds -le ($WallSeconds + 0.1 * $k.Count + 0.25)
        $validGuest = $validGuest -and $gSeconds -le ($WallSeconds + 0.2 * $g.Count + 0.5)
    }
    $sufficient = $boundOk -and $k.Count -ge [math]::Max(1, [math]::Ceiling($n * 0.8))
    if ($StartLine -ge 0) {
        $sufficient = $sufficient -and $WallSeconds -gt 0 -and $coverage -ge 0.8 -and
            $WallSeconds -ge ($MeasureSeconds - 0.5) -and $WallSeconds -le ($MeasureSeconds + 2)
    }
    $p50 = $null; $p95 = $null; $p99 = $null
    for ($i = $k.Count - 1; $i -ge 0; $i--) {
        if ($k[$i].Value -match 'interval p50/p95/p99 ([0-9.]+)/([0-9.]+)/([0-9.]+) ms') {
            $p50 = [double]$Matches[1]; $p95 = [double]$Matches[2]; $p99 = [double]$Matches[3]
            break
        }
    }
    [pscustomobject]@{
        ExpectedWindows = $n
        Windows = $k.Count
        Sufficient = $sufficient
        IntervalStartLine = $StartLine
        IntervalEndLine = $EndLine
        WallSeconds = if ($WallSeconds -gt 0) { [math]::Round($WallSeconds, 3) } else { $null }
        Coverage = $coverage
        BoundsValid = $boundOk
        Seconds = [math]::Round($seconds, 1)
        Queued = $queued
        Committed = $committed
        Completed = $completed
        Replaced = $replaced
        StaleEvents = $stale
        DuplicateEvents = $duplicate
        FailedFences = $fenceErrors
        CompletedFps = if ($boundOk) { [math]::Round($completed / $seconds, 2) } else { $null }
        QueuedFps = if ($boundOk) { [math]::Round($queued / $seconds, 2) } else { $null }
        CommittedFps = if ($boundOk) { [math]::Round($committed / $seconds, 2) } else { $null }
        CompletionP50Ms = $p50
        CompletionP95Ms = $p95
        CompletionP99Ms = $p99
        IntervalPercentilesScope = 'last selected KMS reporting row; not aggregate or flip latency'
        GuestFrames = $gFrames
        GuestSecondsEstimate = [math]::Round($gSeconds, 2)
        GuestFps = if ($validGuest -and $gSeconds -gt 0) { [math]::Round($gFrames / $gSeconds, 2) } else { $null }
        LastKms = if ($k.Count) { ($k[-1].Value) } else { '' }
    }
}


function Get-SessionSnapshot {
    $cmd = @'
S=__STAGE__
printf 'STATE='; cat "$S/control/state" 2>/dev/null; echo
printf 'TOKEN='; sed -n 's/^token=//p' "$S/control/deadline" 2>/dev/null | head -n 1; echo
printf 'KEYS='; cat "$S/control/keys/session" 2>/dev/null; echo
printf 'START='; sed -n 's/^start=//p' "$S/control/deadline" 2>/dev/null | head -n 1; echo
printf 'DBOOT='; sed -n 's/^boot=//p' "$S/control/deadline" 2>/dev/null | head -n 1; echo
printf 'MAX='; sed -n 's/^max=//p' "$S/control/deadline" 2>/dev/null | head -n 1; echo
printf 'BOOT='; cat /proc/sys/kernel/random/boot_id 2>/dev/null; echo
printf 'UPTIME='; cut -d' ' -f1 /proc/uptime 2>/dev/null; echo
printf 'STOPPED='; if [ -e "$S/control/stopped" ]; then echo yes; else echo no; fi
printf 'XNUHOST='; cat "$S/control/xnuhost.pid" 2>/dev/null; echo
printf 'XEXIT='; head -n 1 "$S/session/xnuhost.exit" 2>/dev/null; echo
printf 'PANIC='; tail -c 65536 "$S/session/xnuhost.log" 2>/dev/null | tr -d '\000' | grep -c 'guest panic: the kernel halted'; echo
printf 'READY='; if [ -e "$S/session/ready" ]; then echo yes; else echo no; fi
printf 'RECEIPT='; if [ -e "$S/control/deadline.receipt" ]; then echo yes; else echo no; fi
printf 'REASON='; sed -n 's/^reason=//p' "$S/control/deadline.receipt" 2>/dev/null | head -n 1; echo
printf 'RESULT='; sed -n 's/^result=//p' "$S/control/deadline.receipt" 2>/dev/null | head -n 1; echo
printf 'OUTCOME='; sed -n 's/^outcome=//p' "$S/control/deadline.receipt" 2>/dev/null | head -n 1; echo
printf 'RTOKEN='; sed -n 's/^token=//p' "$S/control/deadline.receipt" 2>/dev/null | head -n 1; echo
printf 'RSTART='; sed -n 's/^start=//p' "$S/control/deadline.receipt" 2>/dev/null | head -n 1; echo
printf 'RBOOT='; sed -n 's/^boot=//p' "$S/control/deadline.receipt" 2>/dev/null | head -n 1; echo
printf 'THERMAL='; sed -n 's/^reason=//p' "$S/control/thermal.fault" 2>/dev/null | head -n 1; echo
printf 'THERMAL_DETAIL='; sed -n 's/^detail=//p' "$S/control/thermal.fault" 2>/dev/null | head -n 1; echo
printf 'TTOKEN='; sed -n 's/^token=//p' "$S/control/thermal.fault" 2>/dev/null | head -n 1; echo
printf 'TBOOT='; sed -n 's/^boot=//p' "$S/control/thermal.fault" 2>/dev/null | head -n 1; echo
printf 'REQUEST='; head -c 200 "$S/session/return.request" 2>/dev/null | tr '\n' ' '; echo
printf 'LOGREADY='; tail -c 8192 "$S/session/xnuhost.log" 2>/dev/null | grep -c 'guest ready: first frame'; echo
printf 'KMS='; tail -c 65536 "$S/session/xnuhost.log" 2>/dev/null | sed -n 's/.*KMS [0-9][0-9]* queued, [0-9][0-9]* committed, \([0-9][0-9]*\) completed.*/\1/p' | tail -n 1; echo
printf 'DISPLAYLOG='; grep -c -e 'first frame posted' -e 'layer up' "$S/control/display.log" 2>/dev/null; echo
printf 'DISPLAYPID='; cat "$S/control/display.pid" 2>/dev/null; echo
'@
    $text = Invoke-Root $cmd.Replace('__STAGE__', $Stage)
    $kv = @{}
    foreach ($line in ($text -split "`n")) {
        if ($line -match '^([A-Z_]+)=(.*)$') { $kv[$Matches[1]] = $Matches[2] }
    }
    $kv
}

# A current generation's return is terminal for startup, even while
# the final recovery receipt is still pending. Do not start measuring on
# stale readiness/KMS rows once return has started. The recovery poll
# continues to verify the complete receipt and Android health separately.
function Get-StartupReturnReason($Snapshot, [string]$Token, [long]$Start, [string]$Boot) {
    if (-not $Token -or $Start -le 0 -or -not $Boot) { return '' }
    if ($Snapshot['STATE'] -notin @('returning','returned') -or
        $Snapshot['RTOKEN'] -cne $Token -or $Snapshot['RSTART'] -ne "$Start" -or
        $Snapshot['RBOOT'] -cne $Boot -or $Snapshot['RECEIPT'] -ne 'yes') { return '' }
    $pidText = [string]$Snapshot['XNUHOST']
    if ($pidText -match '^[1-9][0-9]*$' -and
        $Snapshot['XEXIT'] -ceq "pid $pidText exit 4" -and
        $Snapshot['PANIC'] -match '^[1-9][0-9]*$') { return 'GUEST_PANIC' }
    if ($Snapshot['STATE'] -eq 'returned' -and $Snapshot['RESULT'] -and $Snapshot['OUTCOME']) { return 'RETURNED' }
    return 'EARLY_RETURN'
}

function Wait-SessionStartup([int]$Warmup, [int]$Measure, [bool]$DisplayDrm, [string]$PreviousToken, [long]$PreviousStart) {
    $phases = @('SWITCH_ACCEPTED')
    $phase = 'SWITCH_ACCEPTED'
    $accepted = Get-Date
    $token = ''
    $start = 0
    $max = 0
    $early = ''
    $last = ''
    $newGeneration = $false
    $log = Join-Path $script:Evidence 'lifecycle.txt'
    while (((Get-Date) - $accepted).TotalSeconds -lt 90) {
        try { $s = Get-SessionSnapshot } catch {
            Add-Content -LiteralPath $log -Value "t=$([math]::Round(((Get-Date) - $accepted).TotalSeconds, 1)) snapshot_error=$($_.Exception.Message)"
            Start-Sleep -Seconds 1
            continue
        }
        $state = [string]$s['STATE']
        $uptime = 0
        if ($s['UPTIME'] -match '^[0-9]+') { $uptime = [int64]$Matches[0] }
        $bootNow = [string]$s['BOOT']
        if ($s['TOKEN'] -match '^[A-Za-z0-9._-]+$' -and $s['TOKEN'] -ne $PreviousToken -and
            $s['START'] -match '^[0-9]+$' -and [int64]$s['START'] -gt 0 -and [int64]$s['START'] -le $uptime -and
            $s['MAX'] -eq '180' -and $s['DBOOT'] -eq $script:ExpectedBoot -and $bootNow -eq $script:ExpectedBoot) {
            if ($newGeneration -and ($token -ne $s['TOKEN'] -or $start -ne [int64]$s['START'])) { Fail 'session generation changed during startup' }
            $token = $s['TOKEN']; $start = [int64]$s['START']; $max = [int64]$s['MAX']
            $newGeneration = $true
            $script:SessionToken = $token
        }
        $line = "t=$([math]::Round(((Get-Date) - $accepted).TotalSeconds, 1)) phase=$phase state=$state token=$token uptime=$uptime start=$start max=$max stopped=$($s['STOPPED']) ready=$($s['READY']) receipt=$($s['RECEIPT']) reason=$($s['REASON']) kms=$($s['KMS']) xexit=$($s['XEXIT']) panic=$($s['PANIC']) thermal=$($s['THERMAL']) request=$($s['REQUEST'])"
        if ($line -ne $last) { Add-Content -LiteralPath $log -Value $line; $last = $line }
        if ($newGeneration -and $s['THERMAL'] -and $s['TTOKEN'] -eq $token -and $s['TBOOT'] -eq $script:ExpectedBoot) {
            $phase = 'THERMAL_FAULT'; $phases += $phase
            $early = if (-not $s['XNUHOST'] -and $s['READY'] -ne 'yes') { 'THERMAL_ABORT_BEFORE_GUEST_START' } else { 'THERMAL_ABORT' }
            break
        }
        if ($newGeneration) {
            $returnReason = Get-StartupReturnReason $s $token $start $script:ExpectedBoot
            if ($returnReason) {
                if ($s['XNUHOST'] -match '^[1-9][0-9]*$' -or $s['READY'] -eq 'yes') { $script:GuestStarted = $true }
                $phase = if ($state -eq 'returned' -and $s['RESULT'] -and $s['OUTCOME']) { 'RETURNED' } else { 'RETURN_REQUESTED' }
                $phases += $phase
                $early = $returnReason
                break
            }
        }
        if ($newGeneration -and $s['REQUEST'] -match '^(thermal|deadline):') {
            $phase = 'RETURN_REQUESTED'; $phases += $phase
            $early = if ($s['REQUEST'] -match '^thermal:' -and -not $s['XNUHOST'] -and $s['READY'] -ne 'yes') { 'THERMAL_ABORT_BEFORE_GUEST_START' } else { 'EARLY_RETURN' }
            break
        }
        if ($state -eq 'failed' -and $newGeneration) { $phase = 'STARTUP_REFUSED'; $phases += $phase; $early = 'STARTUP_REFUSED'; break }
        if ($newGeneration -and $token -and $start -gt 0 -and $max -gt 0 -and $uptime -ge ($start + $max)) {
            $phase = 'DEADLINE_EXPIRED'; $phases += $phase; $early = 'DEADLINE_EXPIRED'; break
        }
        if ($newGeneration -and $token -and $start -gt 0 -and $max -gt 0 -and $phase -eq 'SWITCH_ACCEPTED') {
            $phase = 'SESSION_ARMED'; $phases += $phase
        }
        if ($newGeneration -and $s['STOPPED'] -eq 'yes' -and $phase -in @('SWITCH_ACCEPTED', 'SESSION_ARMED')) {
            $phase = 'FRAMEWORK_STOPPED'; $phases += $phase
        }
        if ($newGeneration -and $s['XNUHOST'] -and $phase -in @('SWITCH_ACCEPTED', 'SESSION_ARMED', 'FRAMEWORK_STOPPED')) {
            $phase = 'GUEST_STARTED'; $phases += $phase; $script:GuestStarted = $true
        }
        if ($newGeneration -and ($s['READY'] -eq 'yes' -or [int]$s['LOGREADY'] -gt 0) -and $phase -in @('GUEST_STARTED', 'FRAMEWORK_STOPPED', 'SESSION_ARMED', 'SWITCH_ACCEPTED')) {
            $phase = 'GUEST_READY'; $phases += $phase
        }
        if ($newGeneration -and $state -eq 'running' -and $phase -eq 'GUEST_READY' -and [int]$s['KMS'] -gt 0) {
            $phase = 'DISPLAY_PRESENTING'; $phases += $phase
            break
        }
        Start-Sleep -Seconds 1
    }
    if ($phase -ne 'DISPLAY_PRESENTING' -and -not $early) { $early = if ($newGeneration) { 'STARTUP_TIMEOUT' } else { 'STALE_GENERATION_NOT_ACCEPTED' } }
    if ($early) { $script:AttemptClassification = $early }
    $now = 0
    try { $now = [int64]((Invoke-Root 'cut -d" " -f1 /proc/uptime').Trim().Split('.')[0]) } catch { }
    $remaining = if ($start -gt 0 -and $max -gt 0 -and $now -gt 0) { ($start + $max) - $now } else { -1 }
    $insufficient = ($phase -eq 'DISPLAY_PRESENTING' -and ($remaining -lt ($Warmup + $Measure + 2)))
    $phases += if ($phase -eq 'DISPLAY_PRESENTING') { 'MEASURING' } else { 'ABORTED' }
    if ($phase -in @('GUEST_STARTED', 'GUEST_READY', 'DISPLAY_PRESENTING')) { $script:GuestStarted = $true }
    $text = ($phases -join "`n") + "`n" + "early=$early token=$token remaining_s=$remaining warmup=$Warmup measure=$Measure insufficient=$insufficient`n"
    Add-Content -LiteralPath $log -Value $text
    [pscustomobject]@{ Phase = $phase; Phases = $phases; Early = $early; Token = $token; Start = $start; Max = $max; Remaining = $remaining; Insufficient = $insufficient }
}

# ---------------------------------------------------------------------------------------------------------
if ($SelfTest) {
    $dir = Join-Path ([IO.Path]::GetTempPath()) ("oneios-selftest-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $log = Join-Path $dir 'xnuhost.log'
    @(
        'display: 10 s: KMS 600 queued, 600 committed, 600 completed, 2 replaced before completion, 0 stale, 0 duplicate events, 0 failed fences, 0 copies waited for a buffer, 0 late (> 50 ms), 0 flipped later over 10.0 s; by atomic; interval p50/p95/p99 8.3/8.5/8.9 ms',
        'frame: 10 s: 300 guest frames (30.0/s), 280 of them under 0.5 s apart; ms p50/p95/max: interval 8.4/9.0/12.0',
        'display: 10 s: KMS 600 queued, 600 committed, 600 completed, 0 replaced before completion, 0 stale, 0 duplicate events, 0 failed fences, 0 copies waited for a buffer, 0 late (> 50 ms), 0 flipped later over 10.0 s; by atomic; interval p50/p95/p99 8.3/8.5/8.9 ms',
        'frame: 10 s: 300 guest frames (30.0/s), 280 of them under 0.5 s apart; ms p50/p95/max: interval 8.4/9.0/12.0'
    ) | Set-Content -LiteralPath $log
    $m = Measure-Log $log
    if ($m.Windows -ne 2 -or $m.Completed -ne 1200 -or [math]::Abs($m.CompletedFps - 60) -gt 0.01 -or
        $m.Replaced -ne 2 -or $m.GuestFrames -ne 600 -or [math]::Abs($m.GuestFps - 30) -gt 0.01 -or
        $m.CompletionP99Ms -lt 8.8) {
        Fail "self-test: measure $($m | ConvertTo-Json -Compress)"
    }
    $mi = Measure-Log $log 0 4 20
    if ($mi.Windows -ne 1 -or $mi.Completed -ne 600 -or $mi.Sufficient -or $mi.Coverage -ne 0.5 -or $mi.GuestFrames -ne 300 -or $mi.GuestFps -ne 30) {
        Fail "self-test: marked interval did not select exactly the post-marker window: $($mi | ConvertTo-Json -Compress)"
    }
    # Physical regression: intervening unrelated rows must not cause the
    # first KMS window to count, and rows after the end marker are excluded.
    $kmsLine = 'display: 10 s: KMS 600 queued, 600 committed, 600 completed, 0 replaced before completion, 0 stale, 0 duplicate events, 0 failed fences, 0 copies waited for a buffer, 0 late (> 50 ms), 0 flipped later over 10.0 s; by atomic; interval p50/p95/p99 16.7/17.0/18.0 ms'
    @('pre', 'unrelated', $kmsLine, 'frame: 10 s: 300 guest frames (30.0/s)', $kmsLine, 'frame: 10 s: 300 guest frames (30.0/s)', $kmsLine, $kmsLine) | Set-Content -LiteralPath $log
    $bounded = Measure-Log $log 1 6 20
    if ($bounded.Windows -ne 1 -or $bounded.Completed -ne 600 -or $bounded.CompletedFps -ne 60 -or $bounded.Sufficient -or $bounded.GuestFrames -ne 300) { Fail 'self-test: marker selected a boundary or post-window row' }
    $excess = Measure-Log $log 1 8 20
    if ($excess.BoundsValid -or $excess.Sufficient -or $null -ne $excess.CompletedFps) { Fail 'self-test: over-duration telemetry accepted' }
    $empty = Measure-Log $log 1 1 20
    if ($empty.Sufficient -or $empty.Seconds -ne 0 -or $null -ne $empty.CompletedFps) { Fail 'self-test: no telemetry treated as zero FPS' }
    Set-Content -LiteralPath $log -Value 'display: 10 s: KMS 600 queued, 600 committed, 0 completed, 0 replaced before completion, 0 stale, 0 duplicate events, 5 failed fences, 0 copies waited for a buffer, 0 late (> 50 ms), 0 flipped later over 10.0 s; by atomic'
    $z = Measure-Log $log
    if ($z.Completed -ne 0 -or $z.CompletedFps -ne 0 -or $z.Queued -ne 600 -or $z.FailedFences -ne 5) {
        Fail "self-test: queued/failed frames became completed frames: $($z | ConvertTo-Json -Compress)"
    }
    if ((Get-RecoveryClassification $true $true $true 'inplace' '11111111' '11111111') -ne 'PHYSICAL_INPLACE_RETURN_PASS') { Fail 'self-test: valid in-place recovery not classified' }
    if ((Get-RecoveryClassification $true $true $true 'inplace' '22222222' '11111111') -ne 'RECOVERY_NOT_VERIFIED') { Fail 'self-test: in-place recovery with a changed boot accepted' }
    if ((Get-RecoveryClassification $true $true $true 'failsafe' '22222222' '11111111') -ne 'PHYSICAL_REBOOT_RETURN_PASS') { Fail 'self-test: valid reboot recovery not classified' }
    if ((Get-RecoveryClassification $true $true $true 'failsafe' '11111111' '11111111') -ne 'RECOVERY_NOT_VERIFIED') { Fail 'self-test: reboot recovery with the same boot accepted' }
    if ((Get-RecoveryClassification $false $true $true 'inplace' '11111111' '11111111') -ne 'RECOVERY_NOT_VERIFIED') { Fail 'self-test: unverified recovery accepted' }
    if ((Get-RecoveryClassification $true $false $true 'inplace' '11111111' '11111111') -ne 'RECOVERY_NOT_VERIFIED') { Fail 'self-test: recovery before guest start accepted' }
    $receipt = "boot=11111111-2222-3333-4444-555555555555`ntoken=123.456`nstart=100`nmax=180`nend=160`nreason=deadline-75`nwatcher_pid=42`nwatcher_birth=7`nxnuhost_pid=unknown`nxnuhost_birth=unknown`nresult=inplace`noutcome=inplace 160 11111111"
    if (Test-ReceiptText $receipt '11111111-2222-3333-4444-555555555555' '123.456' 180) { Fail 'self-test: valid receipt refused' }
    if (-not (Test-ReceiptText $receipt 'other' '123.456' 180)) { Fail 'self-test: foreign receipt accepted' }
    if (-not (Test-ReceiptText ($receipt -replace 'result=inplace','result=guess') '11111111-2222-3333-4444-555555555555' '123.456' 180)) {
        Fail 'self-test: unknown receipt result accepted'
    }
    if (-not (Test-ReceiptText ($receipt -replace 'outcome=inplace 160 11111111','outcome=failsafe 160') '11111111-2222-3333-4444-555555555555' '123.456' 180)) {
        Fail 'self-test: mismatched result/outcome accepted'
    }
    if (-not (Test-ReceiptText ($receipt -replace 'watcher_birth=7','watcher_birth=unknown') '11111111-2222-3333-4444-555555555555' '123.456' 180)) {
        Fail 'self-test: invalid watcher identity accepted'
    }
    if ((ConvertTo-WslPath 'C:\Users\x\bundle') -ne '/mnt/c/Users/x/bundle') { Fail 'self-test: drive path' }
    if ((ConvertTo-WslPath '\\wsl.localhost\archlinux\home\pwcca\x') -ne '/home/pwcca/x') { Fail 'self-test: UNC path' }
    $pwsh = (Get-Process -Id $PID).Path
    $exitTest = Invoke-Bounded $pwsh @('-NoProfile', '-Command', 'exit 7') 20
    if ($exitTest.Code -ne 7) { Fail "self-test: exit code was not propagated: $($exitTest.Code)" }
    $slow = Invoke-Bounded $pwsh @('-NoProfile', '-Command', 'Start-Sleep -Seconds 5') 1
    if ($slow.Code -ne 124) { Fail "self-test: timeout was not reported: $($slow.Code)" }
    Remove-Item -LiteralPath $dir -Recurse -Force
    Say 'self-test: measure, paths, exit codes and timeouts pass'
    exit 0
}

if ($BundleSelfTest) {
    if (-not $Bundle) { Fail '-BundleSelfTest needs -Bundle' }
    $b = Assert-Bundle
    Say "bundle self-test: $($b.Entries) manifest entries; metadata $([IO.Path]::GetFileName($b.RuntimeJson))"
    exit 0
}

if (-not $Bundle -or -not $Serial) { Fail '-Bundle and -Serial are required (or use -SelfTest)' }
if ($MissingAhb1ReceiptSha256 -and (-not $Resume -or $RollbackOnly -or $Retry -or $RetryPreflight -or $AlignRuntimeAddon -or $MissingAhb1ReceiptSha256 -notmatch '^[0-9a-fA-F]{64}$')) {
    Fail '-MissingAhb1ReceiptSha256 requires ordinary -Resume and an exact 64-character SHA-256'
}
if ($AlignRuntimeAddon -and (-not $Resume -or -not $Execute -or $RollbackOnly -or $Retry -or $RetryPreflight -or $AdbPath)) {
    Fail '-AlignRuntimeAddon requires -Resume -Execute with the real ADB transport, and performs no switch'
}

if ($AdbPath) {
    $script:Adb = $AdbPath
    $script:AdbPrefixArgs = if ($AdbPrefix) { @($AdbPrefix -split '\s+') } else { @() }
    $script:WslAdb = '/bin/true'
} else {
    $script:Adb = Resolve-Adb
    $script:WslAdb = ConvertTo-WslPath $script:Adb
}
if ($WslTool) { $script:WslTool = $WslTool } else { $script:WslTool = (ConvertTo-WslPath (Join-Path $Bundle 'bin/oneios-tool-linux-x86_64')) }
$script:WslTransport = ConvertTo-WslPath (Join-Path $Bundle 'bin/adb-transport.sh')
$tmpWin = Join-Path $env:TEMP 'oneios-adb-transport'
New-Item -ItemType Directory -Force -Path $tmpWin | Out-Null
$script:WslTmp = ConvertTo-WslPath $tmpWin
$stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
if (-not $EvidenceDir) { $EvidenceDir = Join-Path $Bundle "evidence/$stamp" }
$script:Evidence = $EvidenceDir
New-Item -ItemType Directory -Force -Path $script:Evidence | Out-Null

$b = Assert-Bundle
$script:RuntimeManifest = $b.Manifest
$device = Assert-Device
$script:ExpectedBoot = $device.BootId
$script:SessionToken = ''
Save-Evidence 'device.txt' (($device | Format-List | Out-String)) | Out-Null
Save-Evidence 'bundle.txt' (($b | Format-List | Out-String)) | Out-Null
& wsl.exe -d $WslDistro -- bash -c "chmod +x '$script:WslTool' '$script:WslTransport'" 2>&1 | Out-Null

$status = Invoke-OneiosTool @('phone', 'status') -AllowFail
Save-Evidence 'status-before.txt' $status.Text | Out-Null
$prev = Invoke-OneiosTool @('phone', 'conf', 'show') -AllowFail
Save-Evidence 'conf-before.txt' $prev.Text | Out-Null
if ($prev.Code -eq 0 -and $prev.Text.Trim()) { Set-Content -LiteralPath (Join-Path $script:Evidence 'conf-before.conf') -Value $prev.Text -Encoding utf8 }

if ($RetryPreflight -or $Retry) {
    $rp = Get-RetryPreflight
    if ($RetryPreflight) {
        if ($rp.CleanupRequired) { exit 2 }
        Say 'retry-preflight: READY for another transactional migration'
        exit 0
    }
    if ($rp.CleanupRequired) { Fail 'retry refused: remove only the named redundant failed copy after operator approval, then repeat' }
    $Execute = $true
    Say 'retry: preflight passed; starting the transactional retry'
}
if (-not $Execute) {
    if ($Resume) {
        Assert-ResumeStage $MigrationToken
        Say 'RESUME_PREFLIGHT=PASS; no installation or switch was requested'
    }
    Say 'dry run: bundle verified, device identity checked, nothing changed.'
    Say 'the AHB1 inventory, admission, staging and switch run only with -Execute.'
    Say "evidence: $script:Evidence"
    exit 0
}

$script:SwitchAttempted = $false
$script:SwitchSucceeded = $false
$script:KernelUpdated = $false
$script:AddonUpdated = $false
$script:AddonBackup = ''
$script:Migrated = $false
$script:MigrationToken = if ($Resume) { $MigrationToken } else { '' }
$script:ConfigPushed = $false
$script:QualificationFailure = ''
$script:DisplayDrm = $false
$script:AttemptClassification = ''
$script:RecoveryClassification = ''
$script:RecoveryVerified = $false
$script:GuestStarted = $false
try {
    if ($RollbackOnly) {
        $list = Invoke-Adb @('shell', 'ls', '-d', '/data/local/tmp/oneios.migration.*') -AllowFail
        $dirs = @(($list.Text -split "`n") | Where-Object { $_ -match '^/data/local/tmp/oneios\.migration\.[A-Za-z0-9._-]+$' } | ForEach-Object { $_.Trim() })
        if ($MigrationToken) {
            if ($MigrationToken -notmatch '^[A-Za-z0-9._-]+$') { Fail "MigrationToken is not a safe token: '$MigrationToken'" }
            $wanted = "/data/local/tmp/oneios.migration.$MigrationToken"
            if ($dirs -notcontains $wanted) { Fail "the explicit migration journal $wanted is not on the phone" }
            $dirs = @($wanted)
        }
        $journals = @()
        foreach ($d in $dirs) {
            $j = ''
            try { $j = Invoke-Root "cat $d/journal" } catch { continue }
            $kv = @{}
            foreach ($line in ($j -split "`n")) { if ($line -match '^([a-z0-9_]+)=(.*)$') { $kv[$Matches[1]] = $Matches[2] } }
            if ($kv['stage'] -eq $Stage -and $kv['ahb1'] -eq '/data/adb/oneios-m3q-framework' -and $kv['token']) {
                $journals += [pscustomobject]@{ Dir = $d; Token = $kv['token']; Journal = $kv }
            }
        }
        if ($journals.Count -gt 1) {
            Fail "multiple migration journals match this stage ($(($journals | ForEach-Object { $_.Token }) -join ', ')); pass -MigrationToken"
        }
        $active = Test-ActiveSession
        if ($active) {
            $sessionTok = ''
            try { $sessionTok = (Invoke-Root "cat $Stage/control/keys/session").Trim() } catch { }
            if (-not $sessionTok) { Fail 'the active session has no token; leaving the stage in place' }
            try {
                $null = Invoke-ReturnAndVerify -TimeoutSeconds $DeadlineSeconds -ExpectedBoot $script:ExpectedBoot -ExpectedToken $sessionTok
            }
            catch { Fail "rollback aborted: the active session did not verify its return: $_" }
        }
        Assert-AndroidHealthy
        if ($journals.Count -eq 1) {
            $script:MigrationToken = $journals[0].Token
            $script:MigrationDir = "/data/local/tmp/oneios-migration.$($script:MigrationToken)"
            $local = Join-Path $Bundle 'migrate-ahb1.sh'
            $want = (Get-FileHash -LiteralPath $local -Algorithm SHA256).Hash.ToLowerInvariant()
            $got = (Invoke-Root "sha256sum $script:MigrationDir/migrate-ahb1.sh | cut -d' ' -f1").Trim().ToLowerInvariant()
            if ($want -ne $got) { Fail "the rollback helper is not the bundle's ($got vs $want)" }
            Save-Evidence 'migration-journal.txt' (($journals[0].Journal.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join "`n") | Out-Null
            $null = Invoke-Migration rollback $script:MigrationToken
            Say 'full rollback: the previous stage is back; the migrated stage is preserved beside it'
        }
        else {
            Say 'no matching migration journal on the device: no stage was moved'
        }
        Show-Summary 'rollback complete'
        if ($script:ReturnFailed) { exit 1 }
        exit 0
    }
    else {
        if ($Resume) {
            if ($AlignRuntimeAddon) {
                if (-not (Get-PackagedRuntimeAddon)) { Fail 'alignment requires a repacked upstream runtime bundle' }
                Assert-ResumeStage $MigrationToken -LegacyAddon
                # The current observed sidecar is preserved byte for byte.
                $before = (Invoke-Root "sha256sum $Stage/image/kernel.kc.trustcache | cut -d' ' -f1").Trim()
                if ($before -notmatch '^[0-9a-f]{64}$') { Fail 'cannot identify the existing trustcache' }
                $runtimeDir = ConvertTo-WslPath (Join-Path (Split-Path -Parent $Bundle) 'runtime')
                $manifestLocal = Join-Path (Split-Path -Parent $Bundle) 'runtime/runtime.json'
                if ((Get-FileHash -LiteralPath $manifestLocal).Hash -ne (Get-FileHash -LiteralPath $b.RuntimeJson).Hash) {
                    Fail 'alignment: prepared runtime directory does not match the package manifest'
                }
                # Verify all prepared files before invoking the normal upstream
                # stage runtime API. No runtime-asis and no image/Data copy.
                $total = 0L
                foreach ($f in $b.Manifest.files) {
                    $fp = Join-Path (Split-Path -Parent $Bundle) "runtime/$($f.path)"
                    if ((Get-FileHash -LiteralPath $fp).Hash.ToLowerInvariant() -ne $f.sha256 -or (Get-Item -LiteralPath $fp).Length -ne [int64]$f.size) {
                        Fail "alignment: prepared runtime file differs: $($f.path)"
                    }
                    $total += [int64]$f.size
                }
                $free = (Invoke-Root "df -Pk $Stage | tail -n 1 | awk '{print `$4}'").Trim()
                if ($free -notmatch '^[0-9]+$' -or [int64]$free -lt ([math]::Ceiling(3 * $total / 1024) + 262144)) {
                    Fail "alignment: insufficient space for upstream runtime staging (free $free KiB, runtime $total bytes)"
                }
                $st = Invoke-OneiosTool @('phone','stage','runtime',$runtimeDir) -TimeoutSeconds 600
                Save-Evidence 'runtime-addon-stage.txt' $st.Text | Out-Null
                if ($st.Text -notmatch '@@OK finish runtime') { Fail 'runtime stage did not publish its finish receipt' }
                Enable-RuntimeAddon
                $after = (Invoke-Root "sha256sum $Stage/image/kernel.kc.trustcache | cut -d' ' -f1").Trim()
                if ($after -ne $before) { Fail 'alignment: kernel trustcache changed unexpectedly' }
                Assert-ResumeStage $MigrationToken
                Save-Evidence 'runtime-addon-alignment.txt' "RUNTIME_ADDON_ALIGNMENT=PASS`nTRUSTCACHE_UNCHANGED=$after`nMIGRATION=NONE`nDATA_REARM=NONE`nSWITCH=NONE" | Out-Null
                Say 'RUNTIME_ADDON_ALIGNMENT=PASS; no switch was requested'
                exit 0
            }
            Assert-ResumeStage $MigrationToken
            $script:MigrationToken = $MigrationToken
            Install-SessionScripts
            $shown = Invoke-OneiosTool @('phone', 'conf', 'show')
            Save-Evidence 'conf-effective.txt' $shown.Text | Out-Null
            foreach ($want in 'session-mode=takeover', 'display=drm', 'hz=60') {
                if (-not $shown.Text.Contains($want)) { Fail "resume: the existing effective session config does not contain $want" }
            }
            Say 'resume: corrected session scripts installed; migration, image copy, add-on and kernel were not run'
        }
        else {
        Say 'unpacking the runtime in WSL'
        $runtimeDir = "$WslRepo/out/sm8850-qual/runtime"
        $tarWsl = ConvertTo-WslPath $b.Tar
        $r = Invoke-Bounded 'wsl.exe' @('-d', $WslDistro, '--', 'bash', '-c', "rm -rf '$runtimeDir' && mkdir -p '$runtimeDir' && zstd -dc '$tarWsl' | tar -xf - -C '$runtimeDir'") 600
        if ($r.Code -ne 0) { Fail "unpacking the runtime failed: $($r.Text)" }

        $token = "$stamp-$(Get-Random -Maximum 65535)"
        $script:MigrationToken = $token
        Say "migration: trusted helper, read-only inventory of the AHB1 stage (token $token)"
        $null = Install-MigrationScript $token
        $null = Invoke-Migration inventory $token
        $null = Invoke-Migration apply $token
        $script:Migrated = $true
        Say 'migration: the upstream stage is published; the previous stage and AHB1 are preserved'

        Say 'staging the runtime'
        Install-SessionScripts
        $st = Invoke-OneiosTool @('phone', 'stage', 'runtime', $runtimeDir)
        Save-Evidence 'stage.txt' $st.Text | Out-Null
        if ($st.Text -notmatch '@@OK') { Fail "staging the runtime did not finish: $($st.Text)" }

        Install-GpuAddon $runtimeDir
        Update-KernelIfNeeded

        Say 'pushing the qualification session config and the 180 s cap'
        $script:ConfigPushed = $true
        $conf = Invoke-OneiosTool @('phone', 'conf', 'push', (ConvertTo-WslPath (Join-Path $Bundle 'session.conf')))
        Save-Evidence 'conf-push.txt' $conf.Text | Out-Null
        $maxLocal = Join-Path $Bundle 'session.max'
        $maxRemote = "/data/local/tmp/oneios-session.max.$token"
        (Invoke-Adb @('push', $maxLocal, $maxRemote) -TimeoutSeconds 60).Text | Out-Null
        $mx = Invoke-Root "mkdir -p $Stage/config && cp $maxRemote $Stage/config/session.max && chmod 0600 $Stage/config/session.max && chown 0:0 $Stage/config/session.max && rm -f $maxRemote && echo MAX_OK"
        Save-Evidence 'session-max.txt' $mx | Out-Null
        if ($mx -notmatch 'MAX_OK') { Fail "session.max was not staged: $mx" }
        $shown = Invoke-OneiosTool @('phone', 'conf', 'show')
        Save-Evidence 'conf-effective.txt' $shown.Text | Out-Null
        foreach ($want in 'session-mode=takeover', 'display=drm', 'hz=60') {
            if (-not $shown.Text.Contains($want)) { Fail "the effective session config does not contain $want" }
        }
        }

        $check = Invoke-OneiosTool @('phone', 'image-check')
        Save-Evidence 'image-check.txt' $check.Text | Out-Null

        $code = Get-AppVersionCode
        Say "switching (deadline $DeadlineSeconds s, warmup $WarmupSeconds s, measure $MeasureSeconds s)"
        $previous = Get-SessionSnapshot
        $previousToken = [string]$previous['TOKEN']
        $previousStart = if ($previous['START'] -match '^[0-9]+$') { [int64]$previous['START'] } else { 0 }
        $script:SwitchAttempted = $true
        $sw = Invoke-OneiosTool @('phone', 'switch', '--version-code', "$code")
        Save-Evidence 'switch.txt' $sw.Text | Out-Null
        if ($sw.Text -notmatch '@@OK') { Fail "the switch did not report @@OK: $($sw.Text)" }
        $script:SwitchSucceeded = $true
        $script:DisplayDrm = $shown.Text -match 'display=drm'
        $life = Wait-SessionStartup -Warmup $WarmupSeconds -Measure $MeasureSeconds -DisplayDrm $script:DisplayDrm -PreviousToken $previousToken -PreviousStart $previousStart
        $script:SessionToken = $life.Token
        if ($script:SessionToken -notmatch '^[A-Za-z0-9._:-]+$') { $script:QualificationFailure = 'SESSION_IDENTITY_MISSING'; Fail "no durable session identity was recorded (phase $($life.Phase), early $($life.Early))" }
        Save-Evidence 'session-token.txt' $script:SessionToken | Out-Null
        if ($life.Phase -ne 'DISPLAY_PRESENTING') {
            $script:QualificationFailure = if ($life.Early) { $life.Early } else { 'STARTUP_NOT_PRESENTING' }
            Fail "session startup did not reach confirmed presentation (phase $($life.Phase), early $($life.Early), remaining $($life.Remaining)s); no warmup or measurement was started"
        }
        if ($life.Insufficient) {
            $script:QualificationFailure = 'INSUFFICIENT_QUALIFICATION_TIME'
            Fail "insufficient qualification time: $($life.Remaining)s remain, warmup+measurement need $($WarmupSeconds + $MeasureSeconds + 2)s; the deadline is not extended"
        }
        Say "lifecycle: $($life.Phases -join ' -> '); token $($life.Token); remaining $($life.Remaining)s"

        if ($Swipes) { Start-Swipes }
        $workload = if ($Swipes) { 'automated evdev swipes (unqualified touch injection)' } else { 'operator interaction: repeated scrolling and gestures during the marked window' }
        Set-Content -LiteralPath (Join-Path $script:Evidence 'workload.txt') -Value "mode=$workload`nwarmup=$WarmupSeconds`nmeasure=$MeasureSeconds`nstart=$(Get-Date -Format o)" -Encoding utf8
        Say "WARMUP: $WarmupSeconds s; iOS startup and cache initialization are excluded from the measurement"
        Start-Sleep -Seconds $WarmupSeconds
        $cpu = Invoke-OneiosTool @('phone', 'cpu', '--trace', '5', '--out', (ConvertTo-WslPath (Join-Path $script:Evidence 'cpu.txt'))) -AllowFail
        Save-Evidence 'cpu-tool.txt' $cpu.Text | Out-Null
        $begin = Get-MeasurementMark
        $begin | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $script:Evidence 'log-marker-start.json') -Encoding utf8
        $startLines = $begin.Lines
        Say "MEASUREMENT WINDOW START ($(Get-Date -Format o)): $MeasureSeconds s of $workload (log line $startLines)"
        Start-Sleep -Seconds $MeasureSeconds
        $finish = Get-MeasurementMark
        Say "MEASUREMENT WINDOW END ($(Get-Date -Format o))"
        if ($finish.Inode -ne $begin.Inode -or $finish.Lines -lt $begin.Lines -or $finish.Uptime -le $begin.Uptime) {
            Fail 'measurement log changed identity or went backwards'
        }
        $finish | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $script:Evidence 'log-marker-end.json') -Encoding utf8
        Add-Content -LiteralPath (Join-Path $script:Evidence 'workload.txt') -Value "end=$(Get-Date -Format o)"
        $logPath = Join-Path $script:Evidence 'xnuhost.log'
        $log = Invoke-OneiosTool @('phone', 'log', '--save', (ConvertTo-WslPath $logPath))
        Save-Evidence 'log-save.txt' $log.Text | Out-Null
        if ($Swipes) { Stop-Swipes }

        # phone sums intentionally refuses an active session. Do not spend
        # the bounded interactive session on an unavailable operation.
        $afterCopy = Get-MeasurementMark
        if ($afterCopy.Inode -ne $finish.Inode -or $afterCopy.Lines -lt $finish.Lines) { Fail 'measurement log was replaced or truncated during collection' }
        $endLines = $finish.Lines
        $m = Measure-Log $logPath $startLines $endLines ($finish.Uptime - $begin.Uptime)
        $bootNow = 'unknown'; $sessionToken = 'unknown'
        try { $bootNow = (Invoke-Root 'cat /proc/sys/kernel/random/boot_id').Trim() } catch { }
        try { $sessionToken = (Invoke-Root "sed -n 's/^token=//p' $Stage/control/deadline | head -n 1").Trim() } catch { }
        if (-not $sessionToken) { $sessionToken = 'unknown' }
        $m | Add-Member -NotePropertyName BootId -NotePropertyValue $bootNow
        $m | Add-Member -NotePropertyName BootMatched -NotePropertyValue ($bootNow -eq $device.BootId)
        $m | Add-Member -NotePropertyName SessionToken -NotePropertyValue $sessionToken
        $m | Add-Member -NotePropertyName SampledUtc -NotePropertyValue (Get-Date).ToUniversalTime().ToString('o')
        $m | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $script:Evidence 'measure.json') -Encoding utf8
        if (-not $m.BootMatched) { Fail "measure: boot id '$($m.BootId)' does not match the pre-session boot '$($device.BootId)'; the measurement is not bound to this session" }
        if ($sessionToken -ne $script:SessionToken) { Fail "measure: the deadline token '$sessionToken' does not match the session token '$($script:SessionToken)'" }
        Say ("measure: {0} queued, {1} committed, {2} completed over {3} s = {4} completed FPS; replaced {5}, stale {6}, duplicate {7}, failed fences {8}; last-window interval p50/p95/p99 {9}/{10}/{11} ms; guest {12} frames = {13} FPS" -f `
                $m.Queued, $m.Committed, $m.Completed, $m.Seconds, $m.CompletedFps, $m.Replaced, $m.StaleEvents, $m.DuplicateEvents, $m.FailedFences,
                $m.CompletionP50Ms, $m.CompletionP95Ms, $m.CompletionP99Ms, $m.GuestFrames, $m.GuestFps)
        if (-not $m.Sufficient) {
            Say ("measure: {0}/{1} expected windows, {2}/{3} s coverage={4}, bounds_valid={5}; not sustained evidence" -f $m.Windows, $m.ExpectedWindows, $m.Seconds, $m.WallSeconds, $m.Coverage, $m.BoundsValid)
        }
        elseif ($m.CompletedFps -lt 58) {
            Say 'measure: below the 58-60 target; this is a result, not a reason to extend the session'
        }
    }
}
finally {
    if ($Execute -and $script:SwitchAttempted) {
        if ($Swipes) { Stop-Swipes }
        try {
            $retArgs = @{ TimeoutSeconds = $DeadlineSeconds }
            if ($script:SessionToken) { $retArgs['ExpectedBoot'] = $script:ExpectedBoot; $retArgs['ExpectedToken'] = $script:SessionToken }
            $null = Invoke-ReturnAndVerify @retArgs
        } catch { $script:ReturnFailed = $true; Say "return failed: $_" }
    }
    if ($Execute -and -not $RollbackOnly -and $script:SwitchAttempted -and -not $script:SwitchSucceeded -and -not $script:ReturnFailed -and $script:Migrated) {
        Say 'the switch did not finish: rolling the migration back after the return (the migrated stage is preserved)'
        try { $null = Invoke-Migration rollback $script:MigrationToken; $script:Migrated = $false }
        catch { Say "migration rollback failed: $_" }
    }
    if ($Execute -and -not $RollbackOnly -and -not $script:SwitchAttempted -and $script:KernelUpdated) {
        Say 'the session did not start: restoring the kernel set the update set aside'
        try {
            $r = Invoke-Root "cd $Stage && sh bin/oneios_root.sh restore kernel"
            Save-Evidence 'kernel-restore.txt' $r | Out-Null
        }
        catch { Say "kernel restore failed: $_" }
    }
    if ($Execute -and -not $RollbackOnly -and -not $script:SwitchAttempted -and $script:AddonUpdated) {
        Say 'the session did not start: restoring the pre-change GPU add-on state'
        try { Restore-GpuAddon } catch { Say "add-on restore failed: $_" }
    }
    if ($Execute -and -not $RollbackOnly -and -not $script:SwitchAttempted -and $script:ConfigPushed) {
        $prevFile = Join-Path $script:Evidence 'conf-before.conf'
        if (Test-Path -LiteralPath $prevFile) {
            Say 'restoring the previous session config'
            $r = Invoke-OneiosTool @('phone', 'conf', 'push', (ConvertTo-WslPath $prevFile)) -AllowFail
            Save-Evidence 'conf-restore.txt' $r.Text | Out-Null
        }
        else {
            $r = Invoke-OneiosTool @('phone', 'conf', 'clear') -AllowFail
            Save-Evidence 'conf-restore.txt' $r.Text | Out-Null
        }
    }
    if ($Execute -and -not $RollbackOnly -and -not $script:SwitchAttempted -and $script:Migrated) {
        Say 'the session did not start: rolling the migration back (the migrated stage is preserved when present)'
        try { $null = Invoke-Migration rollback $script:MigrationToken; $script:Migrated = $false }
        catch { Say "migration rollback failed: $_" }
    }
    if ($Execute -and $script:SwitchAttempted) {
        $receiptText = ''
        try { $receiptText = (Invoke-Root "cat $Stage/control/deadline.receipt 2>/dev/null").Trim() } catch { }
        $result = ''
        if ($receiptText -match '(?m)^result=(inplace|failsafe)$') { $result = $Matches[1] }
        $bootNow = ''
        try { $bootNow = (Invoke-Root 'cat /proc/sys/kernel/random/boot_id').Trim() } catch { }
        $healthFile = Join-Path $script:Evidence 'recovery-health.txt'
        $healthOk = (Test-Path -LiteralPath $healthFile) -and ((Get-Content -LiteralPath $healthFile -Raw) -match 'selinux=Enforcing' -and (Get-Content -LiteralPath $healthFile -Raw) -match 'boot_completed=1' -and (Get-Content -LiteralPath $healthFile -Raw) -match 'guest=none')
        $script:RecoveryClassification = Get-RecoveryClassification $script:RecoveryVerified $script:GuestStarted $healthOk $result $bootNow $script:ExpectedBoot
        $preGuest = if ($script:RecoveryVerified -and -not $script:GuestStarted) { "verified-$result" } else { 'not-applicable' }
        Save-Evidence 'attempt-classification.txt' "attempt=$($script:AttemptClassification)`nrecovery=$($script:RecoveryClassification)`nreceipt_result=$result`nreceipt_verified=$($script:RecoveryVerified)`npreguest_recovery=$preGuest" | Out-Null
    }
    if ($Execute) { Show-Summary 'finished (see evidence and measure.json)' }
}

Say "evidence: $script:Evidence"
Say 'done. Completed KMS frames are software-confirmed presentation completions; a photon-level claim needs a camera capture.'
if ($Execute -and ($script:ReturnFailed -or $script:QualificationFailure)) {
    if ($script:QualificationFailure) { Say "qualification failed: $($script:QualificationFailure)" }
    Say 'recovery did not complete or the session did not qualify; the exit code is nonzero even though evidence was collected'
    exit 1
}
