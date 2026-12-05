# SM8850 R7 — installed-control admission and physical readiness (prepared, not executed)

Status: R6 remains published at `perf/sm8850-stable60`. R7 is an offline
correction against the actual installed control; no phone, ADB, Framework
stop, staging, Data rearm, live admission, thermal/CPU policy, tracker or
default-branch change was performed.

## Published R6 checkpoint

| Item | Value |
|---|---|
| Branch | `perf/sm8850-stable60` |
| Remote tip | `fed98c2d25c1445f521bc9155697f6765c4f02a7` |
| Code revision | `828a16cab6d3831b96837a9757397ccc9fe48007` |
| Remote tree | `08c7c4e6e971d704c6f021236bd8efba90fd20b6` |
| Compare | https://github.com/YMGPwcca/OneiOS/compare/e95d316c...fed98c2d |
| Runtime package | `d35394bb5630b4948ec68f6ee5485d6a7d254488382646774970ca0201142d04` |
| OneOS gitlink | `c9580d98040555d50cc3b805fbf870503b39a79f` |

R7's corrected source branch is published as `r7/candidate-readiness` from
`fed98c2d`; the final tip and compare URL are reported in the handoff.

## Actual installed control (read-only export)

Exported directory: `/mnt/c/Users/Pwcca/Documents/oneios-physical-control/`.

| Item | Installed value |
|---|---|
| OneiOS source revision | `07c9b94932908d254e680149a3fb7f9d85b5e76c` |
| OneOS source revision | `8f94b9ad893a6ee9953130f30f118f56daa8bc29` |
| `oneios_switch.sh` | 197,726 bytes, SHA-256 `d0a0455bcb0c8bfe313011bd224d4e1ad5b4b6e3172ab474abb2fd61eb585644` |
| `oneios_return.sh` | 57,208 bytes, SHA-256 `34917de6f7a1186dc3aa7ffff8a032e296ca5d667137e29b192bff51000b2094` |
| `runtime.sha256` | SHA-256 `045c9be6ee82497e365d5cd00ea6df6226abd3833e7a6e6659e2675fd4fa4a4d` |
| `thermal.guard.manifest` | SHA-256 `74333d9d7c0ac6d8033e0d455b5d81b8abd168132dbec6e568e25c9907c49f2a` |
| Manifest/session boot | `45b20fa3-607a-45df-9947-e89af6917572` |
| Current Android boot | `72e4dc4a-951e-49a0-897a-f9746880db5b` |

The return script is byte-identical to OneOS `8f94b9ad`'s
`switcher/assets/oneios_return.sh`. The exported switcher is that revision
plus the installed performance-candidate pins and Edge profile changes; its
exact exported bytes are the base for candidate generation below.

Runtime six actually staged:

| Artifact | Installed SHA-256 |
|---|---|
| `xnuhost` | `aa338c9dad2384fb488626507f247c53b947c457623d9a4e4f172952682588c1` |
| `oneios-stock-session` | `7263a4cf54157b0b12d8d622c5ba6f8d424ddea97e9888b6e6c34d15b16086de` |
| `oneios-display` | `b670ddbc1d9fbcb02fe40e74553cff4ac73d939ea9cb64bbe9e4528a0f07a24c` |
| `oneios-display.dex` | `5a6d169ead908afbf98874b5b6ae4932c1c820c5bead0216533490057eddb479` |
| `liboneios-display.so` | `62728b9cbcbb1b16c7154abea4d90df3febb454bc4263c71afb10b523ba790c6` |
| `thermalctl` | `527a81c056f304e0e0b462cf008c3ab791f10acd5b8a7ada9b67df7b1c56208f` |

Installed guest/image:

| Item | Installed value |
|---|---|
| Guest | iOS 27.0.1, 24A446, iPhone18,2, board v54ap |
| `image/kernel.kc` | `4cd9133d90fa77ef0eecdc4950fc05767d010628147f9cd698a3f6ba33ef558b` |
| `image/kernel.kc.gpuaddon` | `1972a69b91a74556eaa004b646f19118d9fd4f15c256e207c749eca12f70347c` |
| `image/kernel.kc.trustcache` | `cb2f306ab80cc12fbdbbdd14672367040600aacf5aeade7965ee04e781f6de88` |
| `image/manifest.json` | iOS 27.0.1 24A446 iPhone18,2 |

The exported control records the installed profile as **Edge spill 0**,
own-presence 1 and CPU profile `default`. The installed switch's admitted Edge
path requires `stock-ui-v1`, 180 s, `perf-frame`, cold-run 4 and
720x1560@2x; the saved export contains only the three control records above,
so `stock-profile`/`duration`/`perf-profile` must be re-read from the stage
before a session. The installed display DEX is the Edge-handoff artifact
`5a6d169e…`; it is also the installed runtime's dex. The startup pin block retains the default dex
`44cc35c4…`; with `edge-spill=0` the switcher admits the panel pin `5a6d169e…`
instead. Do not downgrade this to the old default profile.

`data.consumed` is present. No XNUHost process is running; Android is healthy,
root and SELinux Enforcing were reported by the operator.

## Six-file reconciliation with R6

| Artifact | Installed | R6 package | Change |
|---|---|---|---|
| `xnuhost` | `aa338c9d…` | `ce4ba387…` | replaced |
| `oneios-stock-session` | `7263a4cf…` | `eed7b40d…` | replaced |
| `oneios-display` | `b670ddbc…` | `a3dcb3c8…` | replaced |
| `oneios-display.dex` | `5a6d169e…` | `5a6d169e…` | identical |
| `liboneios-display.so` | `62728b9c…` | `64fc1b10…` | replaced |
| `thermalctl` | `527a81c0…` | `86c07590…` | replaced |

R6's runtime package is complete (22 files, format 1, session ABI 1, owner ABI
1, no kernel or Metal addon). The candidate changes five pins and preserves
the Edge dex; it does not substitute the R6 Metal addon, prelink or kernel.

## Candidate admission and rollback

`scripts/phone/sm8850-r6-candidate-receipt.py` reads the exported installed
switch/return (read-only), verifies their exact hashes, verifies the installed
runtime/image records and the complete R6 package, and generates:

- `oneios_switch.sh` — installed switch with exactly five runtime pins changed,
  the default startup dex pin and Edge panel pin preserved, and one fixed
  `ONEIOS_GPU_BLOB_PREP=0|1` assignment inserted before the inner exec;
- `oneios_return.sh` — byte-identical installed return script;
- `native/` six R6 artifacts, `stage.sh` and `prepare.sh` for the staging
  transaction;
- `previous-native.sha256`, `previous-switch.sha256`,
  `previous-return.sha256`, `control-image.sha256`, `candidate-native.sha256`;
- `candidate-admission.json` and `review.sha256`.

Generated under `out/integration/r7-candidate-corrected/`:

| Variant | Switch SHA-256 | Return SHA-256 |
|---|---|---|
| OFF | `ca4fcdf02e65998c605e48b1327f58cbb2e38bc0230eaa80ea4d6dfa2a6734fc` | `34917de6…` |
| ON | `21c5f3d1edafa6ea17981c25aecaaf221c921ce73c2068813fffb1b7d4272ffa` | `34917de6…` |

The receipt records the installed source revisions, actual six, Edge/guest
profile, image/kernel/driver/trustcache hashes, stale manifest/session boot,
and the prior helper-exit return as unqualified. It is **not live admission**
and does not change the canonical control check. Byte-identical rollback is
the exact installed six/switch/return/image set plus the transaction's
`.rollback` archive; the candidate changes no kernel, addon, trustcache or
guest image.

## Selector verdict

The canonical installed launcher still does not forward
`ONEIOS_GPU_BLOB_PREP`: the owner uses an explicit environment allowlist and
the inner bootstrap constructs a fixed environment. A canonical physical run
is therefore OFF (B). The generated candidate switch supplies one fixed
OFF/ON assignment and logs the exact value at startup; no arbitrary
environment is forwarded. C is blocked until that candidate switch is
separately reviewed and installed. OFF and ON use the same R6 runtime package.

## Boot-bound recovery manifest and recovery readiness

The installed `thermal.guard.manifest` belongs to boot `45b20fa3…`; the
current boot is `72e4dc4a…`. The existing supported refresh is
`framework-stage.sh refresh-stock-runtime` (also used by
`refresh-stock-display`/`refresh-stock-ui`): it calls `thermal_manifest_build`
to pin the current boot's actual CPU/GPU/DDR junction zones, writes mode 0600,
requires healthy One UI, no running XNUHost/display helper, consumed Data and
the prepared image, archives the prior runtime/scripts/manifest under
`.rollback`, and then runs the normal stock admission. It does not write sysfs,
change thermal policy, rearm Data or start a guest. No direct manifest edit or
old 45b manifest substitution is allowed.

`sm8850-r6-candidate-prepare.sh` performs this supported staging transaction
with the corrected candidate payload, then runs the read-only Edge preflight
`--framework-check run 180 stock-ui-v1 perf-frame cpu-default own-presence-1
edge-spill-0`. It does not rearm or launch. It is prepared, not executed.

Current recovery is **not qualified**: the exported return was triggered by
`a framework recovery helper exited`, not a normal deadline. The log records
session state `running`, a reboot-only return decision, and two `Terminated`
lines; the outcome is `reboot-deadline-or-manual` at `1796145186` (local
2026-12-02 00:13:06 +07) with `who=watcher reason=`. It is not an in-place
return or a successful normal deadline. The session boot differs from the
current boot, but that only shows a reboot happened at some point; no clean
return receipt exists. The export contains no further session archive. The
readiness probe therefore marks the prior return unqualified and requires a
separately authorized recovery session before claiming recovery readiness.

## Read-only operator command — not executed

Uses WSL only to run the repo script and **Windows native `adb.exe`** for the
device. It does not use USBIPD or Linux ADB. `$repo` must point to this
checkout.

```powershell
$repo='/tmp/oneios-upstream-ci.koWaCT/source'; $log=Join-Path $env:TEMP ('oneios-r7-readiness-' + (Get-Date -Format 'yyyyMMddTHHmmssZ') + '.log'); wsl.exe -d archlinux -- bash -lc "cd '$repo' && exec bash scripts/phone/sm8850-r7-readiness.sh" 2>&1 | Tee-Object -FilePath $log; $rc=$LASTEXITCODE; try { Get-Content -Raw $log | Set-Clipboard } catch {}; Write-Host "READINESS_LOG=$log"; Write-Host "READINESS_EXIT=$rc"
```

It prints `READINESS=PASS` only when the installed control hashes, Edge
profile, current-boot manifest, recovery evidence and storage/thermal checks
all pass. Given the stale manifest and helper-exit return it should currently
print `READINESS=BLOCKED`, not a fabricated pass.

## Next operator commands (not executed)

Host: generate the corrected ON payload and its exact rollback records.

```powershell
wsl.exe -d archlinux -- bash -lc "cd /tmp/oneios-upstream-ci.koWaCT/source && python3 scripts/phone/sm8850-r6-candidate-receipt.py --output out/integration/r7-candidate-corrected/payload-on --selector on --payload"
```

Windows native adb staging preparation (after separate authorization; this
writes the stage and refreshes the boot-bound manifest, but does not rearm Data
or launch a guest):

```powershell
$adb='C:\Users\Pwcca\AppData\Local\Android\Sdk\platform-tools\adb.exe'; $payload=(wsl.exe -d archlinux -- wslpath -w /tmp/oneios-upstream-ci.koWaCT/source/out/integration/r7-candidate-corrected/payload-on).Trim(); & $adb push $payload /data/local/tmp/; & $adb shell su -c '/system/bin/sh /data/local/tmp/payload-on/prepare.sh'
```

`prepare.sh` verifies the actual installed six, switch and return, refreshes
the manifest through the existing transaction, archives rollback, verifies
the candidate six, and runs the read-only Edge recovery preflight. Stop on any
refusal.

Recovery preflight after a successful prepare (still no rearm/launch):

```powershell
& 'C:\Users\Pwcca\AppData\Local\Android\Sdk\platform-tools\adb.exe' shell su -c '/system/bin/sh /data/adb/oneios-m3q-framework/oneios_switch.sh --framework-check run 180 stock-ui-v1 perf-frame cpu-default own-presence-1 edge-spill-0'
```

A full recovery/return qualification additionally requires the supported
`rearm-data` transaction (from the existing benchmark seed, not manual Data
deletion) and explicit 180 s session tokens; it is deliberately not included
here because the prior helper-exit return is unqualified and no rearm package
has been authorized. Do not substitute the retired 600 s runner.

## Verification

- Candidate receipt tests: 11/11 PASS, including installed switch/return
  hashes, actual six, Edge/guest preservation, five-pin replacement, OFF/ON
  same package, payload, rollback manifests including the old thermal
  manifest, the no-rearm prepare transaction, prior return classification,
  selector startup receipt and corrupted-input refusal.
- Readiness tests: 3/3 PASS; all shell syntax checks pass.
- R6 `ci-local.sh all` and recovery results remain as published; this R7
  correction did not rerun the 13-lane integration suite. The 13/13 package
  tests are package validation, not integration lanes.
- No ADB command was executed for this R7 correction.
