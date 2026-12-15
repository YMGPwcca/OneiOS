# S26 Ultra v0.1.90 host CI preparation

Base: OneiOS v0.1.90 with retained CRTC V3 and thermal B1.
Companion: OneOS 0.5.181 (310).

## Host reproducibility

- Use `bash runtime/ikernel/test-host.sh` for native host tests.
  The launcher raises only its own process soft descriptor limit
  when needed. Production fileport allocation is unchanged.
- The isolated insufficient-limit regression exercises the real
  high-descriptor allocation failure.
- Interface-list fixtures supply explicit baseband availability.
  Production callers retain the live baseband query and its
  short-circuit behavior.
- The XnuPrelink engine remains at
  `9b950f2e104da77f494e8f2735c6f044f0e4db4d`.
- The missing KB fixture is sourced independently from
  `UniXNU/XnuPrelink@e1b222b7403073fbfd79fedbcbbb2632a313abbd`,
  blob `21551d0e5aadc048aa8547fc0a6bf3d1cb37fccf`.
  The original reference checkout is not modified.

## Qualification boundary

These changes concern source integration and host test preparation.
They do not establish device qualification, OOM resolution,
thermal acceptance or a completed runtime/APK build.

The community 2 GiB overlay remains outside the active GPU series.
