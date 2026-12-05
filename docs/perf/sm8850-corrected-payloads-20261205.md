# SM8850 corrected A/B/C physical payloads — 2026-12-05

Status: host-side payloads prepared, not installed, not executed. Bases:

- OneiOS `f1611a0344ba81299bec91502bf307d893e5222f`
- OneOS `83f5a152db3ecefd8aa85822c30047425710f4ba`
- Exported Control A: OneiOS `07c9b94932908d254e680149a3fb7f9d85b5e76c`, OneOS `8f94b9ad893a6ee9953130f30f118f56daa8bc29`
- R6 package: `d35394bb5630b4948ec68f6ee5485d6a7d254488382646774970ca0201142d04`

The overlay is exactly the recovery receipt, `framework.elapsed`, and
session-scoped SurfaceFlinger collector corrections. It is spliced into the
reviewed Control A/R6 switch text; the canonical tree's different xnuhost and
stock-owner pins are never deployed. Return is the reviewed corrected variant
of the installed return.

## Payload paths

Generated under `out/integration/stable60-corrected-20261205/`:

| Variant | Path | Switch | Return | Review manifest |
|---|---|---|---|---|
| A | `A/` | `e9f5d0095db6bc72263b613094b5aed193a5e32d3e95b820b1983c0efdbb6973` | `b41568494187379611195ef3042d7abcdd6dbf9d6952d454d8cdc75acc5d5b22` | `fef439da8720dc26074ddc540b5b2319834b61e60f5c1965df6f2ce403caecad` |
| B | `B/` | `fabad5a633dc24cc793be2477d6b4fea846d86b4cdd741c70c0ac6a908f35d32` | `b41568494187379611195ef3042d7abcdd6dbf9d6952d454d8cdc75acc5d5b22` | `950fcc87b560dfc94913f6ad70c832c830ef58c469afceebfb8000367c26383a` |
| C | `C/` | `4fa78f8380090607d4e756d41923c7cb3581336819ff081af8a0911146924b83` | `b41568494187379611195ef3042d7abcdd6dbf9d6952d454d8cdc75acc5d5b22` | `b8eedcff01f9defc2a4e7234cc9bf362b6251a1c4a466e2354980b017be2720f` |

Corresponding `payload.sha256` values:

- A `87da7045f8517800704e75d9f78812fd1c38bfc8187213b963e0e72fca0161b6`
- B `1d31a0dce093d67ddc4a23ef5d96770400550167b8be9106c41090e8509c87b7`
- C `9a34e633acf4df390a2a524b8dcf84da80e128daacf8cb1412d9343cdf79a151`
- Root manifest `payloads.sha256` `85268355c35031e84e9a9bd6fd1c4f27b9514be169454d658713f5eb879a4004`

## Preservation and admission

A carries the six installed native identities unchanged in `admission.json`.
Its staging prepare copies all six from the live stage and refuses unless they
match. `previous-switch.sha256` and `previous-return.sha256` pin the installed
recovery files for rollback.

B/C are the existing R6 mixed native payloads: R6 `xnuhost`
`ce4ba387…` and stock owner `eed7b40d…`; installed display, Edge handoff DEX,
display library, thermalctl, kernel, GPU addon, trustcache and guest image are
unchanged. B selector is `ONEIOS_GPU_BLOB_PREP=0`; C is `=1`. The B/C switch
diff is exactly that selector line; native manifests and return are identical.
The canonical pins `edc22242…` and `aa0e102a…` are absent.

All variants keep stock-ui-v1, perf-frame, 180 s, Edge spill 0, own presence 1,
CPU profile default, and the same bounded recovery policy. A does not launch
the guest. B/C remain subject to separate staging and session authorization.

## Readiness classification

`sm8850-r7-readiness-phone.sh` now:

- treats a `reboot-*` outcome containing `reason=framework deadline reached`
  as deadline evidence, not a helper-exit failure;
- keeps `RECOVERY_QUALIFIED=NO` and reports the historical receipt as not
  strict/generation-bound;
- accepts only Control A base or corrected script hashes;
- distinguishes a manifest stale against the previous `control/boot` from an
  unrelated/current-boot mismatch;
- reports `READINESS=READY_FOR_EXPECTED_REFRESH` with
  `EXPECTED_BLOCKERS=THERMAL_MANIFEST_STALE_EXPECTED_REFRESH` when the only
  issue is the expected boot-bound refresh. Unexpected blockers remain
  `READINESS=BLOCKED`.

No full image hash is added to readiness; the existing kernel/addon/trustcache
and runtime-six checks remain bounded.

## Local verification

- Recovery lane with locally built mksh: **PASS**; mksh self-test `591 passed,
  3 ignored`; source commit `341752823184238dc9b2b0a22b48da984f25442d`,
  installed binary SHA-256 `650526c72a60803edad905aa8c02b7689029dc4adc1aa378b43397b287c54bbe`.
- Payload/A transaction tests: **3/3 PASS**.
- Readiness source tests: **3/3 PASS**; classification tests: **4/4 PASS**.
- Windows transaction contract: **2/2 PASS**; PowerShell parser: PASS.
- A `prepare.sh` preserves all six native files and exercises the supported
  staging path in a host fixture; B/C manifests verify with `sha256sum -c`.
- R6 receipt tests **11/11**, R6 transaction tests **7/7**.
- Full `scripts/ci-local.sh recovery` with `ONEOS_TEST_MKSH` set to the local
  build: **PASS**, including 168 journal crash cases, all key/watchdog
  variants, readiness classification, payload generation, A transaction,
  Windows transaction contract and R6 tests. Recovery report
  `out/recovery/phase3-20261205T163941Z.json` SHA-256
  `bc09ce1e3b44fa24bf25dc5bc6d781e5f1bdace0039cc5d86731d1e329d16e95`.

No phone, ADB execution, rearm, guest launch, B/C staging, or thermal/CPU
policy change was performed in this task.

## Next transaction — one PowerShell 7 command

It stages corrected A, runs the switch's explicit 20-second Framework-only
recovery smoke (mandatory reboot return), verifies the generation-bound
receipt, and collects a SHA256-checked Base64 TAR. It does not launch iOS,
rearm APFS, or stage B/C.

```powershell
wsl.exe -d archlinux -- bash -lc "cp /tmp/oneios-upstream-ci.koWaCT/source/scripts/phone/sm8850-stable60-recovery-windows.ps1 /mnt/c/Users/Pwcca/AppData/Local/Temp/oneios-stable60-recovery.ps1"; pwsh.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Users\Pwcca\AppData\Local\Temp\oneios-stable60-recovery.ps1"
```

The script uses Windows native `adb.exe`, no `Read-Host`, no WSL ADB server,
no USBIPD, and no stdin transport across Windows/WSL. Evidence is written
under `%TEMP%\oneios-stable60-recovery-<stamp>`.

## Remaining blockers

- A must be installed and smoke-tested physically before strict recovery can
  be claimed; the transaction above is prepared, not executed.
- B/C have corrected scripts but remain blocked on recovery qualification and
  separate owner authorization. C follows B.
- Historical Control A receipt remains historical evidence only.
- No physical FPS claim is made.
