#Requires -Version 7.0
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$Stage = '/data/local/tmp/oneios'
$qt = $null; $qe = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../qualify.ps1'), [ref]$qt, [ref]$qe)
if ($qe.Count) { throw ($qe | Out-String) }
$fn = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-ResumeProvenance'}, $true)
if (-not $fn) { throw 'missing production provenance function' }
. ([scriptblock]::Create($fn.Extent.Text))
function Fail([string]$m) { throw $m }
$tok='fixture-123'
$sha='a'*64
$bad='f'*64
$receipt='41e05a0e-7488-4005-a3a8-9dd7353d5b56 77c9fe9cc4d84f58b8cea2cbc601ab52'
$j = @"
token=$tok
boot=previous-boot
ahb1=/data/adb/oneios-m3q-framework
stage=$Stage
new=$Stage.new.$tok
old=$Stage.pre-migration.$tok
data_receipt_sha256=$sha
data_status=consumed-copy-not-rearmed
"@
function Check([string]$Name, [string]$Expected, [string]$Journal, [string]$Receipt, [string]$Hash,
    [string]$Source, [string]$SourceHash, [string]$Pin) {
    $out = ''
    try { $out = Get-ResumeProvenance $Journal $tok $Receipt $Hash $Source $SourceHash $Pin }
    catch {
        if ($Expected -eq 'refuse' -and $_ -match 'resume:') { Write-Host "ok: $Name"; return }
        throw
    }
    if ($Expected -eq 'refuse' -or $out -ne $Expected) { throw "FAIL: $Name result=$out" }
    Write-Host "ok: $Name"
}
Check 'original source and journal match' 'source-and-journal' $j $receipt $sha 'present' $sha ''
Check 'missing original with external pin' 'journal-and-operator-pin' $j $receipt $sha 'missing' '' $sha
Check 'missing original without pin' 'refuse' $j $receipt $sha 'missing' '' ''
Check 'wrong explicit pin' 'refuse' $j $receipt $sha 'missing' '' $bad
Check 'changed receipt even with pin' 'refuse' $j $receipt $bad 'missing' '' $bad
Check 'existing source mismatch even with pin' 'refuse' $j $receipt $sha 'present' $bad $sha
Check 'wrong migration token' 'refuse' ($j.Replace("token=$tok",'token=other')) $receipt $sha 'missing' '' $sha
Check 'wrong stage' 'refuse' ($j.Replace("stage=$Stage",'stage=/other')) $receipt $sha 'missing' '' $sha
Check 'wrong rollback path' 'refuse' ($j.Replace("old=$Stage.pre-migration.$tok",'old=/other')) $receipt $sha 'missing' '' $sha
Check 'duplicate journal key' 'refuse' ($j + [char]10 + "token=$tok") $receipt $sha 'missing' '' $sha
Check 'rearmed data status' 'refuse' ($j.Replace('consumed-copy-not-rearmed','rearmed')) $receipt $sha 'missing' '' $sha
Check 'malformed receipt' 'refuse' $j 'not-a-receipt' $sha 'missing' '' $sha
Check 'unrecognized source state' 'refuse' $j $receipt $sha 'unknown' '' $sha
# Exercise the real probe parser and production caller, including the same
# terminal LF stripping that Invoke-Bounded performs.
foreach ($name in 'ConvertFrom-ResumeProbe','Assert-ResumeProvenance') {
    $fn = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name}, $true)
    if (-not $fn) { throw "missing production function $name" }
    . ([scriptblock]::Create($fn.Extent.Text))
}
$frame = @(
    '@@RESUME_PROBE_BEGIN@@'
    "RECEIPT_SHA=$sha"
    "RECEIPT=$receipt"
    'SOURCE=missing'
    'SOURCE_SHA='
    '@@JOURNAL@@'
    $j
    ''
    '@@RESUME_PROBE_END@@'
) -join [char]10
foreach ($v in @($frame, $frame.Replace([string][char]10, ([string][char]13+[char]10)))) {
    $p = ConvertFrom-ResumeProbe $v.Trim()
    if ($p.Fields['RECEIPT_SHA'] -ne $sha -or $p.Fields['SOURCE_SHA'] -ne '') { throw 'probe fields parsed incorrectly' }
    if ((Get-ResumeProvenance $p.Journal $tok $p.Fields['RECEIPT'] $p.Fields['RECEIPT_SHA'] $p.Fields['SOURCE'] $p.Fields['SOURCE_SHA'] $sha) -ne 'journal-and-operator-pin') { throw 'probe provenance mismatch' }
}
Write-Host 'ok: complete LF and CRLF frames with trimmed terminal LF'
foreach ($v in @(
    $frame.Replace('@@JOURNAL@@','')
    $frame.Replace('@@JOURNAL@@', "@$Stage.migration.$tok@")
    $frame.Replace('@@RESUME_PROBE_END@@','')
    $frame.Replace('@@RESUME_PROBE_BEGIN@@','')
    ($frame + [char]10 + 'unexpected stderr')
    $frame.Replace('SOURCE=missing',('SOURCE=missing'+[char]10+'SOURCE=missing'))
    $frame.Replace('SOURCE_SHA=','OTHER=')
    $frame.Replace($j,'')
)) {
    $refused = $false
    try { $null = ConvertFrom-ResumeProbe $v.Trim() } catch { if ($_ -match 'resume:') { $refused = $true } else { throw } }
    if (-not $refused) { throw 'partial or malformed probe frame accepted' }
}
Write-Host 'ok: 8 incomplete, contaminated or malformed frames refused'
$MissingAhb1ReceiptSha256 = $sha
$script:probeText = ''
$script:saved = @{}
function Invoke-Root([string]$Command) {
    $script:probeText = $Command
    # Inspect the actual generated script, not just the canned response.
    $lines = @($Command -split '\r?\n')
    foreach ($line in @("S='$Stage'", "J='$Stage.migration.$tok'", "O='$Stage.pre-migration.$tok'", "echo '@@RESUME_PROBE_BEGIN@@'", "echo '@@JOURNAL@@'", "printf '\n@@RESUME_PROBE_END@@\n'")) {
        if (@($lines | Where-Object { $_ -ceq $line }).Count -ne 1) { throw "generated probe lost or changed assignment/marker: $line" }
    }
    if ($Command -match '__ONEIOS_PROBE_[A-Z_]+__' -or $Command.Contains("@$Stage.migration.$tok@")) { throw 'generated probe contains unresolved path or corrupted marker' }
    $frame.Trim()
}
function Save-Evidence([string]$Name,[string]$Text) { $script:saved[$Name] = $Text }
function Say([string]$Message) { Write-Host $Message }
Assert-ResumeProvenance $tok
if (-not $script:probeText.EndsWith([string][char]10) -or $script:probeText.Contains([char]13) -or $script:probeText -notmatch '@@RESUME_PROBE_END@@') { throw 'probe script not safely terminated' }
if ($script:saved['resume-provenance-probe.txt'] -match [regex]::Escape($receipt) -or $script:saved['resume-provenance-probe.txt'] -notmatch 'RECEIPT=<redacted>') { throw 'probe diagnostic did not redact receipt' }
if ($script:saved['resume-provenance.txt'] -notmatch 'verification=journal-and-operator-pin') { throw 'probe did not publish provenance' }
Write-Host 'ok: production caller preserves all rendered markers and paths, appends LF, verifies frame and publishes redacted evidence'
Write-Host 'RESUME_PROBE_TRANSPORT_TEST=PASS'
Write-Host 'RESUME_PROVENANCE_TEST=PASS'
