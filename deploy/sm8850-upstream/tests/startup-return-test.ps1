#Requires -Version 7.0
# The current-generation startup return classifier is read-only. It must
# not mistake the returning generation for a startup timeout or a stale
# ready/KMS row for a live measurement. No device or WSL access.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$qt=$null; $qe=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../qualify.ps1'),[ref]$qt,[ref]$qe)
if ($qe.Count) { throw ($qe | Out-String) }
$fn=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-StartupReturnReason'},$true)
if (-not $fn) { throw 'missing production startup return classifier' }
. ([scriptblock]::Create($fn.Extent.Text))
$boot='fixture-current-boot'; $tok='17581.1796752566'; $start=41970
$base=@{STATE='returning';RECEIPT='yes';RTOKEN=$tok;RSTART="$start";RBOOT=$boot;XNUHOST='23279';XEXIT='pid 23279 exit 4';PANIC='1';RESULT='';OUTCOME='';READY='yes';KMS='0'}
function Check([string]$Label,[hashtable]$Changes,[string]$Expected) {
    $s=$base.Clone()
    foreach ($k in $Changes.Keys) { $s[$k]=$Changes[$k] }
    $actual=Get-StartupReturnReason $s $tok $start $boot
    if ($actual -cne $Expected) { throw "FAIL: $Label expected=$Expected actual=$actual" }
    Write-Host "ok: $Label"
}
Check 'current guest panic while recovery pending' @{} 'GUEST_PANIC'
Check 'panic remains classified after return completes' @{STATE='returned';RESULT='inplace';OUTCOME='inplace'} 'GUEST_PANIC'
Check 'return without panic evidence' @{PANIC='0'} 'EARLY_RETURN'
Check 'exit record belongs to another pid' @{XEXIT='pid 999 exit 4'} 'EARLY_RETURN'
Check 'running is not a return' @{STATE='running'} ''
Check 'old token refused' @{RTOKEN='old'} ''
Check 'foreign boot refused' @{RBOOT='other'} ''
Check 'other generation start refused' @{RSTART='40000'} ''
Check 'missing receipt refused' @{RECEIPT='no'} ''
Check 'complete ordinary return' @{STATE='returned';PANIC='0';RESULT='inplace';OUTCOME='inplace'} 'RETURNED'
Write-Host 'STARTUP_RETURN_TEST=PASS'
