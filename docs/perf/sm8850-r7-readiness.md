# SM8850 R7 — admission and selector readiness (prepared, not executed)

Status: R6 is published. R7 adds offline candidate admission and selector
review artifacts only. No phone, ADB, Framework stop, staging, re-arm, live
admission, thermal/CPU policy, tracker or default-branch change was made.

## Published R6 checkpoint

`perf/sm8850-stable60` was fast-forwarded from `e95d316c` to
`fed98c2d25c1445f521bc9155697f6765c4f02a7`.

| Item | Value |
|---|---|
| Code revision | `828a16cab6d3831b96837a9757397ccc9fe48007` |
| Docs/selector receipt tip | `fed98c2d25c1445f521bc9155697f6765c4f02a7` |
| Compare URL | https://github.com/YMGPwcca/OneiOS/compare/e95d316c...fed98c2d |
| Runtime package | `d35394bb5630b4948ec68f6ee5485d6a7d254488382646774970ca0201142d04` |
| Review bundle | `out/integration/r6-20261205/`, verified by its `review.sha256` |

The published R6 tree is unchanged by the R7 files; R7 work is on the local,
unpublished branch `r7/candidate-readiness` off `fed98c2d`.

## Candidate admission receipt

The canonical OneOS `c9580d98` check in
`app/switcher/assets/oneios_switch.sh` still pins the exact control six; it was
not edited. The offline generator
`scripts/phone/sm8850-r6-candidate-receipt.py` verifies the complete R6
runtime package and writes a separate candidate receipt, a candidate switch
with exact candidate pins, `candidate-native.sha256` and the control rollback
`previous-native.sha256`.

Control six (unchanged, restored by rollback):

| Artifact | SHA-256 |
|---|---|
| `xnuhost` | `edc22242ab58f625e78c651afa6a2390bc2eefcbbfbfa6097a1c9a64a0222c41` |
| `oneios-stock-session` | `aa0e102a00210a1d6a2100595e32d02f8df3701a6d241f11c098c7149ef08d0d` |
| `oneios-display` | `b670ddbc1d9fbcb02fe40e74553cff4ac73d939ea9cb64bbe9e4528a0f07a24c` |
| `oneios-display.dex` | `44cc35c41dfeeea389301cd01f54bbdc8813a1515565650af9887ea3f3e98ced` |
| `liboneios-display.so` | `62728b9cbcbb1b16c7154abea4d90df3febb454bc4263c71afb10b523ba790c6` |
| `thermalctl` | `527a81c056f304e0e0b462cf008c3ab791f10acd5b8a7ada9b67df7b1c56208f` |

Candidate six from the complete R6 package (all are candidate identities; the
canonical check was not widened):

| Artifact | SHA-256 |
|---|---|
| `xnuhost` | `ce4ba387298fd616d1654862278e96f7091490d8ebdced8e996bbac0adab2be4` |
| `oneios-stock-session` | `eed7b40dbc875f636cfbcfbcf7fac2ac5905c5b611e57c52b8f49fb9dba93349` |
| `oneios-display` | `a3dcb3c8d9ea539e5db90bb464ebcab8271a02ec57868dad1df763cac363b9e1` |
| `oneios-display.dex` | `5a6d169ead908afbf98874b5b6ae4932c1c820c5bead0216533490057eddb479` |
| `liboneios-display.so` | `64fc1b1071309f6dac020c7550c6bfbadee04422ae22256238e195703db7df58` |
| `thermalctl` | `86c0759041503e282f76103aebd1376bada35ab028ff21d5c806feb7de6f7fd3` |

The generator checks all 22 package members, package SHA, `format=1`,
`session_abi=1`, `kernel=null`, no Metal addon, the owner's
`SM8850_STOCK_OWNER_ABI=1` marker, and all six display/owner artifacts. It
writes receipts under `out/integration/r7-candidate/off` and `.../on`.

Candidate switch names:

| Selector | Switch SHA-256 |
|---|---|
| OFF | `136560433a7fd48468d258c85741835d940083723fb1b271a4bd5279806be872` |
| ON | `25bf767ffe71f402ad89694f2d475f1d81f8b8afb8c150aec590b58c90e2982c` |

Neither switch changes the runtime package. `previous-native.sha256` is the
exact control rollback set. This receipt is **not** live admission and does not
alter the existing control check.

## GPU selector trace verdict

The canonical path was inspected end to end:

| Layer | Observed |
|---|---|
| Root switch `--stock-owner` | `exec "$SO"` starts the owner; no selector handling |
| `oneios-stock-session` display env | explicit allowlist: PATH/HOME plus Android boot roots; no `ONEIOS_GPU_BLOB_PREP` |
| Owner inner launch | fixed `inner_env`: PATH/HOME, `ONEIOS_CAMERA=0`, control/token fields; no selector |
| Inner switch `--stock-inner` | reads profiles from `/data/control`; no `ONEIOS_GPU_BLOB_PREP` |
| `xnuhost` | `prepare_slow_blob()` reads `ONEIOS_GPU_BLOB_PREP`; absent/not `1`/`on` means OFF |

Verdict: the canonical R6 launcher does **not** forward the selector. A
physical R6 run with the canonical switch is always OFF (B), regardless of the
host shell's environment. C is not reachable through the canonical launcher.

The candidate switch generator adds exactly one fixed assignment immediately
before the inner `xnuhost` exec, logs the exact value to the session startup
receipt, and does not forward arbitrary environment. Missing selector input
defaults to OFF; invalid generator input is refused; the OFF and ON candidate
switches select the same runtime package. This is a separately reviewable
candidate switch, not a change to the published control switch. C remains
blocked until that candidate switch is reviewed and installed.

The separate Edge panel-handoff pin (`STOCK_PANEL_DEX_PIN`) is unchanged and
remains UNSET in this candidate. The runtime-only candidate is therefore for
the default stock profile, not the optional Edge display handoff; do not use an
Edge profile with this receipt until that pin is separately reviewed.

## Runtime-only configurations

All three keep the previously admitted kernel, control Metal driver and guest
image; the new Metal addon and new kernel are excluded.

| ID | Runtime | Selector | Kernel/driver/image |
|---|---|---|---|
| A | control six | not applicable | previous admitted stack |
| B | R6 candidate six | OFF | previous admitted stack |
| C | R6 candidate six | ON | previous admitted stack |

B and C use the same runtime package
`d35394bb5630b4948ec68f6ee5485d6a7d254488382646774970ca0201142d04`; only the
candidate switch differs. The non-loadable R6 prelink artifact and the R6
Metal addon are not used. The readiness probe checks the actual stage kernel
`6473ff…`, GPU addon `7ee342…` and trustcache `7b69…` against the admitted
control; a mismatch blocks.

## Read-only operator command

Not executed. Run only after explicit owner authorization. It reads device
identity, One UI health, root/SELinux, stage/runtime hashes, admitted
kernel/addon/trustcache, recovery records, Data consumption, storage, thermal
telemetry and candidate package identity. It does not stop Framework, stage,
re-arm Data, start a guest, alter admission or change thermal/CPU policy.

```powershell
$repo='/tmp/oneios-upstream-ci.koWaCT/source'; $log=Join-Path $env:TEMP ('oneios-r7-readiness-' + (Get-Date -Format 'yyyyMMddTHHmmssZ') + '.log'); wsl.exe -d archlinux -- bash -lc "cd '$repo' && exec bash scripts/phone/sm8850-r7-readiness.sh" 2>&1 | Tee-Object -FilePath $log; $rc=$LASTEXITCODE; try { Get-Content -Raw $log | Set-Clipboard } catch {}; Write-Host "READINESS_LOG=$log"; Write-Host "READINESS_EXIT=$rc"
```

The probe prints `READINESS=PASS` and
`RUNTIME_ONLY_PREFLIGHT=PASS_NO_LIVE_AUTHORIZATION` only after all checks;
otherwise it prints `READINESS=BLOCKED` and the exact blockers. `PROCEED` never
authorizes a session by itself. Use only the existing stock-managed 180 s
`stock-ui-v1` + `perf-frame` owner for any later separately authorized run;
the retired 600 s runner remains blocked by `LIVE_THERMAL_POLICY_READY=False`.

## Verification of R7 artifacts

- Candidate receipt tests: 7/7 PASS, including OFF/ON same-package identity,
  exact six pins, control rollback, canonical no-forwarding, selector startup
  receipt, invalid selector and corrupted package refusal.
- Readiness tests: 3/3 PASS; `bash -n` and `dash -n` clean.
- Candidate switch pins: all six candidate digests present once and no
  control digest remains; the canonical switch is read-only input.
- No ADB/phone command was executed for R7.
- R6 `ci-local.sh all 0.0.0-r6` PASS and recovery 48/48 cases were already
  recorded; R7 does not rerun the **13-lane integration suite**. The `13/13`
  package tests in the R6 CI log are package validation, not the 13 integration
  lanes.
