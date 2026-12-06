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
  Directory built by deploy/sm8850-upstream/build-bundle.sh (runtime tar.zst, .sha256, runtime.json,
  bin/oneios-tool-linux-x86_64, session.conf, MANIFEST.sha256).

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
    [string]$Serial,
    [string]$WslDistro = 'archlinux',
    [string]$WslRepo = '/home/pwcca/projects/oneios-upstream',
    [string]$WslTool = '',
    [switch]$Execute,
    [switch]$Swipes,
    [switch]$RollbackOnly,
    [switch]$SelfTest,
    [ValidateRange(60, 180)][int]$DeadlineSeconds = 180,
    [ValidateRange(20, 120)][int]$WarmupSeconds = 45,
    [ValidateRange(20, 120)][int]$MeasureSeconds = 60,
    [string]$EvidenceDir = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$AppPackage = 'com.fahadali.oneos'
$Stage = '/data/local/tmp/oneios'
$script:Adb = $null
$script:WslAdb = $null
$script:WslTool = $null
$script:Evidence = $null
$script:ReturnDone = $false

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

function Invoke-Adb {
    param([string[]]$AdbArgs, [switch]$AllowFail)
    $out = & $script:Adb -s $Serial @AdbArgs 2>&1
    $code = $LASTEXITCODE
    $text = (($out | Out-String) -replace "`r", '').Trim()
    if ($code -ne 0 -and -not $AllowFail) {
        Fail "adb $($AdbArgs -join ' ') failed ($code): $text"
    }
    [pscustomobject]@{ Code = $code; Text = $text }
}

function Invoke-Root([string]$Command) {
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Command))
    (Invoke-Adb @('shell', "su -c 'echo $b64 | base64 -d | sh'")).Text
}

function Get-Prop([string]$Name) {
    (Invoke-Adb @('shell', 'getprop', $Name)).Text.Trim()
}

function Invoke-OneiosTool {
    param([string[]]$ToolArgs, [switch]$AllowFail)
    $out = & wsl.exe -d $WslDistro -- env "ADB=$script:WslAdb" $script:WslTool @ToolArgs 2>&1
    $code = $LASTEXITCODE
    $text = (($out | Out-String) -replace "`r", '').Trim()
    if ($code -ne 0 -and -not $AllowFail) {
        Fail "oneios-tool $($ToolArgs -join ' ') failed ($code): $text"
    }
    [pscustomobject]@{ Code = $code; Text = $text }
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
    $tar = Get-ChildItem -LiteralPath $Bundle -Filter 'oneios-runtime-*.tar.zst' | Select-Object -First 1
    if (-not $tar) { Fail 'the bundle has no oneios-runtime-*.tar.zst' }
    $sha = Get-ChildItem -LiteralPath $Bundle -Filter 'oneios-runtime-*.tar.zst.sha256' | Select-Object -First 1
    if (-not $sha) { Fail 'the bundle has no runtime .sha256' }
    $expected = ((Get-Content -LiteralPath $sha.FullName -Raw) -split '\s+')[0].ToLowerInvariant()
    $actual = (Get-FileHash -LiteralPath $tar.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($expected -ne $actual) { Fail "runtime sha256 mismatch: .sha256 says $expected, file is $actual" }
    foreach ($f in 'runtime.json', 'session.conf', 'MANIFEST.sha256') {
        if (-not (Test-Path -LiteralPath (Join-Path $Bundle $f))) { Fail "the bundle has no $f" }
    }
    if (-not (Test-Path -LiteralPath (Join-Path $Bundle 'bin/oneios-tool-linux-x86_64'))) {
        Fail 'the bundle has no bin/oneios-tool-linux-x86_64'
    }
    $conf = @(Get-Content -LiteralPath (Join-Path $Bundle 'session.conf') | Where-Object { $_ -match '^\s*[a-z-]+=' })
    $want = @('session-mode=takeover', 'display=drm', 'hz=60')
    foreach ($w in $want) {
        if (-not ($conf | Where-Object { $_.Trim() -eq $w })) { Fail "session.conf does not pin $w" }
    }
    foreach ($line in Get-Content -LiteralPath (Join-Path $Bundle 'MANIFEST.sha256')) {
        if (-not $line.Trim()) { continue }
        $m = [regex]::Match($line, '^([0-9a-fA-F]{64})\s+(.+)$')
        if (-not $m.Success) { Fail "MANIFEST.sha256 has a malformed line: $line" }
        $rel = $m.Groups[2].Value.Trim()
        $fp = Join-Path $Bundle $rel
        if (-not (Test-Path -LiteralPath $fp)) { Fail "MANIFEST.sha256 names a missing file: $rel" }
        $h = (Get-FileHash -LiteralPath $fp -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($h -ne $m.Groups[1].Value.ToLowerInvariant()) { Fail "MANIFEST.sha256 hash mismatch: $rel" }
    }
    [pscustomobject]@{ Tar = $tar.FullName; Sha256 = $actual; RuntimeJson = (Join-Path $Bundle 'runtime.json') }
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
while [ -e /data/local/tmp/oneios_swipe.run ]; do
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
    (Invoke-Adb @('push', $local, '/data/local/tmp/oneios_swipe.sh')).Text | Out-Null
    Invoke-Root "rm -f /data/local/tmp/oneios_swipe.run; touch /data/local/tmp/oneios_swipe.run; setsid sh /data/local/tmp/oneios_swipe.sh >/dev/null 2>&1 &" | Out-Null
    Say 'interaction: fixed vertical swipes started'
}

function Stop-Swipes {
    Invoke-Root 'rm -f /data/local/tmp/oneios_swipe.run' | Out-Null
    Say 'interaction: swipes stopped'
}

function Invoke-ReturnAndVerify {
    param([int]$TimeoutSeconds = 180)
    Say 'return: asking for the in-place return'
    $r = Invoke-OneiosTool @('phone', 'return', '--timeout', "$TimeoutSeconds", '--note', 'sm8850-upstream-qualification') -AllowFail
    Save-Evidence 'return.txt' $r.Text | Out-Null
    if ($r.Code -eq 0) {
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
    $inc = '/data/local/tmp/oneios-incoming'
    Invoke-Root "rm -rf $inc && mkdir -p $inc" | Out-Null
    foreach ($f in 'oneios_root.sh', 'oneios_switch.sh', 'oneios_return.sh') {
        (Invoke-Adb @('push', (Join-Path $dir $f), "$inc/$f")).Text | Out-Null
    }
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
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
    (Invoke-Adb @('push', $local, '/data/local/tmp/oneios_install_scripts.sh')).Text | Out-Null
    $r = Invoke-Root 'sh /data/local/tmp/oneios_install_scripts.sh'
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

function Update-KernelIfNeeded {
    $manifest = Get-Content -LiteralPath (Join-Path $Bundle 'runtime.json') -Raw | ConvertFrom-Json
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
    foreach ($f in 'kernel.kc', 'kernel.kc.hashes') {
        if (-not (Test-Path -LiteralPath (Join-Path $k $f))) { Fail "the bundle has no kernel/$f; refusing to switch on a mixed runtime/kernel generation" }
    }
    $recPath = Join-Path $k 'kernel.kc.build.json'
    if (Test-Path -LiteralPath $recPath) {
        $rec = Get-Content -LiteralPath $recPath -Raw | ConvertFrom-Json
        if ($rec.build_id -and $rec.build_id -ne $wantBid) {
            Fail "the bundle's kernel.kc is $($rec.build_id), the runtime expects ${wantBid}: rebuild the bundle"
        }
    }
    $kb = Join-Path $Bundle 'kb'
    foreach ($f in 'reviewed.json', 'pairs.json', 'stubs.json', 'lead.json', 'user.json', 'profile.toml') {
        if (-not (Test-Path -LiteralPath (Join-Path $kb $f))) { Fail "the bundle has no kb/$f" }
    }
    $hasCache = (Invoke-Root "test -f $Stage/kb/kernelcache.macho && echo yes")
    if ($hasCache -notmatch 'yes') {
        Fail "the phone has no $Stage/kb/kernelcache.macho: run the app's Update the kernel (or Serve prelink) once for 24A446, then run this transaction"
    }
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
    $kbIn = "$Stage/kb-incoming"
    Invoke-Root "rm -rf $kbIn && mkdir -p $kbIn" | Out-Null
    Get-ChildItem -LiteralPath $kb -File | ForEach-Object {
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
    $r = Invoke-Root "cd $Stage && sh bin/oneios_root.sh finish kernel $kcSha $wantBid"
    Save-Evidence 'kernel-update.txt' $r | Out-Null
    if ($r -notmatch '@@OK finish kernel') { Fail "the kernel update failed: $r" }
    $after = (Invoke-Root "sed -n 's/^kernel_build_id=//p' $Stage/image.conf | tail -n 1").Trim()
    if ($after -ne $wantBid) { Fail "the image still reports kernel $after, not $wantBid" }
    $script:KernelUpdated = $true
}

function Measure-Log([string]$Path) {
    $lines = Get-Content -LiteralPath $Path -ErrorAction Stop
    $kms = [regex]::Matches(($lines -join "`n"), 'display: 10 s: KMS (\d+) frames by [^\n]*?(\d+) replaced before their flip')
    $guest = [regex]::Matches(($lines -join "`n"), 'frame: 10 s: (\d+) guest frames \(([0-9.]+)/s\)')
    $n = [math]::Max(1, [math]::Floor($MeasureSeconds / 10))
    $k = @($kms | Select-Object -Last $n)
    $g = @($guest | Select-Object -Last $n)
    $kShown = 0; $kReplaced = 0
    foreach ($m in $k) { $kShown += [int]$m.Groups[1].Value; $kReplaced += [int]$m.Groups[2].Value }
    $gFrames = 0
    foreach ($m in $g) { $gFrames += [int]$m.Groups[1].Value }
    $seconds = [math]::Max(1, $k.Count * 10)
    $sufficient = $k.Count -ge [math]::Max(1, [math]::Floor($n / 2))
    [pscustomobject]@{
        ExpectedWindows = $n
        Windows = $k.Count
        Sufficient = $sufficient
        Seconds = $seconds
        KmsFrames = $kShown
        KmsFps = [math]::Round($kShown / $seconds, 2)
        KmsReplaced = $kReplaced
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
        'display: 10 s: KMS 600 frames by atomic, 3 flipped by the flip thread at a later vblank, 2 replaced before their flip, 0 copies waited for a buffer, 0 flips later than 50 ms',
        'frame: 10 s: 300 guest frames (30.0/s), 280 of them under 0.5 s apart; ms p50/p95/max: interval 8.4/9.0/12.0',
        'display: 10 s: KMS 600 frames by atomic, 0 flipped by the flip thread at a later vblank, 1 replaced before their flip, 0 copies waited for a buffer, 0 flips later than 50 ms',
        'frame: 10 s: 300 guest frames (30.0/s), 280 of them under 0.5 s apart; ms p50/p95/max: interval 8.4/9.0/12.0'
    ) | Set-Content -LiteralPath $log
    $m = Measure-Log $log
    if ($m.Windows -ne 2 -or $m.KmsFrames -ne 1200 -or [math]::Abs($m.KmsFps - 60) -gt 0.01 -or
        $m.KmsReplaced -ne 3 -or $m.GuestFrames -ne 600 -or [math]::Abs($m.GuestFps - 30) -gt 0.01) {
        Fail "self-test: measure $($m | ConvertTo-Json -Compress)"
    }
    if ((ConvertTo-WslPath 'C:\Users\x\bundle') -ne '/mnt/c/Users/x/bundle') { Fail 'self-test: drive path' }
    if ((ConvertTo-WslPath '\\wsl.localhost\archlinux\home\pwcca\x') -ne '/home/pwcca/x') { Fail 'self-test: UNC path' }
    Remove-Item -LiteralPath $dir -Recurse -Force
    Say 'self-test: Measure-Log and path conversion pass'
    exit 0
}

if (-not $Bundle -or -not $Serial) { Fail '-Bundle and -Serial are required (or use -SelfTest)' }

$script:Adb = Resolve-Adb
if ($WslTool) { $script:WslTool = $WslTool } else { $script:WslTool = (ConvertTo-WslPath (Join-Path $Bundle 'bin/oneios-tool-linux-x86_64')) }
$script:WslAdb = ConvertTo-WslPath $script:Adb
$stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
if (-not $EvidenceDir) { $EvidenceDir = Join-Path $Bundle "evidence/$stamp" }
$script:Evidence = $EvidenceDir
New-Item -ItemType Directory -Force -Path $script:Evidence | Out-Null

$b = Assert-Bundle
$device = Assert-Device
Save-Evidence 'device.txt' (($device | Format-List | Out-String)) | Out-Null
Save-Evidence 'bundle.txt' (($b | Format-List | Out-String)) | Out-Null
& wsl.exe -d $WslDistro -- bash -c "chmod +x '$script:WslTool'" 2>&1 | Out-Null

if (-not $RollbackOnly) {
    Say 'verifying the staged runtime and the session config'
    $status = Invoke-OneiosTool @('phone', 'status')
    Save-Evidence 'status-before.txt' $status.Text | Out-Null
    if ($status.Text -notmatch 'ready 1') { Fail 'the staged OneOS session is not ready; open the app once and check its iOS step' }
    $prev = Invoke-OneiosTool @('phone', 'conf', 'show') -AllowFail
    Save-Evidence 'conf-before.txt' $prev.Text | Out-Null
    if ($prev.Code -eq 0 -and $prev.Text.Trim()) { Set-Content -LiteralPath (Join-Path $script:Evidence 'conf-before.conf') -Value $prev.Text -Encoding utf8 }
}

if (-not $Execute) {
    Say 'dry run: bundle verified, device identity checked, nothing changed. Re-run with -Execute to stage and switch.'
    Say "evidence: $script:Evidence"
    exit 0
}

$script:SwitchAttempted = $false
$script:KernelUpdated = $false
$script:AddonUpdated = $false
$script:AddonBackup = ''
try {
    if ($RollbackOnly) {
        $null = Invoke-ReturnAndVerify -TimeoutSeconds $DeadlineSeconds
    }
    else {
        Say 'unpacking the runtime in WSL'
        $runtimeDir = "$WslRepo/out/sm8850-qual/runtime"
        $tarWsl = ConvertTo-WslPath $b.Tar
        & wsl.exe -d $WslDistro -- bash -c "rm -rf '$runtimeDir' && mkdir -p '$runtimeDir' && zstd -dc '$tarWsl' | tar -xf - -C '$runtimeDir'"
        if ($LASTEXITCODE -ne 0) { Fail 'unpacking the runtime failed' }

        Say 'staging the runtime'
        Install-SessionScripts
        $st = Invoke-OneiosTool @('phone', 'stage', 'runtime', $runtimeDir)
        Save-Evidence 'stage.txt' $st.Text | Out-Null
        if ($st.Text -notmatch '@@OK') { Fail "staging the runtime did not finish: $($st.Text)" }

        Install-GpuAddon $runtimeDir
        Update-KernelIfNeeded

        Say 'pushing the qualification session config'
        $conf = Invoke-OneiosTool @('phone', 'conf', 'push', (ConvertTo-WslPath (Join-Path $Bundle 'session.conf')))
        Save-Evidence 'conf-push.txt' $conf.Text | Out-Null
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

        if ($Swipes) { Start-Swipes }
        Start-Sleep -Seconds $WarmupSeconds
        $cpu = Invoke-OneiosTool @('phone', 'cpu', '--trace', '5', '--out', (Join-Path $script:Evidence 'cpu.txt')) -AllowFail
        Save-Evidence 'cpu-tool.txt' $cpu.Text | Out-Null
        Start-Sleep -Seconds $MeasureSeconds
        $logPath = Join-Path $script:Evidence 'xnuhost.log'
        $log = Invoke-OneiosTool @('phone', 'log', '--save', (ConvertTo-WslPath $logPath))
        Save-Evidence 'log-save.txt' $log.Text | Out-Null
        if ($Swipes) { Stop-Swipes }

        $sum = Invoke-OneiosTool @('phone', 'sums') -AllowFail
        Save-Evidence 'sums.txt' $sum.Text | Out-Null
        $m = Measure-Log $logPath
        $m | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $script:Evidence 'measure.json') -Encoding utf8
        Say ("measure: KMS {0} frames in {1} s = {2} fps (replaced {3}); guest {4} frames = {5} fps" -f $m.KmsFrames, $m.Seconds, $m.KmsFps, $m.KmsReplaced, $m.GuestFrames, $m.GuestFps)
        if (-not $m.Sufficient) {
            Say ("measure: only {0} of {1} expected 10 s windows; the figure is not a sustained result" -f $m.Windows, $m.ExpectedWindows)
        }
        elseif ($m.KmsFps -lt 55) {
            Say "measure: below the 58-60 target; this is a result, not a reason to extend the session"
        }
    }
}
finally {
    if ($Execute -and $script:SwitchAttempted) {
        if ($Swipes) { Stop-Swipes }
        try { $null = Invoke-ReturnAndVerify -TimeoutSeconds $DeadlineSeconds } catch { Say "return failed: $_" }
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
    if ($Execute -and -not $RollbackOnly) {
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
}

Say "evidence: $script:Evidence"
Say 'done. The KMS figure is software-verifiable presentation completion; a photon-level claim needs a camera capture.'
