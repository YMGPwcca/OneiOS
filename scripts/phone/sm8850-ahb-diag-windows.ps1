param(
    [string]$Repo = '/tmp/oneios-upstream-ci.koWaCT/source',
    [string]$Adb = 'C:\Users\Pwcca\AppData\Local\Android\Sdk\platform-tools\adb.exe',
    [string]$Serial = ''
)
$ErrorActionPreference = 'Stop'
$Stamp = Get-Date -Format 'yyyyMMddTHHmmssZ'
$Evidence = Join-Path $env:TEMP "oneios-ahb-diag-$Stamp"
$Log = Join-Path $Evidence 'transaction.log'
New-Item -ItemType Directory -Path $Evidence -Force | Out-Null
$script:LastExit = 1
$script:LastOut = ''
$script:LastErr = ''

function Say([string]$Text) {
    $line = "$(Get-Date -Format o) $Text"
    Write-Host $line
    Add-Content -LiteralPath $Log -Value $line -Encoding utf8
}
function Invoke-Adb {
    param([string]$Arguments, [int]$Timeout = 90, [string]$Name = 'adb')
    $outFile = Join-Path $Evidence "$Name.out"
    $errFile = Join-Path $Evidence "$Name.err"
    $argLine = if ($Serial) { "-s $Serial $Arguments" } else { $Arguments }
    Say "ADB ${Name}: ${Arguments}"
    $p = Start-Process -FilePath $Adb -ArgumentList $argLine -NoNewWindow -PassThru `
        -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    if (-not $p.WaitForExit($Timeout * 1000)) {
        try { $p.Kill() } catch {}
        throw "ADB_TIMEOUT: ${Name}"
    }
    $script:LastExit = $p.ExitCode
    $script:LastOut = if (Test-Path $outFile) { [IO.File]::ReadAllText($outFile) } else { '' }
    $script:LastErr = if (Test-Path $errFile) { [IO.File]::ReadAllText($errFile) } else { '' }
    Add-Content -LiteralPath $Log -Value "ADB_EXIT=$($p.ExitCode)" -Encoding utf8
    if ($script:LastOut) { Add-Content -LiteralPath $Log -Value $script:LastOut -Encoding utf8 }
    if ($script:LastErr) { Add-Content -LiteralPath $Log -Value $script:LastErr -Encoding utf8 }
    return [pscustomobject]@{ Exit = $p.ExitCode; Out = $script:LastOut; Err = $script:LastErr }
}
function Require-Adb([string]$Arguments, [int]$Timeout = 90, [string]$Name = 'adb') {
    $r = Invoke-Adb -Arguments $Arguments -Timeout $Timeout -Name $Name
    if ($r.Exit -ne 0) { throw "ADB_FAILED: $Name exit=$($r.Exit) $($r.Err)" }
    return $r
}
function Wsl([string]$Command) {
    Say "WSL: $Command"
    & wsl.exe -d archlinux -- bash -lc $Command
    if ($LASTEXITCODE -ne 0) { throw "WSL_FAILED exit=$LASTEXITCODE" }
}
function Kv([string]$text) {
    $map = @{}
    foreach ($line in ($text -split "`r?`n")) {
        if ($line -match '^([A-Z0-9_]+)=(.*)$') { $map[$matches[1]] = $matches[2].Trim() }
    }
    return $map
}

if (-not (Test-Path -LiteralPath $Adb -PathType Leaf)) { throw "ADB_NOT_FOUND: $Adb" }
$Payload = "$Repo/out/release/sm8850-ahb-diag-20261207"
$ExpectedBoot = '41e05a0e-7488-4005-a3a8-9dd7353d5b56'
$ExpectedSwitch = '72a02122adca76832c158184ba04d31442e311b4ec83eabd4086cef50d444990'
Say "SCOPE=DISPLAY_ONLY_AHB_DIAGNOSTIC"
Say "NO_IOS=1; NO_FRAMEWORK_STOP=1; NO_APFS_REARM=1; NO_PARTITION_WRITE=1; NO_REBOOT=1"

# 1. Host payload integrity and exact Windows copy.
Wsl "cd '$Repo' && test -d '$Payload' && cd '$Payload' && sha256sum -c payload.sha256 >/dev/null && sha256sum oneios-display liboneios-display.so oneios-display.dex displayctl bootstrap.sh"
$winPayload = Join-Path $env:TEMP "oneios-ahb-diag-payload-$Stamp"
if (Test-Path $winPayload) { Remove-Item -Recurse -Force $winPayload }
$winPayloadWsl = ($winPayload -replace '^C:\\', '/mnt/c/' -replace '\\', '/')
Wsl "rm -rf '$winPayloadWsl' && cp -a '$Payload' '$winPayloadWsl'"
Wsl "cd '$winPayloadWsl' && sha256sum -c payload.sha256 >/dev/null"
$local = @{}
$localPayload = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $winPayload 'payload.sha256')).Hash.ToLower()
Say "LOCAL_PAYLOAD_SHA256=$localPayload"
foreach ($n in @('oneios-display','liboneios-display.so','oneios-display.dex','displayctl','bootstrap.sh')) {
    $local[$n] = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $winPayload $n)).Hash.ToLower()
    Say "LOCAL_${n}_SHA256=$($local[$n])"
}

# 2. Read-only identity. Bounded Base64 command; no stdin transport.
$probe = @'
set -u
S=/data/adb/oneios-m3q-framework
echo "DEVICE=$(getprop ro.product.model):$(getprop ro.product.device):$(getprop ro.soc.model)"
echo "BOOT=$(cat /proc/sys/kernel/random/boot_id)"
echo "SELINUX=$(getenforce)"
echo "BOOT_COMPLETED=$(getprop sys.boot_completed)"
echo "ZYGOTE=$(getprop init.svc.zygote)"
echo "SYSTEM_SERVER=$(pidof system_server 2>/dev/null || true)"
echo "SWITCH=$(sha256sum "$S/oneios_switch.sh" 2>/dev/null | cut -d' ' -f1)"
echo "XNUHOST_PID=$(pidof xnuhost 2>/dev/null || true)"
echo "OWNER_PID=$(pidof oneios-stock-session 2>/dev/null || true)"
'@
$probe64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($probe))
$probeResult = Require-Adb "shell -n -T `"su -c 'echo $probe64 | base64 -d | /system/bin/sh -s'`"" 60 'identity'
$kv = Kv $probeResult.Out
if ($kv['DEVICE'] -ne 'SM-S948B:m3q:SM8850') { throw 'DEVICE_IDENTITY_MISMATCH' }
if ($kv['BOOT'] -ne $ExpectedBoot) { throw "UNEXPECTED_BOOT: $($kv['BOOT'])" }
if ($kv['SELINUX'] -ne 'Enforcing') { throw 'SELINUX_NOT_ENFORCING' }
if ($kv['BOOT_COMPLETED'] -ne '1' -or $kv['ZYGOTE'] -ne 'running' -or -not $kv['SYSTEM_SERVER']) { throw 'ONE_UI_NOT_HEALTHY' }
if ($kv['SWITCH'] -ne $ExpectedSwitch) { throw 'INSTALLED_EFF_SWITCH_MISMATCH' }
if ($kv['XNUHOST_PID'] -or $kv['OWNER_PID']) { throw 'SESSION_PROCESS_ALREADY_RUNNING' }
Say "DEVICE_BOOT=$($kv['BOOT']) EFF_SWITCH=$($kv['SWITCH']) HEALTHY=1"

# 3. Push to an adb-owned temporary directory, then root bootstrap into 0700.
$remoteSrc = "/data/local/tmp/oneios-ahb-diag-$Stamp"
Require-Adb "shell mkdir -p -m 700 $remoteSrc" 30 'remote-mkdir' | Out-Null
Get-ChildItem -LiteralPath $winPayload -Recurse -File | ForEach-Object {
    $rel = $_.FullName.Substring($winPayload.Length + 1).Replace('\', '/')
    Require-Adb ("push -Z `"$($_.FullName)`" `"$remoteSrc/$rel`"") 120 ("push-" + $rel.Replace('/', '-')) | Out-Null
}
$boot = Require-Adb "shell -n -T `"su -c '/system/bin/sh $remoteSrc/bootstrap.sh $localPayload'`"" 90 'root-bootstrap'
$diag = ''
foreach ($line in ($boot.Out -split "`r?`n")) {
    if ($line -match '^AHB_DIAG_DIR=(\S+)$') { $diag = $matches[1] }
}
if (-not $diag -or $diag -notmatch '^/data/adb/oneios-ahb-diag\.[A-Za-z0-9]+$') { throw "ROOT_BOOTSTRAP_NO_DIR: $($boot.Out)" }
Say "AHB_DIAG_DIR=$diag"
$check = Require-Adb "shell -n -T `"su -c 'cd $diag && sha256sum -c payload.sha256'`"" 30 'device-manifest'
Say "DEVICE_MANIFEST=VERIFIED"

# 4. Run the bounded display-only test. No guest, Framework stop, rearm or reboot.
$run = Require-Adb "shell -n -T `"su -c 'ONEIOS_DISPLAY_PRESENT=ahb $diag/displayctl test --seconds 20 --size 720x1560 --helper $diag/oneios-display -- --hz 60'`"" 90 'ahb-display-test'
$out = $run.Out + "`n" + $run.Err
if ($out -notmatch 'displayctl: [1-9][0-9]* frames in ') { throw 'NO_DISPLAYCTL_FRAMES' }
if ($out -notmatch 'displayctl: the helper removed its layer and exited 0') { throw 'HELPER_DID_NOT_CLEAN_UP' }
if ($out -notmatch 'displayctl: ok') { throw 'DISPLAYCTL_NOT_OK' }
if ($out -notmatch 'AHB_REQUESTED=1') { throw 'AHB_NOT_REQUESTED' }
if ($out -notmatch 'AHB_INITIALIZED=1') { throw 'AHB_NOT_INITIALIZED' }
if ($out -notmatch 'AHB_PRESENTING=1 transactions=([2-9]|[1-9][0-9]+)') { throw 'AHB_NO_COMPLETED_TRANSACTION' }
if ($out -match 'AHB_FALLBACK=window') { throw 'AHB_FELL_BACK_TO_WINDOW' }
$tx = [regex]::Match($out, 'AHB_PRESENTING=1 transactions=([0-9]+)').Groups[1].Value
Say "AHB_REQUESTED=1 AHB_INITIALIZED=1 AHB_PRESENTING=1 TRANSACTIONS=$tx"
Say "VISIBLE_PATTERN=ONE_UI_OVERLAY_20S; DISPLAYCTL_FRAMES=PASS; CLEANUP=PASS"

# 5. Remove the temporary root bundle and verify no helper remains.
Require-Adb "shell -n -T `"su -c 'rm -rf $diag $remoteSrc'`"" 30 'cleanup' | Out-Null
$pids = Require-Adb "shell -n -T `"su -c 'pidof oneios-display displayctl 2>/dev/null || true'`"" 20 'cleanup-pids'
if ($pids.Out.Trim()) { throw "DISPLAY_PROCESS_REMAINS: $($pids.Out.Trim())" }
Say "CLEANUP=PASS"
Say "EVIDENCE=$Evidence"
$archive = Join-Path $env:TEMP "oneios-ahb-diag-$Stamp.zip"
Compress-Archive -Path $Evidence\* -DestinationPath $archive -Force
Say "EVIDENCE_ARCHIVE=$archive"
Say "EVIDENCE_ARCHIVE_SHA256=$((Get-FileHash -Algorithm SHA256 -LiteralPath $archive).Hash.ToLower())"
