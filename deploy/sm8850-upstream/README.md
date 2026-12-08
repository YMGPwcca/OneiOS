# SM8850 qualification bundle and transaction

One bounded, noninteractive physical run of the upstream-first port on the Galaxy S26 Ultra. Architecture and pins:
[docs/sm8850-upstream-integration.md](../../docs/sm8850-upstream-integration.md).

## Build (WSL Arch)

```sh
deploy/sm8850-upstream/build-bundle.sh 0.0.0-sm8850
# out/sm8850-qual/bundle/:
#   oneios-runtime-0.0.0-sm8850-arm64.tar.zst (+ .sha256, .runtime.json; the metadata is resolved from MANIFEST)
#   bin/oneios-tool-linux-x86_64, bin/adb-transport.sh (WSL->Windows adb root transport)
#   scripts/oneios_root.sh, oneios_switch.sh (the deadline and thermal guard live here), oneios_return.sh
#   kernel/kernel.kc, kernel.kc.hashes, *.json   (when built here)
#   kb/                                          (the 24A446 prelink inputs and the receipt-bound kernelcache)
#   migrate-ahb1.sh, session.conf, session.max (180), qualify.ps1, README.md, MANIFEST.sha256
```

## What the transaction does

The installed AHB1 stage is `/data/adb/oneios-m3q-framework`. The transaction never modifies it.

1. Verifies the bundle, the device (`SM-S948B / m3q / SM8850`, fingerprint `S948BXXS4BZIG`), SELinux Enforcing,
   root, One UI booted with zygote/system_server, no guest, and battery below 45 C.
2. Pushes `migrate-ahb1.sh` to a shell-staging path, admits it into a root-owned 0700 directory after a SHA-256
   check, and runs **inventory**: AHB1 ownership, switch identity (`9f226c30…`), `image.conf` 24A446/format 1, the
   image-relative `image.sha256`/`image.ids` (24 files), `data.consumed`, the 8 GiB Data and identity files, and
   free space (private image + Data copy + 2 GiB).
3. **apply**: builds `/data/local/tmp/oneios.new.<token>`, copies every image file and Data privately, preserves
   the consumed-Data receipt unchanged, regenerates `image.ids` from the copied inodes, verifies every relative
   `image.sha256` entry and the Data hash, journals every path, renames the previous `/data/local/tmp/oneios` to
   `…pre-migration.<token>`, and publishes the new stage. An incomplete publish puts the previous stage back.
4. Installs the bundle's session scripts and runtime (root-owned, hash-admitted), the GPU add-on, the receipt-bound
   kernelcache through `kbinput`, the bundle kernel through `finish kernel`, `session.conf` and
   `config/session.max=180`; `phone image-check` runs before the switch.
5. Switches. The device-side watcher enforces the absolute 180 s deadline from kernel uptime, validates the
   boot/token-bound thermal heartbeat (pid, starttime, sensor identity, freshness) and writes
   `control/deadline.receipt` before requesting the return. The independent thermal guard runs outside
   xnuhost and requests the same return on the prior emergency envelope (90/95/95 C junction, 48/50/70 C
   battery/LRP/AP) or on a changed sensor identity or lost/stale/foreign-boot data. Neither extends the deadline.
6. Warmup 45 s is excluded. The 60 s measurement window is marked in the console and in `workload.txt`; the
   operator interacts (repeated scrolling/gestures) or `-Swipes` uses the unqualified evdev helper.
7. Return: in place, else the return's reboot failsafe and a verified One UI. Evidence, including partial evidence on
   failure, is written under `bundle/evidence/<UTC stamp>/` and the summary is copied to the Windows clipboard.

## Run (Windows PowerShell 7, native Windows adb)

```powershell
pwsh -File '\\wsl.localhost\archlinux\home\pwcca\projects\oneios-upstream\out\sm8850-qual\bundle\qualify.ps1' `
  -Bundle '\\wsl.localhost\archlinux\home\pwcca\projects\oneios-upstream\out\sm8850-qual\bundle' -Execute
```

`-Serial` defaults to `R5GL64LZ9HA`; it is passed to every `adb -s` and as `ANDROID_SERIAL` to `oneios-tool`. The
WSL tool drives `bin/adb-transport.sh`, which turns its root-script stdin call into a hash-admitted root-owned file
and leaves every other adb call unchanged. Every external command is bounded. Without `-Execute` it is a dry run.

Options: `-WarmupSeconds 45`, `-MeasureSeconds 60`, `-DeadlineSeconds 60..180` (return wait; the session cap stays
180), `-Swipes`, `-RollbackOnly -Execute` (return, then full migration rollback), `-MigrationToken` (the exact
journal when more than one candidate exists), `-EvidenceDir`.

## Evidence

| Fact | Log | Meaning |
|---|---|---|
| Guest flushes | `frame: 10 s:` | compositor cadence, not presentation |
| Queued | `KMS … queued` | frames handed to the DRM mailbox |
| Committed | `… committed` | successful atomic/page-flip ioctl |
| Completed | `… completed` | retired by a signalled fence or `DRM_EVENT_FLIP_COMPLETE`; **the only FPS numerator** |
| Replaced / stale / duplicate / failed fences | the same line | superseded buffers and unrelated or failed completion events |
| Completion interval | `interval p50/p95/p99` | completion-to-completion cadence |
| Window duration | `over N.N s` | the actual report window, not an assumed 10 s |
| Sustained completion cadence | `measure.json` | sum(completed) / sum(actual durations) over ≥80% of the expected windows |

`measure.json` also keeps queued/committed cadences, replaced, stale/duplicate/failed-fence events, the marked log
interval, boot/session binding and p50/p95/p99. The FPS sum covers only lines after the marked interactive interval
start, never the last N windows. A photon-level
claim needs a camera; KMS completion is software-confirmed presentation.

## Recovery and rollback

- Deadline: armed and read back before the framework stop; 180 s from kernel uptime; boot/token bound; independent of
  PC, USB, adb and guest health; receipt before return; no extension.
- Thermal: prior emergency envelope only; no clock/trip/governor writes; a missing, stale, foreign-boot or failed
  heartbeat, or a changed sensor identity, requests the return.
- Return: Gate A/B; failed or incomplete return ends in the reboot failsafe (verified `system_server` after reboot).
- With USB attached, use the app or ADB return; do **not** hold Volume Up + Volume Down on this device with USB connected.
- Hardware backstop: **Power + Volume Down** held until restart.
- `-RollbackOnly -Execute`: return, then the migration journal restores the previous `/data/local/tmp/oneios`; the
  migrated stage is preserved as `…failed.<token>`. AHB1 and its Data are never touched.

## Still unqualified

- Normal full-duration recovery and sustained interactive FPS. The physical thermal-abort return after guest boot is verified below.
- The emergency thermal thresholds are the prior envelope, not a new SM8850 calibration; changing them needs separate
  operator approval.
- Automated evdev swipe injection is unqualified; the default workload is operator interaction.

## SM8850 stock-clock resume baseline

For a bounded SM-S948B/m3q/SM8850 takeover, the switch snapshots One UI's clock limits and retains them rather than releasing Samsung's CPU limit or selecting hardware tops. The CPU cap uses the saved policy maxima; cap writes cannot relax a tighter live limit. Recovery restores the saved baseline. No native artifact, governor, thermal threshold or deadline changes. This is a conservative boot baseline, not a sustained FPS qualification. Kernel/vendor interactions and physical recovery still require device evidence.

The recovery wrapper waits for both result and outcome of the matching receipt, plus final Android health. An intermediate healthy framework with state `returning` is pending, not a recovery failure. A pre-guest verified return is recorded separately from full-session qualification.

Local targeted tests: `mksh app/switcher/tests/stock-clocks-test.sh` and `pwsh -NoProfile -File deploy/sm8850-upstream/tests/recovery-poll-test.ps1` (no phone). Do not rebuild or recopy the image merely to refresh these scripts.

### Physical stock-clock result (2026-12-07)

Session `27060.1796650492` on SM-S948B: stock CPU/GPU ceilings were retained through takeover, all eight vCPUs started, the guest reported ready and logged two 1440x3120 VirtIO-GPU scanouts. The independent guard returned at CPU 91.1 C (zone 27, `cpu-1-1-1`), with GPU/DDR 62.9 C. xnuhost exited 0 and the matched receipt verified in-place recovery, unchanged boot ID and healthy One UI. No confirmed KMS measurement window or sustained FPS was obtained. The CPU-cap helper read an empty state during the starting-to-running transition and exited; the transition now publishes by atomic rename. The next bounded qualification uses a fixed CPU ceiling at 80% of the admitted stock maximum, rounded down to an advertised frequency, refusing a missing OPP table or a floor above the target. GPU limits and emergency thresholds are unchanged. The 80% choice is a diagnostic boot-headroom experiment, not a calibrated thermal or performance optimum. Native artifacts and Data are not replaced.

### Graphics artifact alignment after physical session 13584.1796651280

The stock 80% CPU ceiling allowed 155.4 s of guest runtime and a verified normal in-place return. Keep that baseline. KMS completion occurred, but the marked interactive window contained no KMS reporting row. Metal's `NativeAdrenoMetal` was rejected by AMFI; stage 5 of the mount is not proof of GPU execution. The image-side addon and owner metadata were updated, but its legacy kernel trust-cache sidecar retained the AHB1 SHA-256. The upstream runtime fallback is a different path and requires `METAL_BOOT_ADDON=1` plus the matching package pair. The bundle builder now requires this upstream packaging option and verifies the actual archive pair before publishing the bundle. The existing deployment wrapper still supports an explicit image-side override; do not use it to replace the current stable stage until the binary audit has established the cause and the runtime-path transition is separately validated. `audit-graphics.py --self-test` tests the read-only parser. `audit-graphics.py --evidence DIR --bundle BUNDLE --build 24A446` compares the actual addon, independently derived CDHashes, target, owner manifest and parsed kernel trust-cache entries. It reports package manifest presence but does not claim guest trust or change any trust policy. No Data rearm or new native build is needed for the audit.

### Confirmed physical artifact mismatch and alignment

The read-only binary audit confirmed both actual add-on CDHashes match the declared 24A446 add-on but neither is present in the four-module legacy sidecar. The existing runtime manifest contains neither build-specific nor default boot-addon pair. `repack-runtime-addon.sh` reuses the exact original runtime payload and native build provenance, invokes the upstream package manifest/check/archive tool, and verifies every unchanged file record. `qualify.ps1 -Resume -Execute -AlignRuntimeAddon` verifies the legacy stage and the new local runtime, uses the upstream `phone stage runtime` transaction and then `phone addon --remove` with a preserved image override/record backup. It verifies the default runtime pair, unchanged kernel trustcache, no shadowing image override, image integrity and the original Data receipt. This mode exits without a switch. The next ordinary Resume uses the runtime's upstream loader path. No change to the guest's signature enforcement, original trustcache or Data. The original local runtime archive is retained for recovery. Native payload hashes do not change. Physical signature acceptance and GPU work are pending a subsequent bounded run. Do not run a simultaneous session or stage operation.

### Physical Metal success, performance not yet qualified (2026-12-07)

Session `22370.1796656021` selected `/data/runtime/kernel/gpuaddon`; two CDHashes joined the boot trust cache, signature and library validation succeeded, and guest timing recorded hundreds of GPU fence retirements. Operator in-place return was verified on the same boot. No thermal fault. Panel modeset was 1440x3120@120 even with guest hz=60. Last three KMS rows completed 271, 244, 220 over 10 s each; guest rates 31.2, 28.5, 26.6/s. The old 20 s measurement included 38 s of KMS rows and is not a qualified interval. The new host parser marks complete log lines at the device before the transfer, checks inode and generation, excludes the first row of each stream independently, reports wall/coverage, refuses over-duration or insufficient coverage, and returns null FPS when there is no valid sample. Guest rates use guest durations rather than KMS durations. Per-row interval percentiles are not aggregate latency. Keep the existing 80% CPU boot ceilings and thermal guard until CPU traces establish the bottleneck. No native build or device change is required to inspect the existing evidence.

### Recovery key reader busy-loop (2026-12-08)

The 4.972 s Perfetto sample for session 22370.1796656021 attributes 4,388.239 ms to PID 23352, `getevent -lq /dev/input/event13`, all on CPUs 6–7. It never enters a sleeping state in the observed scheduling rows. The separate short-lived `--keys-poll` children each use about 4 ms. AOSP getevent's poll loop can spin on HUP/ERR/NVAL without POLLIN; the actual Samsung descriptor fault is not proven. The OneOS integration pin adds an independent read-only native event stream that handles poll/read errors, backs off for one second before reopening, and resynchronizes after SYN_DROPPED. No event number is excluded; the independent key-state poll, chord timers, watcher, deadline, thermal guard and forced hardware reset remain unchanged.

`build-keyevent.sh OUT` runs the host helper self-test and builds just the Android arm64 helper with the NDK. `refresh-keyevent-bundle.sh OLD_BUNDLE NEW_BUNDLE` verifies the old manifest, replaces only the session script/helper and host wrapper/docs, and admits the new helper by hash. It does not rebuild XNUHost/Metal/kernel, copy Data, or touch the phone. `qualify.ps1` requires the helper and matching script together in the manifest, verifies the helper on installation, and backs up any old helper. Before any new live session, run the host tests, bundle self-test and ordinary admission checks; physical recovery and the performance delta remain unverified.

### Resume after removal of the original AHB1 (2026-12-08)

The completed migration journal records the exact consumed-Data receipt SHA-256. Ordinary Resume still requires the private migrated stage and previous-stage backup directory, the 8 GiB single-link Data file, unique-chip-id, receipt, healthy idle Android, and the existing image/kernel/runtime/Metal verification. When AHB1 exists its receipt must match the journal and the migrated receipt. When it is entirely absent, ordinary Resume requires an explicit `-MissingAhb1ReceiptSha256` matching the journal and current receipt. An invalid existing source, unsafe files, mismatched journal or missing pin fails closed. The initial Data image hash is historical; the running guest legitimately changes the copied Data. No AHB1 reconstruction, Data rearm, migration, or full Data rollback is implied. `-Resume` without `-Execute` now performs the actual read-only Resume preflight. Local test: `pwsh -NoProfile -File deploy/sm8850-upstream/tests/resume-provenance-test.ps1`.

### First hardened-reader live attempt (2026-12-09)

Session 17581.1796752566 installed and self-tested the admitted Android ARM64 reader. Its log reports event13 read/poll failure with a one-second retry backoff; the CPU delta remains unmeasured. The unchanged runtime and kernel reached guest readiness, then halted on CPU6 with an instruction fetch abort (PC 0xff000000, LR 0xff000000ff000000), xnuhost exit 4. The two pre-ready KMS rows contain 114 commits and zero confirmed completions. Metal signature and library validation succeeded; neither the KMS completion issue nor the panic's corruption source is established. Watcher-driven in-place Android recovery passed; the host's old startup poll incorrectly waited while state was returning. The host now terminates startup on a generation-bound returning receipt, recognizes a matching guest panic plus exit record, and leaves full recovery verification to the existing recovery poll. No native or recovery policy changes. Test: `pwsh -NoProfile -File deploy/sm8850-upstream/tests/startup-return-test.ps1`. Before any retry, preserve the existing Data store (the preceding backup did not complete) and symbolize the collected panic with the exact admitted kernel collection and, if available, the build-record-matched unprelinked kernel.

### Resume after watcher-driven guest exit

A completed watcher return need not have `session/return.request`. Resume tests this optional marker using an explicit shell result; absence is valid, while failed reads, unexpected output, non-regular files, dangling symlinks or missing session directory are refused. A present marker is allowed only in the returned state, and all other Android-health, provenance and artifact checks still apply. The state and keys/session files remain required. Local fixture: `pwsh -NoProfile -File deploy/sm8850-upstream/tests/resume-return-request-test.ps1` (WSL archlinux, no ADB). The post-panic Data backup has been verified and the exact kernel was symbolicated; the physical retry is still pending.
