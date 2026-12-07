#Requires -Version 7.0
# End-to-end production transaction test against a stateful fake ADB device. The fake adb executes the real device
# shell/migration/installer scripts inside a user-namespace chroot; the real qualify.ps1 functions drive it.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
$qualify = Join-Path $root 'deploy/sm8850-upstream/qualify.ps1'
$srcBundle = Join-Path $root 'out/sm8850-qual/bundle'
$temp = Join-Path $env:TEMP ('oneios-e2e-' + [guid]::NewGuid().ToString('N'))
$bundle = Join-Path $temp 'bundle'
New-Item -ItemType Directory -Force -Path $temp | Out-Null
Copy-Item -LiteralPath $srcBundle -Destination $bundle -Recurse
$runtimeJson = @(Get-ChildItem -LiteralPath $bundle -Filter '*.runtime.json')[0]
$manifest = Get-Content -LiteralPath $runtimeJson.FullName -Raw | ConvertFrom-Json
$wantBid = $manifest.kernel.build_id
$fake = '/home/pwcca/projects/oneios-upstream/deploy/sm8850-upstream/tests'
$prefix = "-d archlinux -- bash $fake/e2e-fake-adb.sh"
$common = @{
    Bundle = $bundle; Serial = 'e2e'; AdbPath = 'wsl.exe'; AdbPrefix = $prefix
    WslTool = "$fake/e2e-fake-tool.sh"; WslRepo = '/tmp/oneios-e2e/repo'
    DeadlineSeconds = 180; WarmupSeconds = 20; MeasureSeconds = 20
}

function Run-Tx([string]$label, [hashtable]$extra) {
    $cfg = Join-Path $temp ("tx-" + [guid]::NewGuid().ToString('N') + '.json')
    @{ common = $common; extra = $extra } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $cfg -Encoding utf8
    $wrapper = Join-Path $temp 'run-tx.ps1'
    $content = @"
`$o = Get-Content -LiteralPath '$cfg' -Raw | ConvertFrom-Json
`$c = @{}; `$o.common.PSObject.Properties | ForEach-Object { `$c[`$_.Name] = `$_.Value }
`$e = @{}; `$o.extra.PSObject.Properties | ForEach-Object { `$e[`$_.Name] = `$_.Value }
try { & '$qualify' @c @e } catch { Write-Host "transaction error: `$_"; exit 1 }
 exit 0
"@
    Set-Content -LiteralPath $wrapper -Value $content -Encoding utf8
    $out = & pwsh -NoProfile -ExecutionPolicy Bypass -File $wrapper 2>&1 | Out-String
    $code = $LASTEXITCODE
    Write-Host "--- $label (exit $code) ---"
    Write-Host $out
    [pscustomobject]@{ Code = $code; Text = $out }
}

& wsl.exe -d archlinux -- bash "$fake/e2e-setup.sh" | Out-Null
& wsl.exe -d archlinux -- bash -c "printf '%s' '$wantBid' > /tmp/oneios-e2e/wantbid"
& wsl.exe -d archlinux -- bash -c "rm -rf /tmp/oneios-e2e/bundle; cp -a /home/pwcca/projects/oneios-upstream/out/sm8850-qual/bundle /tmp/oneios-e2e/bundle" | Out-Null
$evidence = Join-Path $temp 'evidence-main'
$main = Run-Tx 'main transaction' @{ Execute = $true; EvidenceDir = $evidence }
if ($main.Code -ne 0) { throw "main transaction failed: $($main.Text)" }
$measure = Get-Content -LiteralPath (Join-Path $evidence 'measure.json') -Raw | ConvertFrom-Json
if ([math]::Abs($measure.CompletedFps - 60) -gt 0.1) { throw "measurement was $($measure.CompletedFps) FPS" }
$receipt = (& wsl.exe -d archlinux -- bash -c 'cat /tmp/oneios-e2e/device/data/local/tmp/oneios/control/deadline.receipt')
$rtext = $receipt -join "`n"
if ($rtext -notmatch 'result=inplace' -or $rtext -notmatch 'outcome=inplace ' -or $rtext -notmatch 'reason=operator-return') {
    throw "normal return receipt is not canonical: $rtext"
}
if ($rtext -match 'result=inplace inplace') { throw "receipt result still embeds the outcome: $rtext" }
Write-Host 'ok 1: bundle admission -> migration -> kernelcache/kernel -> switch -> 60 FPS -> return receipt'

# An inventory refusal happens before apply. The allocated token must not cause a rollback or a config restore.
& wsl.exe -d archlinux -- bash -c "chmod 0770 /tmp/oneios-e2e/device/data/adb/oneios-m3q-framework" | Out-Null
$invEvidence = Join-Path $temp 'evidence-inventory-failure'
$inv = Run-Tx 'inventory failure before apply' @{ Execute = $true; EvidenceDir = $invEvidence }
& wsl.exe -d archlinux -- bash -c "chmod 0700 /tmp/oneios-e2e/device/data/adb/oneios-m3q-framework" | Out-Null
if ($inv.Code -eq 0) { throw 'inventory failure was reported as success' }
if (Test-Path -LiteralPath (Join-Path $invEvidence 'conf-restore.txt')) { throw 'inventory failure restored unrelated session config' }
if (Test-Path -LiteralPath (Join-Path $invEvidence 'migration-rollback.txt')) { throw 'inventory failure attempted rollback without a journal' }
$invStage = & wsl.exe -d archlinux -- bash -c 'if [ -e /tmp/oneios-e2e/device/data/local/tmp/oneios/marker ]; then echo present; else echo absent; fi'
if (($invStage | Select-Object -Last 1).Trim() -ne 'absent') { throw 'inventory failure changed the active stage' }
Write-Host 'ok 2: inventory failure made no rollback or config change'

# A failed receipt validation while the guest is still active must leave the stage untouched.
& wsl.exe -d archlinux -- bash -c "echo badreceipt > /tmp/oneios-e2e/return-mode; echo running > /tmp/oneios-e2e/device/data/local/tmp/oneios/control/state" | Out-Null
$bad = Run-Tx 'rollback with a bad receipt' @{ RollbackOnly = $true; Execute = $true; EvidenceDir = (Join-Path $temp 'evidence-bad') }
if ($bad.Code -eq 0) { throw 'rollback succeeded after a failed receipt validation' }
$stageMarker = & wsl.exe -d archlinux -- bash -c 'if [ -e /tmp/oneios-e2e/device/data/local/tmp/oneios/marker ]; then echo present; else echo absent; fi'
if (($stageMarker | Select-Object -Last 1).Trim() -ne 'absent') { throw 'active stage was replaced after a bad receipt' }
Write-Host 'ok 3: failed return receipt left the active stage in place'

# A healthy returned device rolls the verified migration back.
& wsl.exe -d archlinux -- bash -c "echo normal > /tmp/oneios-e2e/return-mode; echo returned > /tmp/oneios-e2e/device/data/local/tmp/oneios/control/state" | Out-Null
$rollback = Run-Tx 'health-verified rollback' @{ RollbackOnly = $true; Execute = $true; EvidenceDir = (Join-Path $temp 'evidence-rollback') }
if ($rollback.Code -ne 0) { throw "rollback failed: $($rollback.Text)" }
$old = & wsl.exe -d archlinux -- bash -c 'cat /tmp/oneios-e2e/device/data/local/tmp/oneios/marker 2>/dev/null'
if (($old | Select-Object -Last 1).Trim() -ne 'old stage') { throw 'previous stage was not restored' }
Write-Host 'ok 4: health-verified rollback restored the previous stage'

# A failure after migration but before the switch must put the previous stage back.
New-Item -ItemType File -Path \\wsl.localhost\archlinux\tmp\oneios-e2e\fail-finish -Force | Out-Null
$pre = Run-Tx 'failure after migration before switch' @{ Execute = $true; EvidenceDir = (Join-Path $temp 'evidence-pre-switch') }
Remove-Item -LiteralPath \\wsl.localhost\archlinux\tmp\oneios-e2e\fail-finish -Force
if ($pre.Code -eq 0) { throw 'pre-switch failure was reported as success' }
$after = & wsl.exe -d archlinux -- bash -c 'cat /tmp/oneios-e2e/device/data/local/tmp/oneios/marker 2>/dev/null'
if (($after | Select-Object -Last 1).Trim() -ne 'old stage') { throw 'pre-switch failure did not restore the previous stage' }
Write-Host 'ok 5: pre-switch failure rolled the migration back'

# A thermal emergency before the guest starts must not warm up or measure, and must preserve its real reason.
& wsl.exe -d archlinux -- bash -c "printf 'thermal-early\n' > /tmp/oneios-e2e/switch-mode" | Out-Null
$thermalEvidence = Join-Path $temp 'evidence-thermal'
$thermal = Run-Tx 'thermal emergency before guest start' @{ Execute = $true; EvidenceDir = $thermalEvidence }
& wsl.exe -d archlinux -- bash -c "rm -f /tmp/oneios-e2e/switch-mode" | Out-Null
if ($thermal.Code -eq 0) { throw 'thermal abort was reported as success' }
if ($thermal.Text -match 'WARMUP:') { throw 'thermal abort started warmup' }
if ($thermal.Text -notmatch 'THERMAL_ABORT_BEFORE_GUEST_START') { throw "thermal classification missing: $($thermal.Text)" }
$thermalReceipt = (& wsl.exe -d archlinux -- bash -c 'cat /tmp/oneios-e2e/device/data/local/tmp/oneios/control/deadline.receipt') -join "`n"
if ($thermalReceipt -notmatch 'reason=thermal-emergency' -or $thermalReceipt -notmatch 'result=inplace') {
    throw "thermal receipt is not canonical: $thermalReceipt"
}
Write-Host 'ok 6: thermal abort before guest start was classified and its receipt reason preserved'

Remove-Item -LiteralPath $temp -Recurse -Force
Write-Host 'E2E_TRANSACTION_TEST=PASS'
