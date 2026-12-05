param(
    [string]$Repo = '/tmp/oneios-upstream-ci.koWaCT/source',
    [string]$Adb = 'C:\Users\Pwcca\AppData\Local\Android\Sdk\platform-tools\adb.exe',
    [string]$Serial = ''
)
$ErrorActionPreference = 'Stop'
$Stamp = Get-Date -Format 'yyyyMMddTHHmmssZ'
$Evidence = Join-Path $env:TEMP "oneios-stable60-recovery-$Stamp"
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
        throw "ADB_TIMEOUT: ${Name} (${Arguments})"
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
    if ($LASTEXITCODE -ne 0) { throw "WSL_FAILED exit=$LASTEXITCODE command=$Command" }
}

if (-not (Test-Path -LiteralPath $Adb -PathType Leaf)) { throw "ADB_NOT_FOUND: $Adb" }
$Payload = "$Repo/out/release/sm8850-stable60-cpu-eff-20261207/EFF"
Say "SCOPE=STAGE_CPU_PLUS_EFFICIENCY_CANDIDATE_AND_20S_RECOVERY_SMOKE"
Say "NO_IOS_LAUNCH=1; NO_APFS_REARM=1; NO_B_C_STAGE=1"
Say "ONEIOS_BASE=752498e9ff53f9f1b970c45051cae19c01f652d2"
Say "ONEOS_BASE=d98bed13cf8b276fd424bc3b8ab8605671e56fd6"

# 1. Host payload integrity, then copy the exact directory (including native)
# to Windows temp. The CPU payload is a one-owner transaction applied over
# the already installed corrected A recovery scripts.
Wsl "cd '$Repo' && test -f '$Payload/payload.sha256' && cd '$Payload' && sha256sum -c payload.sha256 >/dev/null && sha256sum oneios_switch.sh oneios_return.sh prepare.sh stage.sh native/xnuhost native/oneios-stock-session native/oneios-display native/liboneios-display.so"
$winPayload = Join-Path $env:TEMP "oneios-stable60-eff-$Stamp"
if (Test-Path $winPayload) { Remove-Item -Recurse -Force $winPayload }
$winPayloadWsl = ($winPayload -replace '^C:\\', '/mnt/c/' -replace '\\', '/')
Wsl "rm -rf '$winPayloadWsl' && cp -a '$Payload' '$winPayloadWsl'"
Wsl "cd '$winPayloadWsl' && sha256sum -c payload.sha256 >/dev/null"
$localSwitch = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $winPayload 'oneios_switch.sh')).Hash.ToLower()
$localReturn = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $winPayload 'oneios_return.sh')).Hash.ToLower()
$localOwner = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $winPayload 'native/oneios-stock-session')).Hash.ToLower()
$localXnu = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $winPayload 'native/xnuhost')).Hash.ToLower()
$localDisplay = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $winPayload 'native/oneios-display')).Hash.ToLower()
$localLib = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $winPayload 'native/liboneios-display.so')).Hash.ToLower()
Say "LOCAL_CPU_SWITCH_SHA256=$localSwitch"
Say "LOCAL_CPU_RETURN_SHA256=$localReturn"
Say "LOCAL_EFF_OWNER_SHA256=$localOwner"
Say "LOCAL_EFF_XNUHOST_SHA256=$localXnu"
Say "LOCAL_EFF_DISPLAY_SHA256=$localDisplay"
Say "LOCAL_EFF_LIB_SHA256=$localLib"

# 2. Read-only device identity and historical Control A evidence.
$probe = @'
set -u
S=/data/adb/oneios-m3q-framework
echo "DEVICE=$(getprop ro.product.model):$(getprop ro.product.device):$(getprop ro.soc.model)"
echo "FINGERPRINT=$(getprop ro.build.fingerprint)"
echo "BOOT=$(cat /proc/sys/kernel/random/boot_id)"
echo "BOOT_COMPLETED=$(getprop sys.boot_completed)"
echo "ZYGOTE=$(getprop init.svc.zygote)"
echo "ZYGOTE_NEXT=$(getprop init.svc.zygote_next)"
echo "SYSTEM_SERVER=$(pidof system_server 2>/dev/null || true)"
echo "SELINUX=$(getenforce)"
echo "SWITCH=$(sha256sum "$S/oneios_switch.sh" 2>/dev/null | cut -d' ' -f1)"
echo "RETURN_SCRIPT=$(sha256sum "$S/oneios_return.sh" 2>/dev/null | cut -d' ' -f1)"
for n in xnuhost oneios-stock-session oneios-display oneios-display.dex liboneios-display.so thermalctl; do
    printf 'NATIVE_%s=%s\n' "$n" "$(sha256sum "$S/runtime/bin/$n" 2>/dev/null | cut -d' ' -f1)"
done
echo "CONTROL_BOOT=$(cat "$S/control/boot" 2>/dev/null || true)"
echo "PRIOR_LAUNCH=$(cat "$S/control/framework.launch" 2>/dev/null || true)"
echo "CONTROL_STATE=$(cat "$S/control/state" 2>/dev/null || true)"
echo "THERMAL_MANIFEST_BOOT=$(awk 'NR==1 {print $2}' "$S/thermal.guard.manifest" 2>/dev/null || true)"
echo "RETURN_OUTCOME=$(cat "$S/return.outcome" 2>/dev/null | tr '\n' ' ')"
echo "XNUHOST_PID=$(pidof xnuhost 2>/dev/null || true)"
echo "OWNER_PID=$(pidof oneios-stock-session 2>/dev/null || true)"
'@
$probe64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($probe))
$probeCmd = "shell -n -T `"su -c 'echo $probe64 | base64 -d | /system/bin/sh -s'`""
$probeResult = Require-Adb $probeCmd 60 'control-identity'
$probeText = $probeResult.Out
$kv = @{}
foreach ($line in ($probeText -split "`r?`n")) {
    if ($line -match '^([A-Z0-9_]+)=(.*)$') { $kv[$matches[1]] = $matches[2] }
}
if ($kv['DEVICE'] -ne 'SM-S948B:m3q:SM8850') { throw 'DEVICE_IDENTITY_MISMATCH' }
if ($kv['BOOT_COMPLETED'] -ne '1' -or $kv['ZYGOTE'] -ne 'running' -or $kv['ZYGOTE_NEXT'] -ne 'running' -or -not $kv['SYSTEM_SERVER']) { throw 'ONE_UI_NOT_HEALTHY' }
if ($kv['SELINUX'] -ne 'Enforcing') { throw 'SELINUX_NOT_ENFORCING' }
if ($kv['SWITCH'] -notin @('e9f5d0095db6bc72263b613094b5aed193a5e32d3e95b820b1983c0efdbb6973', 'e48764caad1f172cdebff9b94a2c9ba0be4210c070216140a272b67d3acf9661', '46f0c76b1876935fb7ed28340b8662582a38de0c64af8f3cc18d9d31d6ef83ec')) { throw 'INSTALLED_SWITCH_NOT_CORRECTED_A_OR_CPU' }
if ($kv['RETURN_SCRIPT'] -ne 'b41568494187379611195ef3042d7abcdd6dbf9d6952d454d8cdc75acc5d5b22') { throw 'INSTALLED_RETURN_NOT_CORRECTED_A' }
$expectedNative = @{
    'xnuhost' = 'aa338c9dad2384fb488626507f247c53b947c457623d9a4e4f172952682588c1'
    'oneios-stock-session' = if ($kv['SWITCH'] -eq '46f0c76b1876935fb7ed28340b8662582a38de0c64af8f3cc18d9d31d6ef83ec') { '76badbcf38ec6178c39018b937851009d5d775fefe7633a65d2e657d74144a35' } else { '7263a4cf54157b0b12d8d622c5ba6f8d424ddea97e9888b6e6c34d15b16086de' }
    'oneios-display' = 'b670ddbc1d9fbcb02fe40e74553cff4ac73d939ea9cb64bbe9e4528a0f07a24c'
    'oneios-display.dex' = '5a6d169ead908afbf98874b5b6ae4932c1c820c5bead0216533490057eddb479'
    'liboneios-display.so' = '62728b9cbcbb1b16c7154abea4d90df3febb454bc4263c71afb10b523ba790c6'
    'thermalctl' = '527a81c056f304e0e0b462cf008c3ab791f10acd5b8a7ada9b67df7b1c56208f'
}
foreach ($name in $expectedNative.Keys) {
    if ($kv["NATIVE_$name"] -ne $expectedNative[$name]) { throw "INSTALLED_NATIVE_NOT_CONTROL_A_BASELINE: $name" }
}
if ($kv['XNUHOST_PID'] -or $kv['OWNER_PID']) { throw 'SESSION_PROCESS_ALREADY_RUNNING' }
# The immediately preceding corrected-A session may have an incomplete
# receipt (the defect this candidate fixes). Do not fabricate a deadline
# qualification or treat the absence of an old reason as a staging blocker;
# record exactly what was observed. A prior receipt that does contain the
# exact deadline reason is reported separately as historical evidence.
if ($kv['RETURN_OUTCOME'] -match 'reason=framework deadline reached') {
    Say "PRIOR_RECEIPT=HISTORICAL_DEADLINE_TEXT_PRESENT"
} else {
    Say "PRIOR_RECEIPT=INCOMPLETE_OR_ABSENT; NOT A QUALIFICATION"
}
if ($kv['PRIOR_LAUNCH'] -and $kv['PRIOR_LAUNCH'] -notmatch '^[0-9a-f]{32}$') {
    throw 'PRIOR_SESSION_ID_NOT_EXACT'
}
if ($kv['CONTROL_BOOT'] -and $kv['CONTROL_BOOT'] -eq $kv['BOOT']) { throw 'CONTROL_BOOT_IS_CURRENT_WITH_OPEN_SESSION' }
Say "INSTALLED_RECOVERY_SWITCH=$($kv['SWITCH'])"
Say "CONTROL_A_BOOT=$($kv['BOOT']) CONTROL_BOOT=$($kv['CONTROL_BOOT']) PRIOR_OUTCOME=$($kv['RETURN_OUTCOME'])"
$oldBoot = $kv['BOOT']

# 3. Push the exact CPU payload recursively and run its root-owned bootstrap
# transaction. The transaction replaces only oneios-stock-session; xnuhost
# and the four display/thermal files stay byte-identical to corrected A.
$remote = "/data/local/tmp/oneios-stable60-cpu-$Stamp"
Require-Adb "shell mkdir -p -m 700 $remote/native" 30 'remote-mkdir' | Out-Null
Get-ChildItem -LiteralPath $winPayload -Recurse -File | ForEach-Object {
    $rel = $_.FullName.Substring($winPayload.Length + 1).Replace('\', '/')
    $r = Require-Adb ("push -Z `"$($_.FullName)`" `"$remote/$rel`"") 120 ("push-" + $rel.Replace('/', '-'))
}
$prepEnv = "ONEIOS_TEST_PREVIOUS_SWITCH=$($kv['SWITCH']) "
if ($kv['NATIVE_oneios-stock-session'] -eq '76badbcf38ec6178c39018b937851009d5d775fefe7633a65d2e657d74144a35') {
    $prepEnv += "ONEIOS_TEST_CONTROL_OWNER=76badbcf38ec6178c39018b937851009d5d775fefe7633a65d2e657d74144a35 "
}
$prep = Require-Adb "shell -n -T `"su -c '$prepEnv/system/bin/sh $remote/bootstrap.sh'`"" 360 'stage-cpu'
$prepText = $prep.Out
if ($prepText -notmatch 'EFF_CANDIDATE=PREPARED_TWO_FILE_CPU_AND_XNUHOST') { throw 'EFF_OVERLAY_NOT_PREPARED' }
if ($prepText -notmatch 'EFF_PREFLIGHT=PASS') { throw 'EFF_RECOVERY_PREFLIGHT_FAILED' }
$stageSwitch = [regex]::Match($prepText, 'EFF_SWITCH_SHA256=([0-9a-f]{64})').Groups[1].Value
$stageReturn = [regex]::Match($prepText, 'EFF_RETURN_SHA256=([0-9a-f]{64})').Groups[1].Value
$stageOwner = [regex]::Match($prepText, 'EFF_OWNER_SHA256=([0-9a-f]{64})').Groups[1].Value
$stageXnu = [regex]::Match($prepText, 'EFF_XNUHOST_SHA256=([0-9a-f]{64})').Groups[1].Value
$stageDisplay = [regex]::Match($prepText, 'EFF_DISPLAY_SHA256=([0-9a-f]{64})').Groups[1].Value
$stageLib = [regex]::Match($prepText, 'EFF_LIB_SHA256=([0-9a-f]{64})').Groups[1].Value
if ($stageSwitch -ne $localSwitch -or $stageReturn -ne $localReturn -or $stageOwner -ne $localOwner -or $stageXnu -ne $localXnu -or $stageDisplay -ne $localDisplay -or $stageLib -ne $localLib) { throw 'STAGED_EFF_HASH_MISMATCH' }
Say "EFF_STAGED_SWITCH_SHA256=$stageSwitch"
Say "EFF_STAGED_RETURN_SHA256=$stageReturn"
Say "EFF_STAGED_OWNER_SHA256=$stageOwner"
Say "EFF_STAGED_XNUHOST_SHA256=$stageXnu"
Say "EFF_STAGED_DISPLAY_SHA256=$stageDisplay"
Say "EFF_STAGED_LIB_SHA256=$stageLib"

# 4. Read-only smoke preflight, then the explicit 20-second Framework-only smoke.
$check = Require-Adb "shell -n -T `"su -c '/system/bin/sh /data/adb/oneios-m3q-framework/oneios_switch.sh --framework-check reboot-smoke 20'`"" 120 'smoke-check'
if ($check.Out -notmatch 'SM8850_FRAMEWORK_SMOKE_SECONDS=20') { throw 'SMOKE_PREFLIGHT_DID_NOT_CONFIRM_20S' }
$token = [guid]::NewGuid().ToString('N')
Say "SMOKE_TOKEN=$token"
$launch = Require-Adb "shell -n -T `"su -c '/system/bin/sh $remote/smoke.sh $token'`"" 30 'smoke-launch'
if ($launch.Out -notmatch 'SMOKE_REQUESTED=') { throw 'SMOKE_NOT_REQUESTED' }

# 5. Wait for the mandatory reboot and healthy One UI. Never start iOS.
$newBoot = ''
$deadline = (Get-Date).AddSeconds(300)
while ((Get-Date) -lt $deadline) {
    try {
        $b = Invoke-Adb -Arguments 'shell cat /proc/sys/kernel/random/boot_id' -Timeout 15 -Name 'wait-boot'
        if ($b.Exit -eq 0) {
            $candidate = $b.Out.Trim()
            if ($candidate -match '^[a-f0-9-]{36}$' -and $candidate -ne $oldBoot) {
                $health = Invoke-Adb -Arguments "shell -n -T `"su -c 'getprop sys.boot_completed; getprop init.svc.zygote; pidof system_server'`"" -Timeout 20 -Name 'wait-health'
                $rows = @($health.Out -split "`r?`n" | Where-Object { $_ -ne '' })
                if ($health.Exit -eq 0 -and $rows.Count -ge 3 -and $rows[0] -eq '1' -and $rows[1] -eq 'running' -and $rows[2] -match '^[0-9]+$') {
                    $newBoot = $candidate
                    break
                }
            }
        }
    } catch { }
    Start-Sleep -Seconds 5
}
if (-not $newBoot) { throw 'NEW_ONE_UI_BOOT_NOT_OBSERVED' }
Say "NEW_BOOT=$newBoot"

# 6. Verify the generation-bound receipt from the completed smoke.
$verify = @'
set -u
S=/data/adb/oneios-m3q-framework
echo "BOOT=$(cat /proc/sys/kernel/random/boot_id)"
echo "OUTCOME=$(cat "$S/return.outcome" 2>/dev/null | tr '\n' ' ')"
echo "ELAPSED=$(cat "$S/control/framework.elapsed" 2>/dev/null | tr '\n' ' ')"
echo "GENERATION=$(cat "$S/control/watchdog.generation" 2>/dev/null)"
echo "STATE=$(cat "$S/control/state" 2>/dev/null)"
echo "SWITCH=$(sha256sum "$S/oneios_switch.sh" | cut -d' ' -f1)"
echo "RETURN_SCRIPT=$(sha256sum "$S/oneios_return.sh" | cut -d' ' -f1)"
echo "XNUHOST_PID=$(pidof xnuhost 2>/dev/null || true)"
'@
$verify64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($verify))
$verifyResult = Require-Adb "shell -n -T `"su -c 'echo $verify64 | base64 -d | /system/bin/sh -s'`"" 90 'receipt-verify'
$v = @{}
foreach ($line in ($verifyResult.Out -split "`r?`n")) {
    if ($line -match '^([A-Z0-9_]+)=(.*)$') { $v[$matches[1]] = $matches[2] }
}
$outcome = $v['OUTCOME']
if ($v['BOOT'] -ne $newBoot) { throw 'RECEIPT_BOOT_MISMATCH' }
if ([string]::IsNullOrWhiteSpace($v['ELAPSED'])) { throw 'FRAMEWORK_ELAPSED_MISSING' }
if ($outcome -notmatch 'reason=framework deadline reached') { throw 'RECEIPT_NOT_DEADLINE_BOUND' }
if ($outcome -notmatch 'generation=' -or $outcome -notmatch "boot=$([regex]::Escape($oldBoot))") { throw 'RECEIPT_NOT_GENERATION_BOUND' }
if ($v['SWITCH'] -ne $localSwitch -or $v['RETURN_SCRIPT'] -ne $localReturn) { throw 'POST_SMOKE_SCRIPT_IDENTITY_CHANGED' }
if ($v['XNUHOST_PID']) { throw 'XNUHOST_STARTED_DURING_RECOVERY_SMOKE' }
Say "RECOVERY_RECEIPT=$outcome"
Say "RECOVERY_ELAPSED=$($v['ELAPSED'])"
Say "RECOVERY_GENERATION=$($v['GENERATION'])"

# 7. Stream one SHA256-checked Base64 TAR using the device-side collector.
$collect = Require-Adb "shell -n -T `"su -c '/system/bin/sh $remote/collect.sh $token'`"" 180 'collect-logs'
$collectText = $collect.Out
$shaMatch = [regex]::Match($collectText, 'ARCHIVE_SHA256=([0-9a-f]{64})')
if (-not $shaMatch.Success) { throw 'LOG_ARCHIVE_SHA256_MISSING' }
$archiveSha = $shaMatch.Groups[1].Value
$begin = $collectText.IndexOf('ARCHIVE_B64_BEGIN')
$end = $collectText.IndexOf('ARCHIVE_B64_END')
if ($begin -lt 0 -or $end -le $begin) { throw 'LOG_ARCHIVE_BASE64_MISSING' }
$b64 = $collectText.Substring($begin + 'ARCHIVE_B64_BEGIN'.Length, $end - $begin - 'ARCHIVE_B64_BEGIN'.Length)
$b64 = ($b64 -replace '\s', '')
$archivePath = Join-Path $Evidence 'device-logs.tar'
[IO.File]::WriteAllBytes($archivePath, [Convert]::FromBase64String($b64))
$actualSha = (Get-FileHash -Algorithm SHA256 -LiteralPath $archivePath).Hash.ToLower()
if ($actualSha -ne $archiveSha) { throw "LOG_ARCHIVE_HASH_MISMATCH expected=$archiveSha actual=$actualSha" }
Set-Content -LiteralPath (Join-Path $Evidence 'collect.log') -Value $collectText -Encoding utf8
Say "LOG_ARCHIVE_SHA256=$archiveSha"
Say "LOG_ARCHIVE_BYTES=$((Get-Item $archivePath).Length)"

$summary = [ordered]@{
    schema = 1
    scope = 'CORRECTED_A_STAGE_20S_FRAMEWORK_SMOKE_AND_COLLECT'
    oneios_base = 'f1611a0344ba81299bec91502bf307d893e5222f'
    oneos_base = '83f5a152db3ecefd8aa85822c30047425710f4ba'
    old_boot = $oldBoot
    new_boot = $newBoot
    payload_switch_sha256 = $localSwitch
    payload_return_sha256 = $localReturn
    receipt = $outcome
    framework_elapsed = $v['ELAPSED']
    generation = $v['GENERATION']
    log_archive_sha256 = $archiveSha
    ios_launched = $false
    apfs_rearmed = $false
    b_c_staged = $false
    recovery_qualification = 'SMOKE_ONLY_NOT_FULL'
}
$summary | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $Evidence 'summary.json') -Encoding utf8
Say "EVIDENCE=$Evidence"
Say "TRANSACTION=COMPLETE"
