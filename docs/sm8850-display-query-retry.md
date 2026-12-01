# SM8850 QuartzCore display-query retry candidate (2026-12-01)

Status: preflight bytes verified on the user's WSL cache; not runtime-qualified.

Two RT sessions aborted chronod with the same QuartzCore stack after ASLR
normalization: query_displays -> ensure_displays -> CADisplay displays ->
UIScreen initialization -> SwiftUI/ChronoKit. The unslid return address
0x1844eaf10 follows the abort call at 0x1844eaf0c. The retry loop recognizes
0xfb294002 and -308, checks a 5s continuous-time deadline, and sleeps 500ms.
The register evidence is consistent with a retryable server error reaching
the deadline. It does not prove why the render server was late.

Exact locally verified input: iPhone18,2 / 24A446 shared cache UUID
77BC8C63-93DA-3E9B-BB9C-0BE2AF0C0E17. The stock Edge 0 switcher requests:
```
--set text-fixup=dyld_shared_cache_arm64e.01,40ea868,0090621e,0090661e
```
At unslid VA 0x1844ea868 this changes FMOV D0,#5.0 to FMOV D0,#20.0.
The original-byte check at page-in, the error set, the 500ms retry sleep
and abort remain. The file on disk is untouched. The switcher checks
build and exact SystemOS inventory before claiming Data. The requested
receipt alone is not proof that page-in applied the fixup.

Retain the physically observed 60Hz display DEX from the December 1
candidate. Restore 20ms CFS via the exact November 30 stock owner; the
source default is also restored to 20ms, with 10ms test API retained.
Keep the same RT pair, XNUHost, kernel, 720x1560@2x, 8 vCPUs,
thermal policy and independent 180s recovery deadline.

The previous owner is a deliberately reused binary, not rebuilt from
the current revision. Record its actual source revision separately.
New runtime package must use exact predecessor native inventory and
switcher hashes, the existing rollback-preserving refresh transaction
and separate Data rearm. Do not bypass failed thermal or ownership
checks. The December 1 ancestry mismatch/owner fault remains open.

Acceptance: observe the requested/applied byte fixup, chronod startup
without the repeat abort, working clock, improved time-to-interaction,
and clean return. Compare CFS/refresh/touch and report unexpected
regressions. Not a proven boot speed optimization, render correctness
fix, or production zero-copy implementation.
