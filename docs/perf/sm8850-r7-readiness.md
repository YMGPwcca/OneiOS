# SM8850 R7 — installed-control admission and staging readiness (prepared, not executed)

Status: R6 remains published at `perf/sm8850-stable60`. R7 is an offline
correction against the actual installed control; no phone, ADB, Framework
stop, staging, Data rearm, live admission, thermal/CPU policy, tracker or
default-branch change was performed.

## Published revisions

| Item | Value |
|---|---|
| R6 branch | `perf/sm8850-stable60` at `fed98c2d25c1445f521bc9155697f6765c4f02a7` |
| R6 code | `828a16cab6d3831b96837a9757397ccc9fe48007` |
| R6 compare | https://github.com/YMGPwcca/OneiOS/compare/e95d316c...fed98c2d |
| R7 branch | `r7/candidate-readiness` (final tip in handoff) |
| R7 base | `fed98c2d` |
| OneOS gitlink | `c9580d98040555d50cc3b805fbf870503b39a79f` |

## Actual installed control

Exported control: `/mnt/c/Users/Pwcca/Documents/oneios-physical-control/`.

| Item | Installed value |
|---|---|
| OneiOS source | `07c9b94932908d254e680149a3fb7f9d85b5e76c` |
| OneOS source | `8f94b9ad893a6ee9953130f30f118f56daa8bc29` |
| `oneios_switch.sh` | `d0a0455bcb0c8bfe313011bd224d4e1ad5b4b6e3172ab474abb2fd61eb585644` |
| `oneios_return.sh` | `34917de6f7a1186dc3aa7ffff8a032e296ca5d667137e29b192bff51000b2094` |
| `runtime.sha256` | `045c9be6ee82497e365d5cd00ea6df6226abd3833e7a6e6659e2675fd4fa4a4d` |
| `thermal.guard.manifest` | `74333d9d7c0ac6d8033e0d455b5d81b8abd168132dbec6e568e25c9907c49f2a` |
| Session boot | `45b20fa3-607a-45df-9947-e89af6917572` |
| Current boot | `72e4dc4a-951e-49a0-897a-f9746880db5b` |

The installed return script is byte-identical to OneOS `8f94b9ad`'s
`switcher/assets/oneios_return.sh`. The installed switcher is that revision
plus the performance-candidate pins and Edge cold-run/render changes; its
exported bytes are the candidate base.

Installed runtime six:

| Artifact | Installed SHA-256 |
|---|---|
| `xnuhost` | `aa338c9dad2384fb488626507f247c53b947c457623d9a4e4f172952682588c1` |
| `oneios-stock-session` | `7263a4cf54157b0b12d8d622c5ba6f8d424ddea97e9888b6e6c34d15b16086de` |
| `oneios-display` | `b670ddbc1d9fbcb02fe40e74553cff4ac73d939ea9cb64bbe9e4528a0f07a24c` |
| `oneios-display.dex` | `5a6d169ead908afbf98874b5b6ae4932c1c820c5bead0216533490057eddb479` |
| `liboneios-display.so` | `62728b9cbcbb1b16c7154abea4d90df3febb454bc4263c71afb10b523ba790c6` |
| `thermalctl` | `527a81c056f304e0e0b462cf008c3ab791f10acd5b8a7ada9b67df7b1c56208f` |

Image/guest:

| Item | Installed value |
|---|---|
| Guest | iOS 27.0.1, 24A446, iPhone18,2 |
| `kernel.kc` | `4cd9133d90fa77ef0eecdc4950fc05767d010628147f9cd698a3f6ba33ef558b` |
| `kernel.kc.gpuaddon` | `1972a69b91a74556eaa004b646f19118d9fd4f15c256e207c749eca12f70347c` |
| `kernel.kc.trustcache` | `cb2f306ab80cc12fbdbbdd14672367040600aacf5aeade7965ee04e781f6de88` |

The exported control records `edge-spill=0`, own-presence 1, CPU `default`.
The installed switch's admitted Edge path requires `stock-ui-v1`, 180 s,
`perf-frame`, cold-run 4 and 720x1560@2x; the saved export does not include
the stock/duration/perf files, so re-read them from the stage before a session.
The installed display DEX is the Edge-handoff artifact `5a6d169e…`, also the
installed runtime's dex. Do not downgrade to the old default profile.

`data.consumed` is present. Operator inventory: Android healthy, root
available, SELinux enforcing, no XNUHost process.

## Mixed candidate reconciliation

`refresh-stock-runtime` replaces only `xnuhost` and `oneios-stock-session`.
The candidate is therefore deliberately mixed:

| Artifact | Installed | R6 | Staged candidate |
|---|---|---|---|
| `xnuhost` | `aa338c9d…` | `ce4ba387…` | R6 `ce4ba387…` |
| `oneios-stock-session` | `7263a4cf…` | `eed7b40d…` | R6 `eed7b40d…` |
| `oneios-display` | `b670ddbc…` | `a3dcb3c8…` | installed `b670ddbc…` |
| `oneios-display.dex` | `5a6d169e…` | `5a6d169e…` | installed Edge `5a6d169e…` |
| `liboneios-display.so` | `62728b9c…` | `64fc1b10…` | installed `62728b9c…` |
| `thermalctl` | `527a81c0…` | `86c07590…` | installed `527a81c0…` |

This is a mixed staged configuration derived from the verified R6 package,
not installation of all six R6 binaries. It changes two pins only; the
default startup dex pin `44cc35c4…`, Edge panel pin `5a6d169e…`, guest kernel,
kernel collection, Metal driver and guest image stay unchanged.

Generated candidate switches:

| Selector | SHA-256 |
|---|---|
| OFF | `73e70872896a1d214535a196bf271994063e3217a8e2c3ce4fed4449870bdf06` |
| ON | `93ba6ae4a9a990ef50e3ec4009543f431896ceeee1c6d522836917f4da2956fa` |

The candidate startup receipt now contains `R6_CANDIDATE_ONEIOS=828a16ca…`,
`R6_CANDIDATE_ONEOS=c9580d98…`, the two R6 hashes, and the control switch
hash; it no longer claims the original control `xnuhost`/owner identities.
The selector startup line logs the exact fixed value.

## Admission and trusted staging

The canonical `framework_stock_startup_qualified()` six-artifact check is not
modified. The corrected generator produces an offline candidate receipt and
payload from the exported installed switch/return, with:

- exact control six in `previous-native.sha256` (bare names, verified from
  `stage/runtime/bin`);
- exact mixed six in `native.sha256` and `candidate-native.sha256` (bare
  names required by `framework-stage.sh`);
- `oneios_switch.sh`, `oneios_return.sh` (byte-identical installed return);
- R6 `xnuhost` and owner only under `native/`;
- `stage.sh`, `prepare.sh`, `bootstrap.sh`;
- `previous-switch.sha256`, `previous-return.sha256`,
  `previous-thermal.guard.manifest`, `previous-thermal.sha256`,
  `control-image.sha256`, `payload.sha256`.

`bootstrap.sh` creates a unique root-owned mode-0700 directory under
`/data/adb`, copies the adb-pushed payload there, sets the scripts and two
native binaries to 0700, verifies `payload.sha256`, and executes
`prepare.sh` from that trusted copy. The transaction is never run directly
from `/data/local/tmp`.

`prepare.sh` validates the complete incoming configuration and actual control
before writing: root/enforcing/identity/boot, Data consumed, image.ready,
Edge/stock/duration/perf controls, actual kernel/addon/trustcache hashes,
incoming owner/mode 0700 and script modes, payload, current six/switch/return
from their correct paths, exact native manifests, R6 markers, and the exact
image hashes. Only then does it run `refresh-stock-runtime`, which refreshes
the current-boot manifest, archives the prior runtime/scripts/manifest under
`.rollback`, and preserves all four display/thermal files. `.rollback` is
verified as a directory, not a regular file. No Data is rearmed and no guest
is launched.

## Control A first

Control A preserves all installed native/scripts and refreshes only the
boot-bound manifest through the same supported transaction. The control
payload builder is `scripts/phone/sm8850-r7-control-payload.py`; output is
`out/integration/r7-control` with `prepare.sh`, `stage.sh`, `bootstrap.sh` and
`payload.sha256`.

The next operator operation must be control A, not the R6 ON candidate.
Do not rearm Data, take over Framework or claim recovery qualification as part
of this operation.

## Boot manifest and prior return

`framework-stage.sh refresh-stock-runtime` is the supported refresh: it builds
a mode-0600 thermal manifest for the current boot from the actual CPU/GPU/DDR
junction zones, excludes `cpu-hw-trip-*`, requires healthy One UI/no guest/
consumed Data/prepared image, archives rollback, and never writes sysfs or
changes thermal policy. The installed manifest is stale for boot
`72e4dc4a…`; do not edit it directly or substitute the old `45b20fa3…` file.

The prior return is **not qualified**:

- `return.log`: `a framework recovery helper exited; returning to One UI`
- session state `running`, boot `45b20fa3…`
- `SM8850 reboot-only return: watcher ... no in-place watchdog handback`
- two `Terminated` lines
- `return.outcome`: `reboot-deadline-or-manual 1796145186 who=watcher reason=`
- `control__watchdog.phase`: `45b20fa3….20615.175617 TRANSFER_PENDING`

The source watcher checks `framework_recovery_ready` and
`framework.stoploop`; the export does not identify the exact missing helper.
This is a fault-triggered reboot return, not a normal deadline and not a clean
in-place return receipt. No further session archive is present in the export.
Recovery is not physically qualified.

## Read-only readiness command — not executed

Uses WSL for the repo script and Windows native `adb.exe` with Base64
`adb shell -n -T` transport; it does not pipe a script through WSL stdin.

```powershell
$repo='/tmp/oneios-upstream-ci.koWaCT/source'; $log=Join-Path $env:TEMP ('oneios-r7-readiness-' + (Get-Date -Format 'yyyyMMddTHHmmssZ') + '.log'); wsl.exe -d archlinux -- bash -lc "cd '$repo' && exec bash scripts/phone/sm8850-r7-readiness.sh" 2>&1 | Tee-Object -FilePath $log; $rc=$LASTEXITCODE; try { Get-Content -Raw $log | Set-Clipboard } catch {}; Write-Host "READINESS_LOG=$log"; Write-Host "READINESS_EXIT=$rc"
```

The probe checks actual switch/return/runtime/image identities, Edge profile,
current-boot manifest, stage-root return records, pseudo-trip exclusion, the
real 30 GiB + 64 MiB reserve, storage/thermal state, and explicitly reports
`RECOVERY_QUALIFIED=NO` unless a separately authorized recovery session
established it. It should currently report `READINESS=BLOCKED`.

## Next control operation — one copy-paste PowerShell 7 command

Host build (no phone):

```powershell
wsl.exe -d archlinux -- bash -lc "cd /tmp/oneios-upstream-ci.koWaCT/source && python3 scripts/phone/sm8850-r7-control-payload.py --output out/integration/r7-control"
```

Control A preparation, after separate authorization. It writes the stage and
refreshes the current-boot manifest only; it does not rearm or launch.

```powershell
$adb='C:\Users\Pwcca\AppData\Local\Android\Sdk\platform-tools\adb.exe'; wsl.exe -d archlinux -- rm -rf /mnt/c/Users/Pwcca/AppData/Local/Temp/oneios-r7-control; wsl.exe -d archlinux -- cp -a /tmp/oneios-upstream-ci.koWaCT/source/out/integration/r7-control /mnt/c/Users/Pwcca/AppData/Local/Temp/oneios-r7-control; & $adb push "$env:TEMP\oneios-r7-control" /data/local/tmp/; & $adb shell -n -T "su -c '/system/bin/sh /data/local/tmp/oneios-r7-control/bootstrap.sh'"
```

Recovery preflight after a successful control refresh (read-only):

```powershell
& 'C:\Users\Pwcca\AppData\Local\Android\Sdk\platform-tools\adb.exe' shell -n -T "su -c '/system/bin/sh /data/adb/oneios-m3q-framework/oneios_switch.sh --framework-check run 180 stock-ui-v1 perf-frame cpu-default own-presence-1 edge-spill-0'"
```

A full recovery/return qualification still requires the supported
`rearm-data` transaction from the existing benchmark seed and explicit 180 s
session tokens; it is separately authorized and is not part of this control
preparation.

## Candidate B/C after control A

Use `scripts/phone/sm8850-r6-candidate-receipt.py` with `--selector off|on`
`--payload`; the generated `bootstrap.sh` is the only staging entrypoint. The
R6 ON candidate is not installed automatically and C remains blocked until
the candidate switch is reviewed/installed.

## Verification

- Candidate receipt/payload tests: 11/11 PASS.
- Actual `prepare.sh` → `framework-stage.sh` host transaction fixture: 7/7
  PASS. The fixture executes the real prepare script and extracted native
  transaction with host-only path/UID/hash/install-stage seams. It covers
  success with exact final bytes and rollback, missing manifest, wrong hash,
  untrusted incoming, wrong permissions, incompatible helper, interruption
  after script publication, and interruption after runtime publication with
  the ready marker removed.
- Readiness tests: 3/3 PASS; shell syntax checks pass.
- No ADB command was executed for this R7 correction.
- R7 did not rerun the complete 13-lane integration suite; the R6 `ci-local`
  and recovery results remain separate from the 13 integration lanes.
