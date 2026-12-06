# SM8850 qualification bundle and transaction

One bounded, noninteractive physical run of the upstream-first port on the Galaxy S26 Ultra. Architecture and pins:
[docs/sm8850-upstream-integration.md](../../docs/sm8850-upstream-integration.md).

## Build (WSL Arch)

```sh
deploy/sm8850-upstream/build-bundle.sh 0.0.0-sm8850
# out/sm8850-qual/bundle/:
#   oneios-runtime-0.0.0-sm8850-arm64.tar.zst (+ .sha256, .runtime.json)
#   bin/oneios-tool-linux-x86_64
#   scripts/oneios_root.sh, oneios_switch.sh (the deadline and thermal guard live here), oneios_return.sh
#   kernel/kernel.kc, kernel.kc.hashes, *.json   (when built here)
#   kb/                                          (the 24A446 prelink inputs, not Apple's kernelcache)
#   migrate-ahb1.sh, session.conf, session.max (180), qualify.ps1, README.md, MANIFEST.sha256
```

## What the transaction does

The installed AHB1 stage is `/data/adb/oneios-m3q-framework`. The transaction never modifies it.

1. Verifies the bundle, the device (`SM-S948B / m3q / SM8850`, fingerprint `S948BXXS4BZIG`), SELinux Enforcing,
   root, One UI booted with zygote/system_server, no guest, and battery below 45 C.
2. Pushes `migrate-ahb1.sh` to a shell-staging path, admits it into a root-owned 0700 directory after a SHA-256
   check, and runs **inventory**: AHB1 ownership, switch identity (`9f226c30…`), `image.conf` 24A446/format 1, every
   `image.ids` inode/size/mtime, the sidecar hashes, Data size, free space (Data copy + 2 GiB).
3. **apply**: builds `/data/local/tmp/oneios.new.<token>`, hard-links the AHB1 image files (same filesystem; Data is
   copied, never shared), copies `data/data.img` and `unique-chip-id`, verifies every `image.sha256` entry and the
   Data hash, journals every path, renames the previous `/data/local/tmp/oneios` to
   `…pre-migration.<token>`, and publishes the new stage. A failed publish puts the previous stage back.
4. Installs the bundle's session scripts and runtime (root-owned, hash-admitted), the GPU add-on, the bundle kernel
   through `finish kernel`, `session.conf` and `config/session.max=180`; `phone image-check` runs before the switch.
5. Switches. The device-side watcher enforces the absolute 180 s deadline from kernel uptime, checks boot/token,
   and writes `control/deadline.receipt` before requesting the return. The independent thermal guard runs outside
   xnuhost and requests the same return on the prior emergency envelope (90/95/95 C junction, 48/50/70 C
   battery/LRP/AP) or on lost/stale/foreign-boot sensors. Neither extends the deadline.
6. Warmup 45 s is excluded. The 60 s measurement window is marked in the console and in `workload.txt`; the
   operator interacts (repeated scrolling/gestures) or `-Swipes` uses the unqualified evdev helper.
7. Return: in place, else the return's reboot failsafe and a verified One UI. Evidence, including partial evidence on
   failure, is written under `bundle/evidence/<UTC stamp>/` and the summary is copied to the Windows clipboard.

## Run (Windows PowerShell 7, native Windows adb)

```powershell
pwsh -File '\\wsl.localhost\archlinux\home\pwcca\projects\oneios-upstream\out\sm8850-qual\bundle\qualify.ps1' `
  -Bundle '\\wsl.localhost\archlinux\home\pwcca\projects\oneios-upstream\out\sm8850-qual\bundle' -Execute
```

`-Serial` defaults to `R5GL64LZ9HA`; it is passed to every `adb -s` and as `ANDROID_SERIAL` to `oneios-tool`. No
stdin crosses WSL/Windows; privileged commands use the base64 transport; every external command is bounded. Without
`-Execute` it is a dry run.

Options: `-WarmupSeconds 45`, `-MeasureSeconds 60`, `-DeadlineSeconds 60..180` (return wait; the session cap stays
180), `-Swipes`, `-RollbackOnly -Execute` (return, then full migration rollback), `-EvidenceDir`.

## Evidence

| Fact | Log | Meaning |
|---|---|---|
| Guest flushes | `frame: 10 s:` | compositor cadence, not presentation |
| Queued | `KMS … queued` | frames handed to the DRM mailbox |
| Committed | `… committed` | successful atomic/page-flip ioctl |
| Completed | `… completed` | retired by a signalled fence or `DRM_EVENT_FLIP_COMPLETE`; **the only FPS numerator** |
| Replaced / stale-dup | the same line | superseded buffers and unrelated completion events |
| Completion interval | `interval p50/p95/p99` | completion-to-completion cadence |
| Window duration | `over N.N s` | the actual report window, not an assumed 10 s |
| Sustained completion cadence | `measure.json` | sum(completed) / sum(actual durations) over ≥80% of the expected windows |

`measure.json` also keeps queued/committed cadences, replaced, stale/duplicate events and p50/p95/p99. A photon-level
claim needs a camera; KMS completion is software-confirmed presentation.

## Recovery and rollback

- Deadline: armed and read back before the framework stop; 180 s from kernel uptime; boot/token bound; independent of
  PC, USB, adb and guest health; receipt before return; no extension.
- Thermal: prior emergency envelope only; no clock/trip/governor writes; sensor loss or foreign boot fails closed.
- Return: Gate A/B; failed or incomplete return ends in the reboot failsafe (verified `system_server` after reboot).
- Hardware backstop: **Power + Volume Down** held until restart.
- `-RollbackOnly -Execute`: return, then the migration journal restores the previous `/data/local/tmp/oneios`; the
  migrated stage is preserved as `…failed.<token>`. AHB1 and its Data are never touched.

## Still unqualified

- Watchdog hand-off (`/dev/watchdog` held by `system_server`; magic close `EBUSY`) and the in-place return.
- The emergency thermal thresholds are the prior envelope, not a new SM8850 calibration; changing them needs separate
  operator approval.
- Automated evdev swipe injection is unqualified; the default workload is operator interaction.
