#!/usr/bin/env pwsh
# Offline bundle-contract test from the actual 23-entry layout: the runtime metadata is the manifest-admitted
# oneios-runtime-*.runtime.json, not a runtime.json alias, and the kernelcache input is required only once present.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
$qualify = Join-Path $root 'deploy/sm8850-upstream/qualify.ps1'
$b = Join-Path ([IO.Path]::GetTempPath()) ('oneios-bundle-fixture-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $b | Out-Null
function Put([string]$rel, [string]$text = "fixture $rel`n") {
    $p = Join-Path $b $rel
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $p) | Out-Null
    Set-Content -LiteralPath $p -Value $text -NoNewline -Encoding utf8
}
function Manifest {
    $lines = @()
    Get-ChildItem -LiteralPath $b -Recurse -File | Where-Object Name -ne 'MANIFEST.sha256' | ForEach-Object {
        $rel = $_.FullName.Substring($b.Length + 1) -replace '\\','/'
        $lines += ('{0}  {1}' -f (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant(), $rel)
    }
    [IO.File]::WriteAllLines((Join-Path $b 'MANIFEST.sha256'), $lines)
}
$runtime = 'oneios-runtime-0.0.0-fixture-arm64'
Put "$runtime.runtime.json" '{"session_abi":1,"kernel":{"build_id":"fixture"}}'
Put "$runtime.tar.zst" 'runtime'
Put "$runtime.tar.zst.sha256" ((Get-FileHash -LiteralPath (Join-Path $b "$runtime.tar.zst") -Algorithm SHA256).Hash.ToLowerInvariant() + "  $runtime.tar.zst`n")
Put 'bin/oneios-tool-linux-x86_64' 'tool'
Put 'bin/adb-transport.sh' 'adapter'
Put 'session.conf' "session-mode=takeover`ndisplay=drm`nhz=60`n"
Put 'session.max' '180'
Put 'migrate-ahb1.sh' 'migration'
Put 'README.md' 'readme'
Put 'qualify.ps1' 'qualify'
Put 'scripts/oneios_root.sh' 'root'
Put 'scripts/oneios_switch.sh' 'switch'
Put 'scripts/oneios_return.sh' 'return'
Put 'kernel/kernel.kc' 'kc'
Put 'kernel/kernel.kc.hashes' 'hashes'
Put 'kernel/kernel.kc.prelink.json' 'prelink'
Put 'kb/reviewed.json' 'reviewed'
Put 'kb/pairs.json' 'pairs'
Put 'kb/stubs.json' 'stubs'
Put 'kb/lead.json' 'lead'
Put 'kb/user.json' 'user'
Put 'kb/profile.toml' 'profile'
Put 'kernel/kernel.kc.build.json' '{"inputs":{"kernelcache":{"sha256":"0000000000000000000000000000000000000000000000000000000000000000"}}}'
Manifest
$files = @(Get-ChildItem -LiteralPath $b -File -Recurse | Where-Object Name -ne 'MANIFEST.sha256')
if ($files.Count -ne 23) { throw "fixture layout has $($files.Count) files, expected 23 plus MANIFEST" }

$PSNativeCommandUseErrorActionPreference = $false
function Refused([string]$Reason) {
    $output = (& pwsh -NoProfile -File $qualify -Bundle $b -BundleSelfTest 2>&1 | Out-String)
    if ($LASTEXITCODE -eq 0 -or $output -notmatch $Reason) { throw "expected refusal ($Reason), got: $output" }
}
Refused 'kernelcache'
Write-Host 'ok 1: 23-entry layout is refused until the kernelcache input is present'

Put 'kb/kernelcache.macho' 'kernelcache'
$kcSha = (Get-FileHash -LiteralPath (Join-Path $b 'kb/kernelcache.macho') -Algorithm SHA256).Hash.ToLowerInvariant()
Put 'kb/kernelcache.sha256' "$kcSha`n"
Put 'kernel/kernel.kc.build.json' ('{"inputs":{"kernelcache":{"sha256":"' + $kcSha + '"}}}')
Manifest
$out = (& pwsh -NoProfile -File $qualify -Bundle $b -BundleSelfTest 2>&1 | Out-String)
if ($LASTEXITCODE -ne 0) { throw "admitted bundle failed: $out" }
if ($out -notmatch 'bundle self-test: 25 manifest entries; metadata oneios-runtime-0\.0\.0-fixture-arm64\.runtime\.json') {
    throw "unexpected bundle self-test output: $out"
}
Write-Host 'ok 2: the exact manifest-admitted runtime metadata and kernelcache are accepted'
Put 'scripts/oneios_switch.sh' 'key_event_stream() { :; }'
Manifest
Refused 'hardened key reader and matching switch script'
Write-Host 'ok 3: hardened switch without its helper is refused'
Put 'scripts/oneios-keyevent' 'helper'
Refused 'hardened key reader and matching switch script'
Write-Host 'ok 4: unadmitted helper is refused'
Manifest
$out = (& pwsh -NoProfile -File $qualify -Bundle $b -BundleSelfTest 2>&1 | Out-String)
if ($LASTEXITCODE -ne 0 -or $out -notmatch '26 manifest entries') { throw "paired fixture failed: $out" }
Write-Host 'ok 5: manifest-admitted switch and helper are accepted together'
Put 'scripts/oneios_switch.sh' 'legacy switch'
Manifest
Refused 'hardened key reader and matching switch script'
Write-Host 'ok 6: orphan helper with legacy switch is refused'
Remove-Item -LiteralPath $b -Recurse -Force
Write-Host 'BUNDLE_FIXTURE_TEST=PASS'
