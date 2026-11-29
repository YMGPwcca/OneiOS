param([string]$Bundle = $PSScriptRoot,
      [ValidateSet('default','prime-first','legacy')][string]$CpuProfile = 'default',
      [switch]$GuestCpuCandidate)
$ErrorActionPreference = 'Stop'
# Parse and keep the exact follower before any staging or detached launch.
# A host syntax error must never leave a live guest unobserved.
$Follow = Join-Path $Bundle 'sm8850-stock-follow-windows.ps1'
if(!(Test-Path -LiteralPath $Follow -PathType Leaf)){throw 'Missing follower; launch refused'}
$FollowBlock = [scriptblock]::Create([IO.File]::ReadAllText($Follow))
Write-Host 'FOLLOWER_PARSE=PASS'
if ($CpuProfile -eq 'prime-first') {$CpuProfile = 'default'}
if (!(Test-Path -LiteralPath (Join-Path $Bundle 'source-revisions.txt') -PathType Leaf) -or
    !((Get-Content -LiteralPath (Join-Path $Bundle 'source-revisions.txt')) -ccontains 'CPU_PROFILE_ABI=2')){
    throw 'CPU_PROFILE_ABI_2_REQUIRED; build the new CPU candidate, not the old repeat bundle'
}
$Own = '0'
if ($GuestCpuCandidate) {
    if ($CpuProfile -ne 'default') {throw 'Guest CPU candidate requires Prime-first'}
    $Pins = @(Get-Content -LiteralPath (Join-Path $Bundle 'source-revisions.txt') | Where-Object {$_ -cmatch '^GUEST_KERNEL_SHA256=[0-9a-f]{64}$'})
    if ($Pins.Count -ne 1) {throw 'Audited guest kernel pin required'}
    $Own = '1'
}
Write-Host "CPU_PROFILE=$CpuProfile; OWN_PRESENCE=$Own (default=Prime-first; legacy=previous layout)"
Write-Host 'FIRST STOCK BOOT: stops Android Framework; CPU0 executes real iOS under stock controller; 180s reboot deadline. Hardware watchdog and hot workload unqualified.'
# Running this explicit trial command is the operator's selection.
# Do not require a second interactive acknowledgement.
$ADB = (Get-Command adb.exe -CommandType Application -ErrorAction Stop).Source
$Serial = 'R5GL64LZ9HA'
$Token = [guid]::NewGuid().ToString('N')
$Remote = "/data/local/tmp/oneios-first-stock-boot.$Token"
$Stage = '/data/adb/oneios-m3q-framework'
$Evidence = Join-Path $Bundle "evidence-$Token"
New-Item -ItemType Directory -Path $Evidence | Out-Null
function Run-Adb {
    param([int]$Seconds,[string]$Arguments,[string]$InputFile)
    Write-Host "===== ADB $Arguments ====="
    $opts = @{FilePath=$ADB;ArgumentList="-s $Serial $Arguments";NoNewWindow=$true;PassThru=$true}
    if ($InputFile) {$opts.RedirectStandardInput=$InputFile}
    $p = Start-Process @opts
    if (-not $p.WaitForExit($Seconds*1000)) {
        $p.Kill()
        throw "ADB_TIMEOUT: $Arguments; inspect existing state before retry"
    }
    if ($p.ExitCode -ne 0) {throw "ADB_FAILED: $($p.ExitCode): $Arguments"}
}
$Files = @('image-copy','oneios_switch.sh','oneios_return.sh',
    'oneios_sm8850_thermal_cap.sh','oneios_sm8850_thermal_takeover_guard.sh','native.sha256','stage.sh','payload.sha256')
# Owner-only candidate packages carry the same qualified XNUHost,
# a freshly built owner, and the previous exact six-artifact receipt.
if(Test-Path -LiteralPath (Join-Path $Bundle 'previous-native.sha256') -PathType Leaf){
    $Files += @('xnuhost','oneios-stock-session','previous-native.sha256')
}
foreach($File in ($Files + 'install.sh' + 'sm8850-stock-follow-windows.ps1')){
    if(-not (Test-Path (Join-Path $Bundle $File) -PathType Leaf)){throw "Missing $File"}
}
$MH = (Get-FileHash (Join-Path $Bundle 'payload.sha256')).Hash.ToLower()
Run-Adb 15 'get-state'
Run-Adb 15 "shell mkdir -m 700 $Remote"
foreach($File in $Files){
    $Local = Join-Path $Bundle $File
    Run-Adb 60 ("push -Z " + '"' + $Local + '"' + " $Remote/$File")
}
# 8 GiB Data clone and full hash checks are bounded separately from the
# experiment. Keep previous Data and rollback. Failure does NOT launch.
$Install = Join-Path $Bundle 'install.sh'
$Prepare = "shell -T " + '"' + "su -c 'timeout -k 10 1800 /system/bin/sh -s $Token $MH $CpuProfile $Own'" + '"'
Run-Adb 1830 $Prepare $Install
Run-Adb 15 "shell rm -r $Remote"
# The follower needs the actual boot captured before the detached launch.
$BootOut=Join-Path $Evidence 'session-boot.txt'
$bp=Start-Process -FilePath $ADB -ArgumentList "-s $Serial shell cat /proc/sys/kernel/random/boot_id" -NoNewWindow -PassThru -RedirectStandardOutput $BootOut
if(!$bp.WaitForExit(15000)){$bp.Kill();throw 'BASELINE_BOOT_TIMEOUT'}
if($bp.ExitCode -ne 0){throw 'BASELINE_BOOT_FAILED'}
$SessionBoot=([IO.File]::ReadAllText($BootOut)).Trim()
if($SessionBoot -cnotmatch '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'){throw 'Invalid baseline boot'}
$Launch = @'
set -eu
umask 077
stage=/data/adb/oneios-m3q-framework
token=$1
profile=$2
own=$3
case "$profile:$own" in default:0|legacy:0|default:1) ;; *) exit 2 ;; esac
test "$(id -u)" = 0
test ! -e "$stage/data.consumed"
test "$(getprop sys.boot_completed)" = 1
cd "$stage"
mkdir -p launches
mkdir "launches/$token"
/data/adb/ksu/bin/busybox setsid /system/bin/sh -c '
    stage=/data/adb/oneios-m3q-framework
    token=$1
    profile=$2
    own=$3
    case "$profile:$own" in default:0|legacy:0|default:1) ;; *) exit 2 ;; esac
    set -- --framework-session run I_ACCEPT_SM8850_FRAMEWORK_TAKEOVER "$token" I_ACCEPT_SM8850_FIRST_STOCK_BOOT_180S_REBOOT_RISK 180 stock-ui-v1 perf-frame "cpu-$profile"
    [ "$own" = 0 ] || set -- "$@" own-presence-1
    /system/bin/sh "$stage/oneios_switch.sh" "$@"
    rc=$?
    printf "%s\n" "$rc" > "$stage/launches/$token/exit"
' launch "$token" "$profile" "$own" </dev/null >"launches/$token/switch.log" 2>&1 &
echo "FIRST_STOCK_BOOT_REQUESTED=$token"
echo "CPU0=CONTROLLER_AUTHORIZED_ONLY; DEADLINE=180S_AFTER_FRAMEWORK_STOP"
'@
$LaunchFile = Join-Path $Evidence 'launch.sh'
[IO.File]::WriteAllText($LaunchFile,$Launch.Replace("`r","") + [char]10,[Text.UTF8Encoding]::new($false))
$LaunchCommand = "shell -T " + '"' + "su -c 'timeout -k 2 15 /system/bin/sh -s $Token $CpuProfile $Own'" + '"'
Write-Host "FIRST STOCK BOOT: real iOS boot with frame trace; reboot recovery expected. Do NOT press both volume keys with USB connected."
Write-Host "LAUNCH_TOKEN=$Token"
Write-Host "EVIDENCE=$Evidence"
Set-Content -LiteralPath (Join-Path $Bundle 'last-launch.token') -Value $Token -Encoding ascii
try {
    Run-Adb 20 $LaunchCommand $LaunchFile
    Write-Host "FIRST_STOCK_BOOT_LAUNCH_REQUESTED (not yet PASS)"
} catch {
    # A transport timeout can happen after launch. Never issue a second launch.
    Write-Warning "Launch acknowledgement uncertain: $_"
}
& $FollowBlock -Bundle $Bundle -Token $Token -SessionBoot $SessionBoot
