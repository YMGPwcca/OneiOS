#Requires -Version 7.0
# Load only production recovery functions through the PowerShell AST, not
# qualify.ps1's top-level deployment. No device or WSL access.
$ErrorActionPreference = 'Stop'
$qualify = Join-Path $PSScriptRoot '../qualify.ps1'
$parseTokens = $null; $parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($qualify, [ref]$parseTokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw ($parseErrors | Out-String) }
foreach ($name in 'Test-ReceiptText','Get-RecoveryDecision','Invoke-ReturnAndVerify') {
    $fn = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name}, $true)
    if (-not $fn) { throw "missing production function $name" }
    . ([scriptblock]::Create($fn.Extent.Text))
}
function Fail([string]$m) { throw $m }
function Say([string]$m) { Write-Host $m }
function Save-Evidence([string]$Name,[string]$Text) { Set-Content -LiteralPath (Join-Path $script:Evidence $Name) -Value $Text }
function Invoke-OneiosTool {
    param([string[]]$ToolArgs,[switch]$AllowFail,[int]$TimeoutSeconds)
    $script:asks++
    [pscustomobject]@{ Code=0; Text='no session is open: nothing to return from' }
}
$boot='11111111-2222-3333-4444-555555555555'
$next='aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
$token='22979.1796646810'
$partial = "boot=$boot`ntoken=$token`nstart=8298`nmax=180`nend=8305`nreason=thermal-emergency`nwatcher_pid=24401`nwatcher_birth=829850`nxnuhost_pid=unknown`nxnuhost_birth=unknown"
$inplace = "$partial`nresult=inplace`noutcome=inplace 1796646818 $boot"
$failsafe = "$partial`nresult=failsafe`noutcome=failsafe 1796646818 $boot"
function Snap([string]$State,[string]$BootNow,[string]$Receipt,[string]$Request='yes') {
    [pscustomobject]@{Fields=@{ STATE=$State;BOOT=$BootNow;TOKEN=$token;DBOOT=$boot;REQUEST=$Request;BOOT_COMPLETED='1';ZYGOTE='running';ZYGOTE_SECONDARY='running';ZYGOTE_NEXT='';SYSTEM_SERVER='27877';SELINUX='Enforcing';GUEST='';GUEST_STATUS='1' };Receipt=$Receipt}
}
function Get-RecoverySnapshot([int]$TimeoutSeconds) {
    $script:polls++
    if ($script:queue.Count) { $script:last=$script:queue.Dequeue() }
    $script:last
}
function Run-Case([string]$Label,[object[]]$Snapshots,[string]$Expected,[int]$Asks) {
    $script:queue=[Collections.Generic.Queue[object]]::new()
    foreach ($item in $Snapshots) { $script:queue.Enqueue($item) }
    $script:asks=0; $script:polls=0; $script:RecoveryVerified=$false; $script:ReturnDone=$false
    $actual=Invoke-ReturnAndVerify -ExpectedBoot $boot -ExpectedToken $token -TimeoutSeconds 8
    if ($actual -ne $Expected -or -not $script:RecoveryVerified -or $script:asks -ne $Asks -or $script:polls -lt $Snapshots.Count) { throw "FAIL: $Label ($actual, asks=$script:asks polls=$script:polls)" }
    Write-Host "ok: $Label"
}
$script:Evidence=Join-Path ([IO.Path]::GetTempPath()) ('oneios-recovery-poll-'+[guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $script:Evidence | Out-Null
try {
    Run-Case 'partial receipt and healthy Android are pending; wait for returned' @((Snap 'returning' $boot $partial),(Snap 'returning' $boot $inplace),(Snap 'returned' $boot $inplace)) 'in-place' 0
    Run-Case 'zero exit no-session is not recovery; wait for current receipt' @((Snap 'running' $boot '' 'no'),(Snap 'returning' $boot $partial),(Snap 'returned' $boot $inplace)) 'in-place' 1
    Run-Case 'failsafe requires changed boot and healthy Android' @((Snap 'returning' $boot $failsafe),(Snap 'returning' $next $failsafe)) 'reboot' 0
    if ((Get-RecoveryDecision (Snap 'returned' $boot ($inplace.Replace($token,'old.token'))) $boot $token 180) -ne 'pending') { throw 'stale receipt accepted' }
    if ((Get-RecoveryDecision (Snap 'returned' $next $inplace) $boot $token 180) -ne 'pending') { throw 'foreign boot accepted as inplace' }
    $bad=Snap 'returned' $boot ($inplace.Replace('outcome=inplace','outcome=failsafe'))
    $refused=$false
    try { $null=Get-RecoveryDecision $bad $boot $token 180 } catch { $refused=$true }
    if (-not $refused) { throw 'invalid final receipt accepted' }
    Write-Host 'ok: stale, wrong-boot and malformed receipts refused'
    Write-Host RECOVERY_POLL_TEST=PASS
} finally { Remove-Item -LiteralPath $script:Evidence -Recurse -Force }
