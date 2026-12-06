# SM8850 qualification bundle and transaction

One bounded, noninteractive physical run of the upstream-first port on the Galaxy S26 Ultra. The architecture and
pins are in [docs/sm8850-upstream-integration.md](../../docs/sm8850-upstream-integration.md); this directory is the
operator side.

## Build the bundle (WSL Arch, this checkout)

```sh
deploy/sm8850-upstream/build-bundle.sh 0.0.0-sm8850
# -> out/sm8850-qual/bundle/
#    oneios-runtime-0.0.0-sm8850-arm64.tar.zst (+ .sha256, .runtime.json)
#    bin/oneios-tool-linux-x86_64
#    scripts/oneios_root.sh, oneios_switch.sh, oneios_return.sh   (the integration branch's app scripts)
#    kernel/kernel.kc, kernel.kc.hashes, *.json                   (when a hosted kernel was built here)
#    session.conf, qualify.ps1, README.md, MANIFEST.sha256
```

The runtime package is built from the checkout's commit; its `runtime.json` names the commit, session ABI 1 and the
files. The guest image set and its Data volume are **not** rebuilt here: the phone's already-qualified 24A446 set is
preserved. The transaction installs the integration branch's session scripts, stages the bundle's prelink inputs into
`$STAGE/kb` (the phone's Apple kernelcache stays its own), and, when the bundle carries a kernel, replaces the image's
kernel through upstream's `finish kernel` (the old set stays in `$STAGE/kernel.prev`), so the runtime, kernel and
Metal add-on are one generation. It refuses to switch if the runtime's kernel build id and the image's still disagree.

If the bundle also carries a Metal add-on (`out/metal`), the package builder includes it; without it the runtime says
so and the image composites on the CPU.

## Run (Windows, PowerShell 7, Windows adb)

Dry run first: verifies the bundle's SHA-256, the session config, the device identity (SM-S948B / m3q / SM8850 /
S948BXXS4BZIG), SELinux Enforcing, root, battery below 45 C — and changes nothing.

```powershell
pwsh -File qualify.ps1 -Bundle '\\wsl.localhost\archlinux\home\pwcca\projects\oneios-upstream\out\sm8850-qual\bundle' `
    -Serial '<adb serial>' -WslRepo '/home/pwcca/projects/oneios-upstream'
```

Then the same with `-Execute`. Options: `-Swipes` (fixed vertical swipe on `sec_touchscreen` during the measurement
window; untested until the first run), `-WarmupSeconds` (default 45), `-MeasureSeconds` (default 60),
`-DeadlineSeconds` (60–180, default 180 — the script never extends it), `-RollbackOnly`.

The transaction:

1. verifies the bundle and the device gates; stops before the first change on any failure;
2. records the current session config and status as evidence;
3. installs the integration branch's session scripts into `$STAGE` (the old copies are kept under
   `$STAGE/rollback/session-<stamp>`), unpacks the runtime in WSL and stages it with
   `oneios-tool phone stage runtime`;
4. pushes `session.conf` (`session-mode=takeover`, `display=drm`, `hz=60`, `scale=3`) and reads the effective values
   back;
5. installs the runtime's `kernel/gpuaddon` with its CDHashes (the previous add-on is saved first), then runs
   `phone image-check`, then `phone switch --version-code <installed app>`;
6. waits the warmup, samples `phone cpu`, waits the measurement window, saves `xnuhost.log` and `phone sums`;
7. asks for the in-place return; if it fails, waits for the return's reboot failsafe and verifies One UI is running;
8. restores the previous session config and writes everything under `bundle/evidence/<UTC stamp>/`.

## What the evidence means

| Fact | Where | What it does and does not prove |
|---|---|---|
| Guest flushes | `frame: 10 s: N guest frames (X/s)` | the compositor's flush cadence, not presentation |
| KMS submissions/completions | `display: 10 s: KMS N frames by atomic, ...` | frames the DRM backend committed; the last software-verifiable presentation step |
| Frames replaced before flip | the same line, `R replaced before their flip` | submissions superseded before a vblank; posting cadence, not unique frames |
| Sustained KMS fps | `measure.json` | `N` summed over the measured 10 s windows ÷ seconds; **not** a photon-level claim |
| CPU/thermal state | `cpu.txt`, `thermal:` lines in `xnuhost.log` | placement, uclamp, caps, case/SoC levels at the same time |
| GPU fences | `gpu:` lines in `xnuhost.log` | submission→retire latency, separate from display completion |

A photon-level claim needs a camera capture of the panel; the transaction does not make one.

## Recovery and rollback

- The switch arms its watcher, key readers, wake lock and the bounded `ONEIOS_RETURN_MAX` before it stops anything.
- The return's Gate A/B checks must pass for the in-place path; any failure reboots into One UI (its failsafe).
- Hardware backstop: **Power + Volume Down** held until the phone restarts.
- `-RollbackOnly -Execute` only asks for the return, verifies One UI and restores the saved config.
- The image set and the Data volume are not written by this transaction; the runtime and the session config are the
  only staged changes, and the config is restored.

## Still unqualified on this firmware

- The watchdog hand-off: `system_server` holds `/dev/watchdog`, the numbered node is `/dev/watchdog0`, the sysfs
  identity/timeout are unreadable and a magic close after the framework stop returned `EBUSY` (recorded in
  `docs/SM8850_WATCHDOG_ACCEPTANCE.md` of the fork). Upstream's feeder writes its magic close to the nodes
  `system_server` had open and retries every 2 s; whether that wins the race is what this run checks.
- The in-place return.
- The kernel's SoC trip semantics and any thermal threshold override; the port deliberately does not copy the
  S24/S25 rule.
