param([string]$Bundle = $PSScriptRoot)
$ErrorActionPreference = 'Stop'
Write-Host 'FIRST STOCK BOOT: stops Android Framework; CPU0 executes real iOS under stock controller; 180s reboot deadline. Hardware watchdog and hot workload unqualified.'
if ((Read-Host 'Type BOOT180 to explicitly authorize this separate trial') -cne 'BOOT180') {
    throw 'Trial not authorized; nothing changed'
}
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
foreach($File in ($Files + 'install.sh')){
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
$Prepare = "shell -T " + '"' + "su -c 'timeout -k 10 1800 /system/bin/sh -s $Token $MH'" + '"'
Run-Adb 1830 $Prepare $Install
Run-Adb 15 "shell rm -r $Remote"
$Launch = @'
set -eu
umask 077
stage=/data/adb/oneios-m3q-framework
token=$1
test "$(id -u)" = 0
test ! -e "$stage/data.consumed"
test "$(getprop sys.boot_completed)" = 1
cd "$stage"
mkdir -p launches
mkdir "launches/$token"
/data/adb/ksu/bin/busybox setsid /system/bin/sh -c '
    stage=/data/adb/oneios-m3q-framework
    token=$1
    /system/bin/sh "$stage/oneios_switch.sh" --framework-session run I_ACCEPT_SM8850_FRAMEWORK_TAKEOVER "$token" I_ACCEPT_SM8850_FIRST_STOCK_BOOT_180S_REBOOT_RISK 180 stock-ui-v1 perf-frame
    rc=$?
    printf "%s\n" "$rc" > "$stage/launches/$token/exit"
' launch "$token" </dev/null >"launches/$token/switch.log" 2>&1 &
echo "FIRST_STOCK_BOOT_REQUESTED=$token"
echo "CPU0=CONTROLLER_AUTHORIZED_ONLY; DEADLINE=180S_AFTER_FRAMEWORK_STOP"
'@
$LaunchFile = Join-Path $Evidence 'launch.sh'
[IO.File]::WriteAllText($LaunchFile,$Launch.Replace("`r","") + [char]10,[Text.UTF8Encoding]::new($false))
$LaunchCommand = "shell -T " + '"' + "su -c 'timeout -k 2 15 /system/bin/sh -s $Token'" + '"'
Write-Host "FIRST STOCK BOOT: real iOS boot with frame trace; reboot recovery expected. Do NOT press both volume keys with USB connected."
Write-Host "LAUNCH_TOKEN=$Token"
Write-Host "EVIDENCE=$Evidence"
Run-Adb 20 $LaunchCommand $LaunchFile
Write-Host "FIRST_STOCK_BOOT_LAUNCH_REQUESTED (not yet PASS)"
Set-Content -LiteralPath (Join-Path $Bundle 'last-launch.token') -Value $Token -Encoding ascii
Write-Host "After One UI returns, collect using the token printed above."
