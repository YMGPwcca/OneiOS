# SM8850 native runtime checkpoint — 2026-12-15

Device: Galaxy S26 Ultra SM-S948B (m3q).
Guest: iOS 27.2.1 (24B156).
Native runtime baseline: 464a9aac0604b5e26dfa04c2ed9887b34193cc2c.

## Retained changes

- CRTC V3: host regression and physical forced-recovery test passed.
  Natural E2BIG recovery with rendered frames remains to be qualified.
- Thermal B1: scoped CPU boot ceilings, adaptive SoC caps,
  sensor validation and return coordination.
- Official A840 heap reclaim overlay 0016, from fe44a473.
  Activation verified; successful reclaim under stress is not established.

## Archived experiments (not active build overlays)

- Two compile workers: rejected. Memory spike remained and
  the guard returned because system memory was low.
- Compile diagnostic: temporary logging and time anchor.
- GPU 1 GHz: cap and restoration verified. Peak SoC 69.9 C;
  anonymous RSS 1988.3 MiB; weighted scanout 52.58 FPS.
  The session ended through the low-memory guard.

## Remaining work

- Adopt upstream pressure-aware speculative render deferral.
- Rebuild a matched native runtime and GPU driver set.
- Verify OOM, thermal control, sustained interactive frame pacing,
  hardware bridges, guest-data preservation and One UI recovery.
- Keep experimental patches out of active runtime patch directories.

This checkpoint is not a production release.
Raw phone logs, device serials, guest data and binary artifacts
are not included.
