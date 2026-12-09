#Requires -Version 7.0
# Run the actual production shell in a private WSL fixture, never on a phone.
param([string]$WslDistro = 'archlinux')
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Set-StrictMode -Version Latest
$qt=$null; $qe=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../qualify.ps1'),[ref]$qt,[ref]$qe)
if ($qe.Count) { throw ($qe | Out-String) }
$fn=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Assert-ResumeReturnRequest'},$true)
if (-not $fn) { throw 'missing production return request probe' }
. ([scriptblock]::Create($fn.Extent.Text))
function Fail([string]$m) { throw $m }
function Shell([string]$Command) {
    $b64=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Command.Replace([string][char]13,'')+[char]10))
    $wrapper = "printf '%s' '$b64' | base64 -d | bash"
    $out = & wsl.exe -d $WslDistro -- bash -lc $wrapper 2>&1
    [pscustomobject]@{Code=$LASTEXITCODE;Text=($out -join [char]10).Trim()}
}
function Fixture([string]$Command) {
    $r=Shell $Command
    if ($r.Code -ne 0) { throw "fixture failure: $($r.Text)" }
    $r.Text
}
$Stage=Fixture 'umask 077; mktemp -d /tmp/oneios-return-request.XXXXXXXX'
if ($Stage -notmatch '^/tmp/oneios-return-request\.[A-Za-z0-9]+$') { throw "invalid fixture path: $Stage" }
$script:mode='shell'
function Invoke-Root([string]$Command) {
    if ($script:mode -eq 'transport-error') { throw 'adb transport failed (124)' }
    if ($script:mode -eq 'empty') { return '' }
    if ($script:mode -eq 'noise') { return "RETURN_REQUEST_ABSENT$([char]10)unexpected stderr" }
    $r=Shell $Command
    if ($r.Code -ne 0) { throw "adb shell failed ($($r.Code)): $($r.Text)" }
    $r.Text
}
function Check([string]$Label,[string]$State,[bool]$Pass,[string]$ErrorPattern='') {
    $caught=$null
    try { Assert-ResumeReturnRequest $State } catch { $caught=$_ }
    if ($Pass -and $caught) { throw "FAIL: $Label - $caught" }
    if (-not $Pass -and (-not $caught -or $caught.ToString() -notmatch $ErrorPattern)) { throw "FAIL: $Label - expected refusal $ErrorPattern, got $caught" }
    Write-Host "ok: $Label"
}
try {
    Fixture "mkdir -m 700 '$Stage/session'" | Out-Null
    Check 'watcher recovery without return.request' 'returned' $true
    Check 'absent marker in idle stage' 'idle' $true
    Fixture "printf 'old operator request\n' > '$Stage/session/return.request'" | Out-Null
    Check 'old request after completed return' 'returned' $true
    Check 'pending request not ignored' 'idle' $false 'return request is pending'
    Fixture ": > '$Stage/session/return.request'" | Out-Null
    Check 'empty request still marks a pending return' 'idle' $false 'return request is pending'
    Fixture "rm '$Stage/session/return.request'; ln -s missing '$Stage/session/return.request'" | Out-Null
    Check 'dangling symlink refused' 'returned' $false 'symlink'
    Fixture "rm '$Stage/session/return.request'; mkdir '$Stage/session/return.request'" | Out-Null
    Check 'directory refused' 'returned' $false 'not a regular file'
    Fixture "rmdir '$Stage/session/return.request' '$Stage/session'" | Out-Null
    Check 'missing session directory refused' 'returned' $false 'session directory missing or unsafe'
    $script:mode='transport-error'
    Check 'ADB timeout not treated as absence' 'returned' $false 'transport failed'
    $script:mode='empty'
    Check 'empty successful output refused' 'returned' $false 'unexpected return.request probe result'
    $script:mode='noise'
    Check 'contaminated output refused' 'returned' $false 'unexpected return.request probe result'
} finally {
    Fixture "rm -rf -- '$Stage'" | Out-Null
}
Write-Host 'RESUME_RETURN_REQUEST_TEST=PASS'
