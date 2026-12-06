param(
    [string]$PayloadWsl = '/tmp/oneios-upstream-ci.koWaCT/source/out/release/sm8850-ahb-v2-20261207/AHB2',
    [string]$RepoWsl = '/tmp/oneios-upstream-ci.koWaCT/source',
    [string]$Serial = 'R5GL64LZ9HA',
    [int]$SessionSeconds = 180
)
# EFF -> corrected AHB, then one bounded stock-managed 180s live session.
# This is a Windows-native-ADB transaction. It never uses WSL adb, USBIPD,
# stdin across the WSL/Windows boundary, or an interactive prompt.
$ErrorActionPreference = 'Stop'
$ADB = (Get-Command adb.exe -CommandType Application -ErrorAction Stop).Source
$Token = [guid]::NewGuid().ToString('N')
$Evidence = Join-Path $env:TEMP "oneios-ahb-live-$Token"
New-Item -ItemType Directory -Path $Evidence | Out-Null
$Transcript = Join-Path $Evidence 'transaction.log'
$Utf8 = [Text.UTF8Encoding]::new($false)
function Say([string]$m) {
    $line = "$(Get-Date -Format o) $m"
    Write-Host $line
    [IO.File]::AppendAllText($Transcript, $line + "`n", $Utf8)
}
function Wsl([string]$command) {
    $out = & wsl.exe -d archlinux -- bash -lc $command 2>&1
    if ($LASTEXITCODE -ne 0) { throw "WSL_FAILED($LASTEXITCODE): $command`n$out" }
    return (($out | Out-String).TrimEnd())
}
function Adb([int]$seconds, [string]$arguments, [string]$inputFile = $null) {
    $out = Join-Path $Evidence ("adb-out-" + [guid]::NewGuid().ToString('N') + '.txt')
    $err = Join-Path $Evidence ("adb-err-" + [guid]::NewGuid().ToString('N') + '.txt')
    $opts = @{
        FilePath = $ADB
        ArgumentList = "-s $Serial $arguments"
        NoNewWindow = $true
        PassThru = $true
        RedirectStandardOutput = $out
        RedirectStandardError = $err
    }
    if ($inputFile) { $opts.RedirectStandardInput = $inputFile }
    $p = Start-Process @opts
    if (-not $p.WaitForExit($seconds * 1000)) {
        try { $p.Kill() } catch {}
        throw "ADB_TIMEOUT: $arguments"
    }
    $stdout = if (Test-Path $out) { [IO.File]::ReadAllText($out) } else { '' }
    $stderr = if (Test-Path $err) { [IO.File]::ReadAllText($err) } else { '' }
    Remove-Item -LiteralPath $out, $err -Force -ErrorAction SilentlyContinue
    if ($p.ExitCode -ne 0) {
        throw "ADB_FAILED($($p.ExitCode)): $arguments`n$stdout`n$stderr"
    }
    return ($stdout + $stderr).TrimEnd()
}
function AdbShell([string]$command) { return Adb 120 "shell -n -T `"$command`"" }
function Root([string]$command) { return Adb 1800 "shell -n -T `"su -c '$command'`"" }
function Require([string]$name, [bool]$ok) {
    if (-not $ok) { throw "PRECONDITION_FAILED: $name" }
    Say "PRECONDITION_OK: $name"
}

Say "SESSION_TOKEN=$Token"
Say "EVIDENCE=$Evidence"
Say "PAYLOAD_WSL=$PayloadWsl"

# --- local payload staging -------------------------------------------------
Wsl "test -d '$PayloadWsl' && test -f '$PayloadWsl/payload.sha256'"
Wsl "cd '$PayloadWsl' && sha256sum -c payload.sha256 >/dev/null"
$payloadHash = ((Wsl "sha256sum '$PayloadWsl/payload.sha256'") -split '\s+')[0]
$winPayload = Join-Path $env:TEMP "oneios-ahb-payload-$Token"
$winPayloadU = (Wsl "wslpath -u '$winPayload'").Trim()
Wsl "rm -rf '$winPayloadU'; mkdir -p '$winPayloadU'; cp -a '$PayloadWsl/.' '$winPayloadU/'"
if (-not (Test-Path (Join-Path $winPayload 'payload.sha256'))) { throw 'local payload copy failed' }
Say "PAYLOAD_MANIFEST_SHA256=$payloadHash"

# --- device identity and installed control ---------------------------------
Require 'adb device present' ((Adb 20 'get-state').Trim() -eq 'device')
$bootBefore = (AdbShell 'cat /proc/sys/kernel/random/boot_id').Trim()
$model = (AdbShell 'getprop ro.product.model').Trim()
$device = (AdbShell 'getprop ro.product.device').Trim()
$soc = (AdbShell 'getprop ro.soc.model').Trim()
$bootDone = (AdbShell 'getprop sys.boot_completed').Trim()
$enforce = (Root 'getenforce').Trim()
Require 'SM-S948B/m3q/SM8850' ($model -eq 'SM-S948B' -and $device -eq 'm3q' -and $soc -eq 'SM8850')
Require 'One UI boot completed' ($bootDone -eq '1')
Require 'SELinux Enforcing' ($enforce -eq 'Enforcing')
$switchHash = (Root 'sha256sum /data/adb/oneios-m3q-framework/oneios_switch.sh').Split()[0]
Require 'installed AHB1 switch 9f226c30' ($switchHash -eq '9f226c302acbe16ae9193144c85701833793cc6375e720cdd292f495a206ab94')
$dataConsumed = (Root 'test -f /data/adb/oneios-m3q-framework/data.consumed && echo yes || echo no').Trim()
Require 'APFS Data is consumed before rearm' ($dataConsumed -eq 'yes')
Require 'no active XNUHost/owner/display' ((Root 'pidof xnuhost oneios-stock-session oneios-display OneiOSDisplay >/dev/null 2>&1 && echo active || echo idle').Trim() -eq 'idle')
$dfLine = ((Root 'df -Pk /data/adb/oneios-m3q-framework') -split "`r?`n" | Where-Object { $_ -match '^\S+\s+\d+\s+\d+\s+\d+\s+\d+%' } | Select-Object -Last 1)
if (-not $dfLine) { throw 'free-space query failed' }
$dfFields = $dfLine.Trim() -split '\s+'
$freeKb = [long]$dfFields[3]
Require 'at least 36 GiB free for bounded rearm' ($freeKb -ge 37748736)
Say "BOOT_BEFORE=$bootBefore"
Say "FREE_KB=$freeKb"

# --- push and trusted prepare ----------------------------------------------
$Remote = "/data/local/tmp/oneios-ahb-live.$Token"
Adb 30 "shell mkdir -m 700 $Remote" | Out-Null
Get-ChildItem -LiteralPath $winPayload -Recurse -File | ForEach-Object {
    $rel = $_.FullName.Substring($winPayload.Length).TrimStart('\','/')
    $parent = ($rel -replace '\\','/')
    $parent = $parent.Substring(0, [Math]::Max(0, $parent.LastIndexOf('/')))
    if ($parent) { Adb 30 "shell mkdir -p $Remote/$parent" | Out-Null }
    Adb 120 "push -Z `"$($_.FullName)`" `"$Remote/$($rel -replace '\\','/')`"" | Out-Null
}
$boot = Root "/system/bin/sh $Remote/bootstrap.sh $payloadHash"
$boot | Set-Content -LiteralPath (Join-Path $Evidence 'prepare.log') -Encoding utf8
Say ($boot -split "`r?`n" | Where-Object { $_ -match '^(AHB_|TRUSTED_INCOMING|PREPARED|PREFLIGHT|CPU_POLICY)' } | Out-String)
$incoming = ([regex]::Match($boot, '(?m)^TRUSTED_INCOMING=(/data/adb/oneios-r6-incoming\.[A-Za-z0-9]+)\r?$')).Groups[1].Value
if (-not $incoming) { throw 'trusted incoming directory was not reported' }
$switchAfterPrepare = (Root 'sha256sum /data/adb/oneios-m3q-framework/oneios_switch.sh').Split()[0]
$expectedAhbSwitch = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $winPayload 'oneios_switch.sh')).Hash.ToLower()
Require 'AHB switch prepared' ($switchAfterPrepare -eq $expectedAhbSwitch)
Require 'prepare left Data consumed' ((Root 'test -f /data/adb/oneios-m3q-framework/data.consumed && echo yes || echo no').Trim() -eq 'yes')

# --- APFS Data rearm (preserves old clone) ---------------------------------
# The AHB payload deliberately does not carry image-copy. Use the existing
# trusted root helper from Control A after verifying it is a regular,
# root-owned executable; record its digest and copy it into the trusted
# incoming directory before the rearm transaction starts.
$helperSource = '/data/adb/oneios-control-A-rearm.7KpoVNWS/image-copy'
Require 'trusted image-copy helper is a regular executable' ((Root "test -f $helperSource && test -x $helperSource && test ! -L $helperSource && echo yes").Trim() -eq 'yes')
$helperFields = (Root "stat -c %u:%a:%s:%h $helperSource").Trim() -split ':'
Require 'trusted image-copy helper owner/mode/link' ($helperFields.Count -eq 4 -and $helperFields[0] -eq '0' -and ($helperFields[1] -eq '700' -or $helperFields[1] -eq '755') -and [long]$helperFields[2] -gt 4096 -and $helperFields[3] -eq '1')
$helperHash = (Root "sha256sum $helperSource").Split()[0]
Root "cp -p $helperSource $incoming/image-copy; chmod 700 $incoming/image-copy" | Out-Null
$copiedHelperHash = (Root "sha256sum $incoming/image-copy").Split()[0]
Require 'trusted image-copy helper copied exactly' ($copiedHelperHash -eq $helperHash)
Say "IMAGE_COPY_HELPER_SHA256=$helperHash"
$rearm = Root "cd $incoming && /system/bin/sh stage.sh $incoming rearm-data"
$rearm | Set-Content -LiteralPath (Join-Path $Evidence 'rearm.log') -Encoding utf8
Say ($rearm -split "`r?`n" | Where-Object { $_ -match '^(APFS_|PREVIOUS_DATA|SM8850|LIVE_FRAMEWORK)' } | Out-String)
Require 'APFS Data rearmed' ($rearm -match '(?m)^APFS_DATA_REARMED=YES\r?$')
Require 'Data consumed cleared by rearm' ((Root 'test ! -e /data/adb/oneios-m3q-framework/data.consumed && echo yes || echo no').Trim() -eq 'yes')
Require 'framework still running' ((Root 'pidof system_server >/dev/null && echo yes || echo no').Trim() -eq 'yes')

$preflight = Root "cd /data/adb/oneios-m3q-framework && /system/bin/sh oneios_switch.sh --framework-check run 180 stock-ui-v1 perf-frame cpu-default own-presence-1 edge-spill-0"
$preflight | Set-Content -LiteralPath (Join-Path $Evidence 'preflight.log') -Encoding utf8
Require 'post-rearm stock preflight' ($preflight -match 'SM8850_STOCK_BOOT_TRIAL=180S')

# --- detached bounded launch ------------------------------------------------
$launch = @'
set -eu
umask 077
stage=/data/adb/oneios-m3q-framework
token=$1
test "$(id -u)" = 0
test "$(getenforce)" = Enforcing
test ! -e "$stage/data.consumed"
test "$(getprop sys.boot_completed)" = 1
test -z "$(pidof xnuhost oneios-stock-session oneios-display OneiOSDisplay 2>/dev/null || true)"
mkdir -p "$stage/launches/$token"
bb=/data/adb/ksu/bin/busybox
[ -x "$bb" ] || bb=/data/adb/ap/bin/busybox
[ -x "$bb" ] || exit 2
"$bb" setsid /system/bin/sh -c '
    stage=/data/adb/oneios-m3q-framework
    token=$1
    /system/bin/sh "$stage/oneios_switch.sh" --framework-session run \
        I_ACCEPT_SM8850_FRAMEWORK_TAKEOVER "$token" \
        I_ACCEPT_SM8850_FIRST_STOCK_BOOT_180S_REBOOT_RISK 180 \
        stock-ui-v1 perf-frame cpu-default own-presence-1 edge-spill-0
    rc=$?
    printf "%s\n" "$rc" > "$stage/launches/$token/exit"
' launch "$token" </dev/null >"$stage/launches/$token/switch.log" 2>&1 &
printf 'LIVE_LAUNCH_REQUESTED=%s\n' "$token"
printf 'LIVE_DURATION=180S; ADB_REBOOT_EXPECTED\n'
'@
$launchFile = Join-Path $Evidence 'launch.sh'
[IO.File]::WriteAllText($launchFile, $launch.Replace("`r", '') + "`n", $Utf8)
$launchHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $launchFile).Hash.ToLower()
Adb 60 "push -Z `"$launchFile`" `"$Remote/launch.sh`"" | Out-Null
Root "cp -p $Remote/launch.sh $incoming/launch.sh; chmod 700 $incoming/launch.sh" | Out-Null
$actualLaunchHash = (Root "sha256sum $incoming/launch.sh").Split()[0]
Require 'trusted launch script identity' ($actualLaunchHash -eq $launchHash)
$sessionBoot = (AdbShell 'cat /proc/sys/kernel/random/boot_id').Trim()
$launchOut = Root "/system/bin/sh $incoming/launch.sh $Token"
$launchOut | Set-Content -LiteralPath (Join-Path $Evidence 'launch.log') -Encoding utf8
Require 'live launch requested' ($launchOut -match 'LIVE_LAUNCH_REQUESTED=' + $Token)
Say "SESSION_BOOT=$sessionBoot"

# --- wait for mandatory reboot and healthy One UI --------------------------
$recovered = $false
$deadline = (Get-Date).AddSeconds(1200)
$sawNewBoot = $false
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 5
    try {
        if ((Adb 15 'get-state').Trim() -ne 'device') { continue }
        $bid = (AdbShell 'cat /proc/sys/kernel/random/boot_id').Trim()
        if ($bid -ne $sessionBoot) {
            $sawNewBoot = $true
            $complete = (AdbShell 'getprop sys.boot_completed').Trim()
            $zygote = (AdbShell 'getprop init.svc.zygote').Trim()
            $server = (AdbShell 'pidof system_server').Trim()
            $guest = (AdbShell 'pidof xnuhost oneios-stock-session oneios-display OneiOSDisplay 2>/dev/null || true').Trim()
            if ($complete -eq '1' -and $zygote -eq 'running' -and $server -and -not $guest) {
                $recovered = $true
                $newBoot = $bid
                break
            }
        }
    } catch {
        Say "WAIT_RETRY=$($_.Exception.Message)"
    }
}
if (-not $recovered) {
    throw "RECOVERY_NOT_OBSERVED; sawNewBoot=$sawNewBoot; logs preserved in $Evidence"
}
Require 'new boot identity observed' ($newBoot -ne $sessionBoot)
Require 'One UI recovered and no guest remains' $true
Say "BOOT_AFTER=$newBoot"

$rootReady = $false
for ($i = 0; $i -lt 60; $i++) {
    try {
        if ((Root 'id -u').Trim() -eq '0') { $rootReady = $true; break }
    } catch { Say "ROOT_WAIT_RETRY=$($_.Exception.Message)" }
    Start-Sleep -Seconds 3
}
if (-not $rootReady) { throw 'ROOT_UNAVAILABLE_AFTER_RECOVERY; logs preserved on device' }
Require 'root available after recovery' $rootReady

$control = '/data/adb/oneios-m3q-framework/control'
$recordedLaunch = (Root "cat $control/framework.launch").Trim()
$recordedBoot = (Root "cat $control/boot").Trim()
Require 'recovery control launch matches this token' ($recordedLaunch -eq $Token)
Require 'recovery control boot matches the session boot' ($recordedBoot -eq $sessionBoot)

# --- collect and verify the exact archive ----------------------------------
$collect = Root "/system/bin/sh $incoming/collect.sh $Token"
$collect | Set-Content -LiteralPath (Join-Path $Evidence 'collect.log') -Encoding utf8
$expectedArchive = ([regex]::Match($collect, '(?m)^ARCHIVE_SHA256=([a-f0-9]{64})\r?$')).Groups[1].Value
$expectedBytes = ([regex]::Match($collect, '(?m)^ARCHIVE_BYTES=([0-9]+)\r?$')).Groups[1].Value
$b64 = ([regex]::Match($collect, '(?s)ARCHIVE_B64_BEGIN\r?\n(.*?)\r?\nARCHIVE_B64_END')).Groups[1].Value -replace '\s', ''
if (-not $expectedArchive -or -not $expectedBytes -or -not $b64) { throw 'archive receipt/base64 missing' }
$archive = Join-Path $Evidence 'device-logs.tar'
[IO.File]::WriteAllBytes($archive, [Convert]::FromBase64String($b64))
$actualHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $archive).Hash.ToLower()
if ($actualHash -ne $expectedArchive -or (Get-Item $archive).Length -ne [long]$expectedBytes) {
    throw 'ARCHIVE_HASH_OR_SIZE_MISMATCH; raw base64 preserved'
}
Say "ARCHIVE=$archive"
Say "ARCHIVE_SHA256=$actualHash"

# --- extract and analyze ----------------------------------------------------
$archiveWsl = (Wsl "wslpath -a '$archive'").Trim()
$extractWin = Join-Path $Evidence 'extracted'
$extractWsl = (Wsl "wslpath -a '$extractWin'").Trim()
Wsl "rm -rf '$extractWsl'; mkdir -p '$extractWsl'; tar -xf '$archiveWsl' -C '$extractWsl'"

# Verify the generation/boot-bound return evidence. A healthy reboot alone is
# not a strict recovery receipt: known earlier sessions returned with an empty
# reason and no framework.elapsed. Preserve that distinction explicitly.
$returnOutcome = Join-Path $extractWin 'return.outcome'
if (-not (Test-Path -LiteralPath $returnOutcome)) {
    throw 'RECOVERY_RECEIPT_MISSING; archive preserved'
}
$outcomeText = ([IO.File]::ReadAllText($returnOutcome)).Trim()
if (-not $outcomeText) { throw 'RECOVERY_RECEIPT_EMPTY; archive preserved' }
$outcomeBoot = ([regex]::Match($outcomeText, '(?:^|\s)boot=([^\s]+)')).Groups[1].Value
$outcomeGeneration = ([regex]::Match($outcomeText, '(?:^|\s)generation=([^\s]+)')).Groups[1].Value
$outcomeWho = ([regex]::Match($outcomeText, '(?:^|\s)who=([^\s]+)')).Groups[1].Value
$outcomeReason = ([regex]::Match($outcomeText, '(?:^|\s)reason=([^=]*?)(?=\s(?:generation|boot|actor|who)=|$)')).Groups[1].Value.Trim()
if ($outcomeBoot -ne $sessionBoot) {
    throw "RECOVERY_RECEIPT_BOOT_MISMATCH; expected=$sessionBoot observed=$outcomeBoot"
}
$elapsedPath = Join-Path $extractWin 'control/framework.elapsed'
$elapsedOk = (Test-Path -LiteralPath $elapsedPath) -and ((Get-Item -LiteralPath $elapsedPath).Length -gt 0)
if (-not $outcomeGeneration -or -not $outcomeWho -or -not $outcomeReason -or -not $elapsedOk) {
    $recoveryReceipt = 'INCOMPLETE'
} else {
    $recoveryReceipt = 'STRICT'
}
$receipt = [ordered]@{
    status = $recoveryReceipt
    outcome = $outcomeText
    who = $outcomeWho
    reason = $outcomeReason
    generation = $outcomeGeneration
    outcome_boot = $outcomeBoot
    session_boot = $sessionBoot
    framework_elapsed_present = $elapsedOk
}
$receipt | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $Evidence 'recovery-receipt.json') -Encoding utf8
Say "RECOVERY_RECEIPT=$recoveryReceipt WHO=$outcomeWho REASON=$outcomeReason ELAPSED=$elapsedOk"
if ($recoveryReceipt -ne 'STRICT') {
    throw 'STRICT_RECOVERY_RECEIPT_REQUIRED; archive and partial receipt preserved'
}

$displayLog = Join-Path $extractWin 'control/display.log'
if (-not (Test-Path -LiteralPath $displayLog)) { throw 'AHB_DISPLAY_LOG_MISSING; archive preserved' }
$displayText = [IO.File]::ReadAllText($displayLog)
Require 'AHB initialized after AHB1 -> AHB2 staging' ($displayText -match 'AHB_INITIALIZED=1')
Require 'AHB transaction completion observed' ($displayText -match 'AHB_PRESENTING=1')
Require 'no AHB window fallback observed' ($displayText -match 'AHB_FALLBACK=0')

$sfLog = Join-Path (Join-Path $Evidence 'extracted') "launches/$Token/sf-present.log"
$sfJson = $null
if (Test-Path -LiteralPath $sfLog) {
    $sfLogWsl = (Wsl "wslpath -a '$sfLog'").Trim()
    $sfJson = Wsl "python3 '$RepoWsl/scripts/phone/sm8850-sf-present.py' '$sfLogWsl' --json"
    $sfJson | Set-Content -LiteralPath (Join-Path $Evidence 'sf-present.json') -Encoding utf8
    $sfParsed = $sfJson | ConvertFrom-Json
    if (-not $sfParsed.ahb_child_selected) {
        throw "AHB_CHILD_LAYER_NOT_FOUND; evidence preserved; candidates=$($sfParsed.layer_candidates -join ' | ')"
    }
    Say "AHB_LAYER_SELECTED=CHILD VALID_ACTUAL=$($sfParsed.sf_valid_actual_present) ROWS=$($sfParsed.sf_latency_rows) CANDIDATES=$($sfParsed.layer_candidates -join ' | ')"
} else {
    throw 'SF_PRESENT_LOG_MISSING; cannot verify AHB layer evidence'
}
$ownerLog = Join-Path (Join-Path $Evidence 'extracted') 'stock-owner.log'
if (-not (Test-Path -LiteralPath $ownerLog)) {
    throw 'STOCK_OWNER_LOG_MISSING; archive preserved'
}
$thermalJson = $null
if (Test-Path -LiteralPath $ownerLog) {
    $ownerWsl = (Wsl "wslpath -a '$ownerLog'").Trim()
    $thermalJson = Wsl "python3 '$RepoWsl/scripts/phone/sm8850-thermal-replay.py' '$ownerWsl' --token '$Token' --boot '$sessionBoot' --json"
    $thermalJson | Set-Content -LiteralPath (Join-Path $Evidence 'thermal-replay.json') -Encoding utf8
} else {
    Say 'STOCK_OWNER_LOG=MISSING'
}
$frameReport = Join-Path $Evidence 'frame-stall-report.json'
$frameOut = Join-Path $Evidence 'frame-stall-report.log'
$frameWsl = (Wsl "wslpath -a '$frameReport'").Trim()
$frameText = Wsl "python3 '$RepoWsl/scripts/phone/sm8850-frame-stall-report.py' --archive '$archiveWsl' --expected-launch '$Token' --output '$frameWsl'"
Set-Content -LiteralPath $frameOut -Value $frameText -Encoding utf8

# --- clipboard summary ------------------------------------------------------
$summary = @(
    "ONEIOS_AHB_LIVE_SESSION=$Token",
    "RESULT=RECOVERY_OBSERVED_$recoveryReceipt; PHYSICAL_FPS_NOT_CLAIMED",
    "BOOT_BEFORE=$bootBefore",
    "SESSION_BOOT=$sessionBoot",
    "BOOT_AFTER=$newBoot",
    "RECOVERY_RECEIPT=$recoveryReceipt",
    "RECOVERY_WHO=$outcomeWho",
    "RECOVERY_REASON=$outcomeReason",
    "FRAMEWORK_ELAPSED_PRESENT=$elapsedOk",
    "RECOVERY_RECEIPT_JSON=$(Join-Path $Evidence 'recovery-receipt.json')",
    "EVIDENCE=$Evidence",
    "ARCHIVE=$archive",
    "ARCHIVE_SHA256=$actualHash",
    "IMAGE_COPY_HELPER_SHA256=$helperHash",
    "AHB_LAYER_SELECTED=$($sfParsed.layer_selections -join ',')",
    "AHB_CHILD_SELECTED=$($sfParsed.ahb_child_selected)",
    "AHB_FRAMETRACKER_VALID_ACTUAL=$($sfParsed.sf_valid_actual_present)",
    "AHB_LAYER_CANDIDATES=$($sfParsed.layer_candidates -join ' | ')",
    "SF_PRESENT_JSON=$(if ($sfJson) { $sfJson } else { 'UNAVAILABLE' })",
    "THERMAL_REPLAY_JSON=$(if ($thermalJson) { $thermalJson } else { 'UNAVAILABLE' })",
    "FRAME_REPORT=$frameReport",
    "FRAME_REPORT_LOG=$frameOut"
) -join "`n"
Set-Content -LiteralPath (Join-Path $Evidence 'summary.txt') -Value $summary -Encoding utf8
Set-Clipboard -Value $summary
Write-Host $summary
