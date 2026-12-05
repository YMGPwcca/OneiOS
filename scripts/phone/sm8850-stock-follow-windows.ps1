param([Parameter(Mandatory=$true)][string]$Bundle,
      [Parameter(Mandatory=$true)][string]$Token,
      [Parameter(Mandatory=$true)][string]$SessionBoot,
      [switch]$CollectOnly)
$ErrorActionPreference='Stop'
if($Token -cnotmatch '^[a-f0-9]{32}$' -or $SessionBoot -cnotmatch '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'){throw 'Invalid session identity'}
$ADB=(Get-Command adb.exe -CommandType Application -ErrorAction Stop).Source
$Serial='R5GL64LZ9HA'
$Evidence=Join-Path $Bundle "evidence-$Token"
New-Item -ItemType Directory -Force -Path $Evidence | Out-Null
$Utf8=[Text.UTF8Encoding]::new($false)
$Timeline=Join-Path $Evidence 'timeline.txt'
function Capture {
    param([int]$Seconds,[string]$Arguments,[string]$Script,[string]$Tag)
    $Out=Join-Path $Evidence "$Tag.stdout"
    $Err=Join-Path $Evidence "$Tag.stderr"
    $opts=@{FilePath=$ADB;ArgumentList="-s $Serial $Arguments";NoNewWindow=$true;PassThru=$true;RedirectStandardOutput=$Out;RedirectStandardError=$Err}
    if($Script){
        $InputFile=Join-Path $Evidence "$Tag.sh"
        [IO.File]::WriteAllText($InputFile,$Script.Replace("`r","")+[char]10,$Utf8)
        $opts.RedirectStandardInput=$InputFile
    }
    $p=Start-Process @opts
    $rc=-1
    if($p.WaitForExit($Seconds*1000)){$rc=$p.ExitCode}
    else{try{$p.Kill();$null=$p.WaitForExit(2000)}catch{}}
    return @{rc=$rc;out=[IO.File]::ReadAllText($Out);err=[IO.File]::ReadAllText($Err)}
}
$Status=@'
test "$(id -u)" = 0 || exit 2
S=/data/adb/oneios-m3q-framework
C="$S/control"
# BEGIN EXACT_PRESTOP_RETURN
# Same-boot collection is not a completed guest run. Require the return
# script's exact early-return receipt and terminal launcher exit, not
# state=returned alone. Never use this path if Framework was stopped.
exact_prestop_return() (
    st=$1; tok=$2; original=$3
    case "$tok" in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#tok}" = 32 ] || return 1
    [ "$(cat /proc/sys/kernel/random/boot_id)" = "$original" ] &&
        [ "$(cat "$st/control/boot" 2>/dev/null)" = "$original" ] &&
        [ "$(cat "$st/control/framework.launch" 2>/dev/null)" = "$tok" ] &&
        [ "$(cat "$st/control/state" 2>/dev/null)" = returned ] &&
        [ ! -e "$st/control/stopped" ] && [ ! -L "$st/control/stopped" ] &&
        [ -f "$st/return.outcome" ] && [ ! -L "$st/return.outcome" ] &&
        grep -Eq '^inplace [0-9]+ One UI was never stopped$' "$st/return.outcome" &&
        [ "$(wc -l < "$st/return.outcome")" -eq 1 ] &&
        [ "$(getprop sys.boot_completed)" = 1 ] &&
        [ "$(getprop init.svc.zygote)" = running ] || return 1
    ss=$(pidof system_server 2>/dev/null) || return 1
    case "$ss" in ''|*[!0-9]*) return 1 ;; esac
    [ -z "$(pidof xnuhost oneios-stock-session oneios-display OneiOSDisplay 2>/dev/null || true)" ] || return 1
    receipt="$st/launches/$tok/exit"
    [ -f "$receipt" ] && [ ! -L "$receipt" ] || return 1
    rc=$(cat "$receipt") || return 1
    case "$rc" in ''|*[!0-9]*) return 1 ;; esac
    [ "${#rc}" -le 3 ] && [ "$rc" -le 255 ]
)
# END EXACT_PRESTOP_RETURN
echo "boot=$(cat /proc/sys/kernel/random/boot_id)"
echo "uptime=$(cut -d. -f1 /proc/uptime)"
echo "complete=$(getprop sys.boot_completed)"
echo "zygote=$(getprop init.svc.zygote)"
echo "system_server=$(pidof system_server 2>/dev/null)"
echo "launch=$(cat "$C/framework.launch" 2>/dev/null)"
echo "state=$(cat "$C/state" 2>/dev/null)"
echo "deadline=$(cat "$C/framework.deadline" 2>/dev/null)"
echo "fault=$(cat "$C/stock.owner.fault" 2>/dev/null)"
echo "heartbeat=$(cat "$C/stock.owner.heartbeat" 2>/dev/null)"
if [ -f "$S/session/ready" ]; then echo ready=1; else echo ready=0; fi
if [ -f "$S/session/stock.setup-ready" ]; then echo board_hint=1; else echo board_hint=0; fi
if [ "$#" = 3 ] && exact_prestop_return "$S" "$1" "$2"; then echo early_return=1; else echo early_return=0; fi
if [ -f "$S/data.consumed" ]; then echo data_consumed=1; else echo data_consumed=0; fi
echo "return_outcome=$(cat "$S/return.outcome" 2>/dev/null)"
# Optional, read-only panel/compositor observations, in the existing poll.
# Keep evidence even if the vendor service or exact layer is unavailable.
if [ "$#" = 3 ] && [ "$3" = observe ] &&
   ! grep -q -- '--sf-present' "$S/oneios_switch.sh" &&
   [ "$(cat "$C/framework.launch" 2>/dev/null)" = "$1" ] &&
   [ "$(cat /proc/sys/kernel/random/boot_id)" = "$2" ]; then
    now=$(cut -d. -f1 /proc/uptime)
    end=$(cat "$C/framework.deadline" 2>/dev/null)
    case "$end:$now" in *[!0-9:]*|:*|*:) ;; *)
      if [ "$((end-now))" -gt 6 ]; then
        dir="$S/launches/$1"
        file="$dir/sf-present.log"
        if [ -d "$dir" ] && [ ! -L "$dir" ] && [ ! -L "$file" ]; then
          umask 077
          panel=/sys/class/backlight/panel0-backlight
          read_num() {
            v=$(cat "$panel/$1" 2>/dev/null)
            case "$v" in ''|*[!0-9]*) printf 'NA';; *) printf '%s' "$v";; esac
          }
          ready=0
          [ ! -f "$S/session/ready" ] || ready=1
          printf 'PANEL_SAMPLE token=%s boot=%s uptime_s=%s ready=%s brightness=%s actual_brightness=%s max_brightness=%s bl_power=%s\n' \
            "$1" "$2" "$now" "$ready" "$(read_num brightness)" "$(read_num actual_brightness)" \
            "$(read_num max_brightness)" "$(read_num bl_power)" >> "$file"
          if [ "$ready" = 1 ]; then
            listed=$(timeout -k 1 2 dumpsys -t 1 SurfaceFlinger --list 2>/dev/null)
            list_rc=$?
            # BEGIN SF_EXACT_LAYER_SELECTION
            # One UI 9 --list emits RequestedLayerState{name z=N}, rather
            # than a bare layer name. Extract only the observed exact form.
            # Keep ambiguous matches unavailable. Never query other layers.
            # Normalize each input line exactly once. Strict grep below
            # filters nonmatching lines. Do not deduplicate real ambiguity.
            names=$(printf '%s\n' "$listed" | sed -E 's/^RequestedLayerState\{(OneiOS display( ?\(BLAST\))?(#[0-9]+)?) z=-?[0-9]+\}$/\1/')
            layer=$(printf '%s\n' "$names" | grep -E '^OneiOS display ?\(BLAST\)(#[0-9]+)?$')
            count=$(printf '%s\n' "$layer" | grep -c .)
            if [ "$count" = 0 ]; then
              layer=$(printf '%s\n' "$names" | grep -E '^OneiOS display(#[0-9]+)?$')
              count=$(printf '%s\n' "$layer" | grep -c .)
            fi
            # END SF_EXACT_LAYER_SELECTION
            printf 'SF_PROBE token=%s boot=%s uptime_s=%s list_rc=%s exact_matches=%s\n' \
              "$1" "$2" "$now" "$list_rc" "$count" >> "$file"
            if [ "$list_rc" = 0 ] && [ "$count" = 1 ]; then
              {
                printf 'SF_BEGIN token=%s boot=%s layer=%s\n' "$1" "$2" "$layer"
                timeout -k 1 2 dumpsys -t 1 SurfaceFlinger --latency "$layer" 2>/dev/null
                printf 'SF_END rc=%s\n' "$?"
              } >> "$file"
            else
              printf '%s\n' "$listed" | grep -iF 'oneios' |
                head -n 12 | cut -c 1-240 | sed 's/^/SF_LAYER_CANDIDATE /' >> "$file"
            fi
          fi
        fi
      fi ;;
    esac
fi
exit 0
'@
$Clock=[Diagnostics.Stopwatch]::StartNew()
# Host observation only: never extend the device's 180s deadline.
# After Android reports boot-complete, allow root manager/CE startup
# a bounded grace period before concluding evidence is inaccessible.
$Max=if($CollectOnly){150}else{540}
$RootGraceSeconds=120
$RootWaitSince=$null
$Recovered=$false
$EarlyReturn=$false
$NewBootObserved=$false
while($Clock.Elapsed.TotalSeconds -lt $Max){
    $ObserveMode=if($CollectOnly){'collect'}else{'observe'}
    $ObserveArgs=" $Token $SessionBoot $ObserveMode"
    $r=Capture 12 "shell -T `"su -c 'timeout -k 2 8 /system/bin/sh -s$ObserveArgs'`"" $Status 'status'
    $kv=@{}
    if($r.rc -eq 0){foreach($line in ($r.out -split '\r?\n')){if($line -match '^([a-z_]+)=(.*)$'){$kv[$Matches[1]]=$Matches[2]}}}
    if(!$kv.boot){
        $passive=Capture 8 "shell -T `"cat /proc/sys/kernel/random/boot_id; getprop sys.boot_completed; getprop init.svc.zygote`"" '' 'passive'
        $rows=@($passive.out.Trim() -split '\r?\n')
        $line="ADB/ROOT unavailable rc=$($r.rc)"
        if($passive.rc -eq 0 -and $rows.Count -ge 3 -and
            $rows[0] -cmatch '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' -and
            $rows[0] -ne $SessionBoot -and $rows[1] -eq '1' -and $rows[2] -eq 'running'){
            $NewBootObserved=$true
            [IO.File]::WriteAllText((Join-Path $Evidence 'post-reboot-no-root.txt'),$passive.out,$Utf8)
            if($null -eq $RootWaitSince){
                $RootWaitSince=$Clock.Elapsed.TotalSeconds
                Write-Warning 'New One UI boot observed. Waiting for existing root access; unlock One UI if needed. No new launch.'
            }
            $left=[Math]::Max(0,[int]($RootGraceSeconds-($Clock.Elapsed.TotalSeconds-$RootWaitSince)))
            $line="One UI boot complete; root access pending; grace=$($left)s"
        }
    }elseif($kv.launch -eq $Token){
        $left='?'
        if($kv.boot -eq $SessionBoot -and $kv.deadline -match '^\d+$' -and $kv.uptime -match '^\d+$'){$left=[Math]::Max(0,[long]$kv.deadline-[long]$kv.uptime)}
        $line="state=$($kv.state) board_hint=$($kv.board_hint) guest_ready=$($kv.ready) remaining=$($left)s fault=$($kv.fault) boot=$($kv.boot)"
        if($kv.boot -ne $SessionBoot -and $kv.complete -eq '1' -and $kv.zygote -eq 'running' -and $kv.system_server -match '^\d+$'){$Recovered=$true}
        elseif($kv.boot -eq $SessionBoot -and $kv.early_return -eq '1'){
            $EarlyReturn=$true
            $Recovered=$true
            $line += "; PRESTOP_RETURN=OBSERVED data_consumed=$($kv.data_consumed)"
        }
    }else{
        $line="Waiting for exact launch $Token (current=$($kv.launch))"
        if($kv.boot -ne $SessionBoot -and $kv.complete -eq '1'){
            if($kv.launch){throw 'SESSION_TOKEN_MISMATCH; unrelated logs not collected'}
            $NewBootObserved=$true
            if($null -eq $RootWaitSince){$RootWaitSince=$Clock.Elapsed.TotalSeconds}
            $line='New One UI boot observed; exact stage metadata not readable yet'
        }
    }
    $stamp=Get-Date -Format o
    [IO.File]::AppendAllText($Timeline,"$stamp $line`n$($r.out)$($r.err)`n",$Utf8)
    Write-Host "$stamp $line"
    if($Recovered){break}
    if($null -ne $RootWaitSince -and ($Clock.Elapsed.TotalSeconds-$RootWaitSince) -ge $RootGraceSeconds){break}
    Start-Sleep -Seconds 4
}
if(!$Recovered){
    if($NewBootObserved){throw "ONEUI_BOOT_OBSERVED_ROOT_OR_STAGE_UNAVAILABLE; restore existing root access then collect-only; original logs retained; no relaunch. Timeline=$Timeline"}
    throw "FOLLOW_TIMEOUT; original logs retained; no relaunch. Timeline=$Timeline"
}
if($EarlyReturn){Write-Host 'ONEUI_NEVER_STOPPED=OBSERVED; SAME_BOOT_PRESTOP_RETURN'}
else{Write-Host 'ONEUI_RECOVERED=OBSERVED'}
$Nonce=[guid]::NewGuid().ToString('N')
$Remote="/data/local/tmp/oneios-evidence.$Token.$Nonce"
$Collect=@'
set -eu
umask 077
token=$1
old=$2
nonce=$3
case "$token$nonce" in ''|*[!0-9a-f]*) exit 2 ;; esac
test "${#token}" = 32 && test "${#nonce}" = 32
test "$(id -u)" = 0
cd /data/adb/oneios-m3q-framework
# BEGIN EXACT_PRESTOP_RETURN
# Same-boot collection is not a completed guest run. Require the return
# script's exact early-return receipt and terminal launcher exit, not
# state=returned alone. Never use this path if Framework was stopped.
exact_prestop_return() (
    st=$1; tok=$2; original=$3
    case "$tok" in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#tok}" = 32 ] || return 1
    [ "$(cat /proc/sys/kernel/random/boot_id)" = "$original" ] &&
        [ "$(cat "$st/control/boot" 2>/dev/null)" = "$original" ] &&
        [ "$(cat "$st/control/framework.launch" 2>/dev/null)" = "$tok" ] &&
        [ "$(cat "$st/control/state" 2>/dev/null)" = returned ] &&
        [ ! -e "$st/control/stopped" ] && [ ! -L "$st/control/stopped" ] &&
        [ -f "$st/return.outcome" ] && [ ! -L "$st/return.outcome" ] &&
        grep -Eq '^inplace [0-9]+ One UI was never stopped$' "$st/return.outcome" &&
        [ "$(wc -l < "$st/return.outcome")" -eq 1 ] &&
        [ "$(getprop sys.boot_completed)" = 1 ] &&
        [ "$(getprop init.svc.zygote)" = running ] || return 1
    ss=$(pidof system_server 2>/dev/null) || return 1
    case "$ss" in ''|*[!0-9]*) return 1 ;; esac
    [ -z "$(pidof xnuhost oneios-stock-session oneios-display OneiOSDisplay 2>/dev/null || true)" ] || return 1
    receipt="$st/launches/$tok/exit"
    [ -f "$receipt" ] && [ ! -L "$receipt" ] || return 1
    rc=$(cat "$receipt") || return 1
    case "$rc" in ''|*[!0-9]*) return 1 ;; esac
    [ "${#rc}" -le 3 ] && [ "$rc" -le 255 ]
)
# END EXACT_PRESTOP_RETURN
# Serialize export with all switch/stage operations. Do not create a lock
# or change the stage. Fail if a new launch could race the collection.
test -f start.lock && test ! -L start.lock
exec 8<start.lock
flock -n 0 0<&8
test "$(cat control/framework.launch)" = "$token"
test "$(cat control/boot)" = "$old"
boot=$(cat /proc/sys/kernel/random/boot_id)
if [ "$boot" = "$old" ]; then
    exact_prestop_return "$PWD" "$token" "$old"
    return_kind=PRE_STOP_SAME_BOOT
else
    return_kind=REBOOT
fi
test "$(getprop sys.boot_completed)" = 1
test "$(getprop init.svc.zygote)" = running
test -n "$(pidof system_server)"
test -z "$(pidof xnuhost 2>/dev/null || true)"
test -z "$(pidof oneios-stock-session oneios-display OneiOSDisplay 2>/dev/null || true)"
dir="/data/local/tmp/oneios-evidence.$token.$nonce"
mkdir -m 700 "$dir"
archive="$dir/device-logs.tar"
set --
for f in \
 "launches/$token/switch.log" "launches/$token/exit" "launches/$token/sf-present.log" \
 session/xnuhost.log session/ready session/stock.setup-ready session/return.request \
 control/display.log control/boot control/state control/framework.launch \
 control/framework.mode control/framework.return control/framework.duration \
 control/framework.deadline control/framework.elapsed control/framework.takeover-confirmed \
 control/framework.cutoff control/framework.result control/stopped data.consumed \
 control/framework.stock-profile control/framework.stock-budget control/framework.perf-profile \
 control/framework.cpu-profile control/framework.interaction-profile control/framework.own-presence control/framework.edge-spill \
 control/stock.owner.heartbeat control/stock.owner.fault control/stock.roots \
 control/stock.startup-board-ready control/framework.guard control/framework.watcher \
 runtime.sha256 image.sha256 image.ids runtime.conf image.conf \
 stock-owner.log return.log return.outcome
do
    if [ -f "$f" ] && [ ! -L "$f" ]; then set -- "$@" "$f"; fi
done
test "$#" -gt 0
tar -cf "$archive" "$@"
tar -tf "$archive" >/dev/null
test "$(cat control/framework.launch)" = "$token"
test "$(cat /proc/sys/kernel/random/boot_id)" = "$boot"
hash=$(sha256sum "$archive" | cut -d' ' -f1)
size=$(stat -c %s "$archive")
chmod 600 "$archive"
chown 2000:2000 "$archive" "$dir"
printf 'ARCHIVE_SHA256=%s\nARCHIVE_BYTES=%s\n' "$hash" "$size"
echo "CURRENT_BOOT=$boot"
echo "SESSION_BOOT=$old"
echo "RETURN_KIND=$return_kind"
if [ -e data.consumed ] || [ -L data.consumed ]; then echo DATA_CONSUMED=YES; else echo DATA_CONSUMED=NO; fi
echo "RETURN_OUTCOME=$(cat return.outcome 2>/dev/null || true)"
echo "OWNER_FAULT=$(cat control/stock.owner.fault 2>/dev/null || true)"
# The legacy owner log is append-only across sessions. Do not report a
# prior owner's ACK for this launch. The paired xnuhost log is exact.
if grep -qF 'STOCK_GUEST_START=AUTHORIZED_BY_CONTROLLER' session/xnuhost.log 2>/dev/null; then
    echo CPU0_START=OBSERVED
fi
if awk -v tok="$token" -v old="$old" '
    $0=="STOCK_OWNER_SESSION_BEGIN token="tok" boot="old" profile=ui-v1" {active=1;next}
    /^STOCK_OWNER_SESSION_BEGIN / {active=0}
    active && /^STOCK_OWNER_GUEST_START=ACK$/ {ack=1}
    END {exit !ack}
' stock-owner.log 2>/dev/null; then echo CURRENT_OWNER_START=ACK; fi
if [ -f session/ready ]; then echo GUEST_READY=YES; else echo GUEST_READY=NO; fi
'@
$r=Capture 130 "shell -T `"su -c 'timeout -k 5 120 /system/bin/sh -s $Token $SessionBoot $Nonce'`"" $Collect 'collection'
Write-Host $r.out
if($r.err){Write-Host $r.err}
[IO.File]::WriteAllText((Join-Path $Evidence 'first-boot-summary.txt'),$r.out+$r.err,$Utf8)
if($r.rc -ne 0){throw "COLLECTION_FAILED=$($r.rc); original logs preserved"}
$Expected=[regex]::Match($r.out,'(?m)^ARCHIVE_SHA256=([a-f0-9]{64})\r?$').Groups[1].Value
$Bytes=[regex]::Match($r.out,'(?m)^ARCHIVE_BYTES=([0-9]+)\r?$').Groups[1].Value
if(!$Expected -or !$Bytes){throw 'Missing archive integrity receipt'}
$Archive=Join-Path $Evidence 'device-logs.tar'
$Partial="$Archive.partial"
$pull=Capture 130 "pull $Remote/device-logs.tar `"$Partial`"" '' 'pull'
if($pull.rc -ne 0){throw "ADB_PULL_FAILED=$($pull.rc); export retained at $Remote"}
if((Get-Item -LiteralPath $Partial).Length -ne [long]$Bytes -or (Get-FileHash -LiteralPath $Partial -Algorithm SHA256).Hash.ToLowerInvariant() -cne $Expected){throw "ARCHIVE_HASH_MISMATCH; export retained at $Remote"}
$members=@(& tar.exe -tf $Partial)
if($LASTEXITCODE -ne 0 -or $members -cnotcontains 'control/framework.launch'){throw "INVALID_TAR; export retained at $Remote"}
$actual=@(& tar.exe -xOf $Partial control/framework.launch)
if($LASTEXITCODE -ne 0 -or ($actual -join '').Trim() -cne $Token){throw 'ARCHIVE_TOKEN_MISMATCH'}
Move-Item -LiteralPath $Partial -Destination $Archive -Force
$cleanup=Capture 15 "shell rm -r $Remote" '' 'cleanup'
if($cleanup.rc -ne 0){Write-Warning "Export cleanup failed: $Remote"}
Write-Host "COLLECTION=PASS SHA256=$Expected"
$Report=Join-Path $Evidence 'frame-stall-report.json'
$Analyzer=Join-Path $Bundle 'sm8850-frame-stall-report.py'
function Try-Report {
    param([string]$Exe,[string]$ArgumentLine)
    try{
        $p=Start-Process -FilePath $Exe -ArgumentList $ArgumentLine -PassThru -NoNewWindow -RedirectStandardOutput (Join-Path $Evidence 'report.stdout') -RedirectStandardError (Join-Path $Evidence 'report.stderr')
        if(!$p.WaitForExit(30000)){$p.Kill();return $false}
        return ($p.ExitCode -eq 0 -and (Test-Path -LiteralPath $Report -PathType Leaf))
    }catch{return $false}
}
$Reported=$false
$Py=Get-Command python.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if($Py -and (Test-Path -LiteralPath $Analyzer)){
    $Reported=Try-Report $Py.Source "`"$Analyzer`" --archive `"$Archive`" --expected-launch $Token --output `"$Report`""
}
# The operator already has Arch WSL; use its Python for the offline
# report if native Python is absent or fails. ADB stays entirely Windows.
if(!$Reported -and $Analyzer -match '^C:\\Users\\Public\\' -and $Archive -match '^C:\\Users\\Public\\'){
    $Wsl=Get-Command wsl.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if($Wsl -and (Test-Path -LiteralPath $Analyzer)){
        $WA='/mnt/c/'+$Analyzer.Substring(3).Replace('\','/')
        $WT='/mnt/c/'+$Archive.Substring(3).Replace('\','/')
        $WR='/mnt/c/'+$Report.Substring(3).Replace('\','/')
        $Reported=Try-Report $Wsl.Source "-d archlinux -- python3 `"$WA`" --archive `"$WT`" --expected-launch $Token --output `"$WR`""
    }
}
if($Reported){Write-Host "FRAME_STALL_REPORT=$Report"}
else{Write-Warning 'FRAME_REPORT_UNAVAILABLE; raw archive verified and preserved'}
try{Set-Clipboard -Value $Archive;Write-Host 'CLIPBOARD=PASS'}catch{Write-Warning 'CLIPBOARD_UNAVAILABLE'}
Write-Host "EVIDENCE=$Archive"
# Open the verified local TAR in Explorer with the file selected.
# This is optional UI convenience; never invalidate collected evidence.
try {
    $Explorer=Join-Path $env:WINDIR 'explorer.exe'
    Start-Process -FilePath $Explorer -ArgumentList ('/select,"' + $Archive + '"')
    Write-Host 'EXPLORER_SELECT=REQUESTED'
} catch {Write-Warning "EXPLORER_SELECT_UNAVAILABLE: $_"}
# Windows ADB receipts may use CRLF. A bare CR is not an owner fault.
$faultReceipt=[regex]::Match($r.out,'(?m)^OWNER_FAULT=([^\r\n]*)\r?$')
if(!$faultReceipt.Success){Write-Warning 'SESSION_RESULT=OWNER_FAULT_RECEIPT_MISSING'}
elseif($faultReceipt.Groups[1].Value.Trim().Length -gt 0){Write-Warning 'SESSION_RESULT=OWNER_FAULT; guest boot NOT certified'}
elseif($r.out -match '(?m)^RETURN_KIND=PRE_STOP_SAME_BOOT\r?$'){Write-Warning 'SESSION_RESULT=PRE_STOP_RETURN; no guest boot; inspect switch.log and return.outcome'}
elseif($r.out -match '(?m)^GUEST_READY=YES\r?$'){Write-Host 'SESSION_RESULT=GUEST_READY_OBSERVED; inspect return and FPS evidence'}
else{Write-Warning 'SESSION_RESULT=GUEST_READY_NOT_OBSERVED'}
