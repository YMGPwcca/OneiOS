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
Write-Host 'RESUME_PROVENANCE_TEST=PASS'
