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
    [string]$WslDistro = 'archlinux',
    [string]$WslRepo = '/home/pwcca/projects/oneios-upstream',
    [string]$WslTool = '',
    [switch]$Execute,
    [switch]$Swipes,
    [switch]$RollbackOnly,
    [switch]$SelfTest,
    [switch]$BundleSelfTest,
    [ValidateRange(60, 180)][int]$DeadlineSeconds = 180,
    [ValidateRange(20, 120)][int]$WarmupSeconds = 45,
    [ValidateRange(20, 120)][int]$MeasureSeconds = 60,
    [string]$EvidenceDir = '',
    [string]$MigrationToken = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$AppPackage = 'com.fahadali.oneos'
$Stage = '/data/local/tmp/oneios'
$script:Adb = $null
$script:WslAdb = $null
$script:WslTransport = $null
$script:WslTmp = $null
$script:WslTool = $null
$script:Evidence = $null
$script:ReturnDone = $false
$script:ReturnFailed = $false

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
    $r = Invoke-Bounded $script:Adb (@('-s', $Serial) + $AdbArgs) $TimeoutSeconds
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
        if ($line -notmatch '^([a-z_]+)=(.*)$') { continue }
        if ($fields.ContainsKey($Matches[1])) { return "the receipt repeats $($Matches[1])" }
        $fields[$Matches[1]] = $Matches[2]
    }
    foreach ($k in 'boot','token','start','max','end','reason','watcher_pid','watcher_birth','xnuhost_pid','xnuhost_birth','result') {
        if (-not $fields.ContainsKey($k)) { return "the receipt lacks $k" }
    }
    if ($fields['boot'] -ne $Boot) { return "the receipt names boot $($fields['boot']), not $Boot" }
    if ($fields['token'] -ne $Token) { return "the receipt names token $($fields['token']), not $Token" }
    if ($fields['result'] -notin @('inplace','failsafe')) { return "the receipt result is '$($fields['result'])'" }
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

function Assert-RecoveryReceipt([string]$Boot, [string]$Token, [int]$MaxSeconds) {
    $text = ''
    try { $text = Invoke-Root "cat $Stage/control/deadline.receipt" } catch { Fail "the recovery receipt is unreadable: $_" }
    Save-Evidence 'deadline-receipt.txt' $text | Out-Null
    $why = Test-ReceiptText $text $Boot $Token $MaxSeconds
    if ($why) { Fail "the recovery receipt is invalid: $why" }
    Say "return: receipt validated (boot $Boot, token $Token, watcher identity present)"
}

function Invoke-ReturnAndVerify {
    param([int]$TimeoutSeconds = 180, [string]$ExpectedBoot = '', [string]$ExpectedToken = '')
    Say 'return: asking for the in-place return'
    $r = Invoke-OneiosTool @('phone', 'return', '--timeout', "$TimeoutSeconds", '--note', 'sm8850-upstream-qualification') -AllowFail
    Save-Evidence 'return.txt' $r.Text | Out-Null
    if ($r.Code -eq 0) {
        if ($ExpectedToken) { Assert-RecoveryReceipt $ExpectedBoot $ExpectedToken $TimeoutSeconds }
        Say 'return: One UI restored in place'
        return 'in-place'
    }
    Say 'return: the in-place return failed; waiting for the failsafe reboot into One UI'
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 5
        $b = Invoke-Adb @('shell', 'getprop', 'sys.boot_completed') -AllowFail
        if ($b.Code -eq 0 -and $b.Text.Trim() -eq '1') {
            $z = Invoke-Adb @('shell', 'getprop', 'init.svc.zygote') -AllowFail
            $s = Invoke-Adb @('shell', 'pidof', 'system_server') -AllowFail
            if ($z.Code -eq 0 -and $z.Text.Trim() -eq 'running' -and $s.Code -eq 0 -and $s.Text.Trim()) {
                if ($ExpectedToken) { Assert-RecoveryReceipt $ExpectedBoot $ExpectedToken $TimeoutSeconds }
                Say 'return: rebooted into One UI (failsafe), framework and system_server running'
                return 'reboot'
            }
        }
    }
    Fail 'return: neither the in-place return nor the reboot failsafe reached One UI; use Power + Volume Down, then restore the previous config'
}

function Install-SessionScripts {
    $dir = Join-Path $Bundle 'scripts'
    foreach ($f in 'oneios_root.sh', 'oneios_switch.sh', 'oneios_return.sh') {
        if (-not (Test-Path -LiteralPath (Join-Path $dir $f))) { Fail "the bundle has no scripts/$f" }
    }
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
    $inc = "/data/local/tmp/oneios-incoming.$stamp"
    $stageDir = "/data/local/tmp/oneios-incoming-stage.$stamp"
    (Invoke-Adb @('shell', "rm -rf $stageDir && mkdir -m 700 $stageDir")).Text | Out-Null
    foreach ($f in 'oneios_root.sh', 'oneios_switch.sh', 'oneios_return.sh') {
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
    foreach ($f in 'oneios_root.sh', 'oneios_switch.sh', 'oneios_return.sh') {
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
    Say "session scripts: upstream oneios_root.sh / oneios_switch.sh / oneios_return.sh installed (old copies in $Stage/rollback/session-$stamp)"
}

function Install-GpuAddon([string]$RuntimeDir) {
    $addon = "$RuntimeDir/kernel/gpuaddon"
    $hashes = "$addon.cdhashes"
    & wsl.exe -d $WslDistro -- test -f $addon 2>$null
    if ($LASTEXITCODE -ne 0) { Fail 'the runtime package carries no kernel/gpuaddon (the GPU stack is not in this bundle)' }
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
    $state = Invoke-Root "if [ -L $Stage/kb/kernelcache.macho ]; then echo SYMLINK; elif [ -f $Stage/kb/kernelcache.macho ]; then stat -c '%u:%a:%h:%s' $Stage/kb/kernelcache.macho; echo SHA:$(sha256sum $Stage/kb/kernelcache.macho | cut -d' ' -f1); echo REC:$(cat $Stage/kb/kernelcache.sha256 2>/dev/null); fi"
    Save-Evidence 'kernelcache-before.txt' $state | Out-Null
    if ($state -match 'SYMLINK') { Fail "$Stage/kb/kernelcache.macho is a symlink" }
    if ($state -match 'SHA:([0-9a-f]{64})') {
        $phoneSha = $Matches[1]
        if ($phoneSha -ne $sha) { Fail "the phone's kernelcache is $phoneSha, not the bundle's $sha; refusing to replace an unverified input" }
        if ($state -notmatch '^0:600:1:') { Fail "the phone's kernelcache is not root-owned 0600 single-link: $state" }
        if ($state -notmatch "REC:$sha") { Fail "the phone's kernelcache receipt does not match its bytes" }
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
    foreach ($f in 'reviewed.json', 'pairs.json', 'stubs.json', 'lead.json', 'user.json', 'profile.toml') {
        if (-not (Test-Path -LiteralPath (Join-Path $kb $f))) { Fail "the bundle has no kb/$f" }
    }
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
    $kbIn = "$Stage/kb-incoming"
    Invoke-Root "rm -rf $kbIn && mkdir -p $kbIn" | Out-Null
    Get-ChildItem -LiteralPath $kb -File | Where-Object { $_.Name -ne 'kernelcache.macho' -and $_.Name -ne 'kernelcache.sha256' } | ForEach-Object {
        (Invoke-Adb @('push', $_.FullName, "$kbIn/$($_.Name)")).Text | Out-Null
    }
    $kbBackup = "$Stage/rollback/kb-$stamp"
    $stageKb = Invoke-Root "set -e; mkdir -p $kbBackup; for f in $Stage/kb/*.json $Stage/kb/profile.toml; do [ -f `$f ] && cp -p `$f $kbBackup/ || true; done; cp -p $kbIn/* $Stage/kb/; chmod 0600 $Stage/kb/*.json $Stage/kb/profile.toml; chown 0:0 $Stage/kb/*.json $Stage/kb/profile.toml; echo STAGED"
    Save-Evidence 'kb-stage.txt' $stageKb | Out-Null
    if ($stageKb -notmatch 'STAGED') { Fail "staging the prelink inputs failed: $stageKb" }
    Say 'kernel: replacing the image kernel with the bundle''s (upstream finish kernel, old set kept in kernel.prev)'
    Invoke-Root "rm -rf $Stage/kernel-incoming && mkdir -p $Stage/kernel-incoming" | Out-Null
    Get-ChildItem -LiteralPath $k -File | ForEach-Object {
        (Invoke-Adb @('push', $_.FullName, "$Stage/kernel-incoming/$($_.Name)")).Text | Out-Null
    }
    Invoke-Root "rm -rf $Stage/make-kernel/out && mkdir -p $Stage/make-kernel/out && cp -p $Stage/kernel-incoming/* $Stage/make-kernel/out/" | Out-Null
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

function Measure-Log([string]$Path, [int]$StartLine = -1, [int]$EndLine = -1) {
    $all = @(Get-Content -LiteralPath $Path -ErrorAction Stop)
    if ($StartLine -ge 0) {
        if ($EndLine -le $StartLine -or $EndLine -gt $all.Count) { Fail "measurement interval [$StartLine,$EndLine) is outside the log's $($all.Count) lines" }
        $lines = @($all[$StartLine..($EndLine - 1)])
        # The first display/frame line after the marker covers part of the pre-marker time: drop it.
        if ($lines.Count -gt 1) { $lines = @($lines[1..($lines.Count - 1)]) } else { $lines = @() }
    }
    else { $lines = $all }
    $kms = [regex]::Matches(($lines -join "`n"), 'display: 10 s: KMS (\d+) queued, (\d+) committed, (\d+) completed, (\d+) replaced before completion, (\d+) stale, (\d+) duplicate events, (\d+) failed fences,[^\n]*?over ([0-9.]+) s')
    $guest = [regex]::Matches(($lines -join "`n"), 'frame: 10 s: (\d+) guest frames \(([0-9.]+)/s\)')
    $n = if ($StartLine -ge 0) { [math]::Max(1, [math]::Floor($MeasureSeconds / 10) - 1) } else { [math]::Max(1, [math]::Floor($MeasureSeconds / 10)) }
    $k = @($kms)
    $g = @($guest)
    $queued = 0; $committed = 0; $completed = 0; $replaced = 0; $stale = 0; $duplicate = 0; $fenceErrors = 0; $seconds = 0.0
    foreach ($m in $k) {
        $queued += [int]$m.Groups[1].Value
        $committed += [int]$m.Groups[2].Value
        $completed += [int]$m.Groups[3].Value
        $replaced += [int]$m.Groups[4].Value
        $stale += [int]$m.Groups[5].Value
        $duplicate += [int]$m.Groups[6].Value
        $fenceErrors += [int]$m.Groups[7].Value
        $seconds += [double]::Parse($m.Groups[8].Value, [Globalization.CultureInfo]::InvariantCulture)
    }
    $gFrames = 0
    foreach ($m in $g) { $gFrames += [int]$m.Groups[1].Value }
    if ($seconds -le 0) { $seconds = 1 }
    $sufficient = $k.Count -ge [math]::Max(1, [math]::Ceiling($n * 0.8))
    $arr = @($lines)
    $p50 = $null; $p95 = $null; $p99 = $null
    for ($i = $arr.Count - 1; $i -ge 0; $i--) {
        if ($arr[$i] -match 'interval p50/p95/p99 ([0-9.]+)/([0-9.]+)/([0-9.]+) ms') {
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
        Seconds = [math]::Round($seconds, 1)
        Queued = $queued
        Committed = $committed
        Completed = $completed
        Replaced = $replaced
        StaleEvents = $stale
        DuplicateEvents = $duplicate
        FailedFences = $fenceErrors
        CompletedFps = [math]::Round($completed / $seconds, 2)
        QueuedFps = [math]::Round($queued / $seconds, 2)
        CommittedFps = [math]::Round($committed / $seconds, 2)
        CompletionP50Ms = $p50
        CompletionP95Ms = $p95
        CompletionP99Ms = $p99
        GuestFrames = $gFrames
        GuestFps = [math]::Round($gFrames / $seconds, 2)
        LastKms = if ($k.Count) { ($k[-1].Value) } else { '' }
    }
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
    $mi = Measure-Log $log 0 4
    if ($mi.Windows -ne 1 -or $mi.Completed -ne 600) {
        Fail "self-test: marked interval did not select exactly the post-marker window: $($mi | ConvertTo-Json -Compress)"
    }
    Set-Content -LiteralPath $log -Value 'display: 10 s: KMS 600 queued, 600 committed, 0 completed, 0 replaced before completion, 0 stale, 0 duplicate events, 5 failed fences, 0 copies waited for a buffer, 0 late (> 50 ms), 0 flipped later over 10.0 s; by atomic'
    $z = Measure-Log $log
    if ($z.Completed -ne 0 -or $z.CompletedFps -ne 0 -or $z.Queued -ne 600 -or $z.FailedFences -ne 5) {
        Fail "self-test: queued/failed frames became completed frames: $($z | ConvertTo-Json -Compress)"
    }
    $receipt = "boot=11111111-2222-3333-4444-555555555555`ntoken=123.456`nstart=100`nmax=180`nend=160`nreason=deadline-75`nwatcher_pid=42`nwatcher_birth=7`nxnuhost_pid=unknown`nxnuhost_birth=unknown`nresult=inplace"
    if (Test-ReceiptText $receipt '11111111-2222-3333-4444-555555555555' '123.456' 180) { Fail 'self-test: valid receipt refused' }
    if (-not (Test-ReceiptText $receipt 'other' '123.456' 180)) { Fail 'self-test: foreign receipt accepted' }
    if (-not (Test-ReceiptText ($receipt -replace 'result=inplace','result=guess') '11111111-2222-3333-4444-555555555555' '123.456' 180)) {
        Fail 'self-test: unknown receipt result accepted'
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

$script:Adb = Resolve-Adb
if ($WslTool) { $script:WslTool = $WslTool } else { $script:WslTool = (ConvertTo-WslPath (Join-Path $Bundle 'bin/oneios-tool-linux-x86_64')) }
$script:WslAdb = ConvertTo-WslPath $script:Adb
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

if (-not $Execute) {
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
$script:MigrationToken = ''
try {
    if ($RollbackOnly) {
        $list = Invoke-Adb @('shell', 'ls', '-d', '/data/local/tmp/oneios-migration.*') -AllowFail
        $dirs = @(($list.Text -split "`n") | Where-Object { $_ -match '^/data/local/tmp/oneios-migration\.[A-Za-z0-9._-]+$' } | ForEach-Object { $_.Trim() })
        if ($MigrationToken) {
            if ($MigrationToken -notmatch '^[A-Za-z0-9._-]+$') { Fail "MigrationToken is not a safe token: '$MigrationToken'" }
            $wanted = "/data/local/tmp/oneios-migration.$MigrationToken"
            if ($dirs -notcontains $wanted) { Fail "the explicit migration journal $wanted is not on the phone" }
            $dirs = @($wanted)
        }
        $journals = @()
        foreach ($d in $dirs) {
            $j = ''
            try { $j = Invoke-Root "cat $d/journal" } catch { continue }
            $kv = @{}
            foreach ($line in ($j -split "`n")) { if ($line -match '^([a-z_]+)=(.*)$') { $kv[$Matches[1]] = $Matches[2] } }
            if ($kv['stage'] -eq $Stage -and $kv['ahb1'] -eq '/data/adb/oneios-m3q-framework' -and $kv['token']) {
                $journals += [pscustomobject]@{ Dir = $d; Token = $kv['token']; Journal = $kv }
            }
        }
        if ($journals.Count -gt 1) {
            Fail "multiple migration journals match this stage ($(($journals | ForEach-Object { $_.Token }) -join ', ')); pass -MigrationToken"
        }
        if ($journals.Count -eq 1) {
            $script:MigrationDir = $journals[0].Dir
            $script:MigrationToken = $journals[0].Token
            Save-Evidence 'migration-journal.txt' (($journals[0].Journal.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join "`n") | Out-Null
            $sessionTok = ''
            try { $sessionTok = (Invoke-Root "cat $Stage/control/keys/session").Trim() } catch { }
            try {
                if ($sessionTok) { $null = Invoke-ReturnAndVerify -TimeoutSeconds $DeadlineSeconds -ExpectedBoot $script:ExpectedBoot -ExpectedToken $sessionTok }
                else { $null = Invoke-ReturnAndVerify -TimeoutSeconds $DeadlineSeconds }
            } catch { $script:ReturnFailed = $true; Say "return not needed or failed: $_" }
            $null = Invoke-Migration rollback $script:MigrationToken
            Say 'full rollback: the previous stage is back; the migrated stage is preserved beside it'
        }
        else {
            Say 'no matching migration journal on the device: only the return was attempted'
            try { $null = Invoke-ReturnAndVerify -TimeoutSeconds $DeadlineSeconds } catch { $script:ReturnFailed = $true; Say "return not needed or failed: $_" }
        }
        Show-Summary 'rollback complete'
        if ($script:ReturnFailed) { exit 1 }
        exit 0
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

        $check = Invoke-OneiosTool @('phone', 'image-check')
        Save-Evidence 'image-check.txt' $check.Text | Out-Null

        $code = Get-AppVersionCode
        Say "switching (deadline $DeadlineSeconds s, warmup $WarmupSeconds s, measure $MeasureSeconds s)"
        $script:SwitchAttempted = $true
        $sw = Invoke-OneiosTool @('phone', 'switch', '--version-code', "$code")
        Save-Evidence 'switch.txt' $sw.Text | Out-Null
        if ($sw.Text -notmatch '@@OK') { Fail "the switch did not report @@OK: $($sw.Text)" }
        $script:SwitchSucceeded = $true
        $script:SessionToken = (Invoke-Root "cat $Stage/control/keys/session").Trim()
        if ($script:SessionToken -notmatch '^[A-Za-z0-9._:-]+$') { Fail "the session token is missing or malformed: '$($script:SessionToken)'" }
        Save-Evidence 'session-token.txt' $script:SessionToken | Out-Null

        if ($Swipes) { Start-Swipes }
        $workload = if ($Swipes) { 'automated evdev swipes (unqualified touch injection)' } else { 'operator interaction: repeated scrolling and gestures during the marked window' }
        Set-Content -LiteralPath (Join-Path $script:Evidence 'workload.txt') -Value "mode=$workload`nwarmup=$WarmupSeconds`nmeasure=$MeasureSeconds`nstart=$(Get-Date -Format o)" -Encoding utf8
        Say "WARMUP: $WarmupSeconds s; iOS startup and cache initialization are excluded from the measurement"
        Start-Sleep -Seconds $WarmupSeconds
        $cpu = Invoke-OneiosTool @('phone', 'cpu', '--trace', '5', '--out', (ConvertTo-WslPath (Join-Path $script:Evidence 'cpu.txt'))) -AllowFail
        Save-Evidence 'cpu-tool.txt' $cpu.Text | Out-Null
        $preLog = Join-Path $script:Evidence 'xnuhost-pre.log'
        $pre = Invoke-OneiosTool @('phone', 'log', '--save', (ConvertTo-WslPath $preLog))
        Save-Evidence 'log-marker-start.txt' $pre.Text | Out-Null
        if (-not (Test-Path -LiteralPath $preLog)) { Fail 'the pre-measurement log snapshot is missing' }
        $startLines = @(Get-Content -LiteralPath $preLog).Count
        Say "MEASUREMENT WINDOW START ($(Get-Date -Format o)): $MeasureSeconds s of $workload (log line $startLines)"
        Start-Sleep -Seconds $MeasureSeconds
        Say "MEASUREMENT WINDOW END ($(Get-Date -Format o))"
        Add-Content -LiteralPath (Join-Path $script:Evidence 'workload.txt') -Value "end=$(Get-Date -Format o)"
        $logPath = Join-Path $script:Evidence 'xnuhost.log'
        $log = Invoke-OneiosTool @('phone', 'log', '--save', (ConvertTo-WslPath $logPath))
        Save-Evidence 'log-save.txt' $log.Text | Out-Null
        if ($Swipes) { Stop-Swipes }

        $sum = Invoke-OneiosTool @('phone', 'sums') -AllowFail
        Save-Evidence 'sums.txt' $sum.Text | Out-Null
        $endLines = @(Get-Content -LiteralPath $logPath).Count
        $m = Measure-Log $logPath $startLines $endLines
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
        Say ("measure: {0} queued, {1} committed, {2} completed over {3} s = {4} completed FPS; replaced {5}, stale {6}, duplicate {7}, failed fences {8}; completion p50/p95/p99 {9}/{10}/{11} ms; guest {12} frames = {13} FPS" -f `
                $m.Queued, $m.Committed, $m.Completed, $m.Seconds, $m.CompletedFps, $m.Replaced, $m.StaleEvents, $m.DuplicateEvents, $m.FailedFences,
                $m.CompletionP50Ms, $m.CompletionP95Ms, $m.CompletionP99Ms, $m.GuestFrames, $m.GuestFps)
        if (-not $m.Sufficient) {
            Say ("measure: only {0} of {1} expected 10 s windows ({2} s); not sustained evidence" -f $m.Windows, $m.ExpectedWindows, $m.Seconds)
        }
        elseif ($m.CompletedFps -lt 55) {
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
    if ($Execute -and -not $RollbackOnly -and $script:SwitchAttempted -and -not $script:SwitchSucceeded -and -not $script:ReturnFailed -and $script:MigrationToken) {
        Say 'the switch did not finish: rolling the migration back after the return (the migrated stage is preserved)'
        try { $null = Invoke-Migration rollback $script:MigrationToken; $script:Migrated = $false }
        catch { Say "migration rollback failed: $_" }
    }
    if ($Execute -and -not $RollbackOnly -and -not $script:SwitchAttempted -and ($script:Migrated -or $script:MigrationToken)) {
        Say 'the session did not start: rolling the migration back (the migrated stage is preserved when present)'
        try { $null = Invoke-Migration rollback $script:MigrationToken; $script:Migrated = $false }
        catch { Say "migration rollback failed: $_" }
    }
    if ($Execute -and -not $RollbackOnly -and -not $script:Migrated -and -not $script:SwitchAttempted -and $script:KernelUpdated) {
        Say 'the session did not start: restoring the kernel set the update set aside'
        try {
            $r = Invoke-Root "cd $Stage && sh bin/oneios_root.sh restore kernel"
            Save-Evidence 'kernel-restore.txt' $r | Out-Null
        }
        catch { Say "kernel restore failed: $_" }
    }
    if ($Execute -and -not $RollbackOnly -and -not $script:Migrated -and -not $script:SwitchAttempted -and $script:AddonUpdated) {
        Say 'the session did not start: restoring the pre-change GPU add-on state'
        try { Restore-GpuAddon } catch { Say "add-on restore failed: $_" }
    }
    if ($Execute -and -not $RollbackOnly -and -not $script:Migrated -and -not $script:SwitchAttempted) {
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
    if ($Execute) { Show-Summary 'finished (see evidence and measure.json)' }
}

Say "evidence: $script:Evidence"
Say 'done. Completed KMS frames are software-confirmed presentation completions; a photon-level claim needs a camera capture.'
if ($Execute -and $script:ReturnFailed) {
    Say 'recovery did not complete; the exit code is nonzero even though evidence was collected'
    exit 1
}
