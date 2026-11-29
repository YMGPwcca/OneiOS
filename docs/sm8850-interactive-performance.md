# SM8850 interactive-performance investigation — 2026-11-29

The observed 180 s Hot Path candidate booted, presented the guest, and returned to One UI, but **failed interactive performance**. Owner reports severe visible lag, not a smooth 60 FPS. Peak active-cadence statistics are not sustained/displayed FPS. Peak total posts/s: 39.60; median active cadence: 13.98 Hz; 77.78% active gaps over 16.67 ms. CFS throttled periods after guest-ready: 97.33%. Peak GPU blob service 96.94 ms, slow queue 118.96 ms, fence 79.66 ms, scanout copy 59.36 ms. These are observations, not a decomposition of the same frame.

## First backport

From akshaynexus/OneiOS@184908ec4287a53ccc848edbd1bde9a61b9a079a (2026-11-29): consume TOP -> GOVERNOR on retirement and release stale GPU-driven CPU boost at idle. The C port keeps our 0010 owned accepted-timestamp drain, tracked keepalive submits and existing thermal policy. A missing keepalive mapping or disabled hold does not leave CPU boost unbounded; failure to start the expiry thread leaves boost off. Policy and fake-KGSL regressions added. The existing 12-patch stack and the new patch were checked by exact hunk application against pinned Droid-VM/virglrenderer@7e17c8e814e963912fc1e4e737137a31b5efa027. Full native compilation, tests and device A/B remain required. No Android kernel change.

## Related work to evaluate before importing

- Musicalista/OneiOS-A56@c83b9cae30207d8256cdbf1ad6bb4d81405df8cd: 720x1560 @2x retains 360x780 logical points (vs 1080x2340 @3x). 55.6% fewer pixels; this is not proof of SM8850 GPU performance. Check touch mapping, display scaling, image geometry and boot arguments before making this selectable.
- akshaynexus/OneiOS: newer Metal2Vulkan-RT retention, age-gated trim and display-link fixes require porting to the actual legacy 624bab3 Metal payload or a separately validated guest add-on migration. Do not blindly mix shader/Metal ABI or switch the C runtime to Rust.
- YumikoHayamato/OneiOS@0d69b4ec7015c1dc0e209bf4a451ae3695c3ad58: native S25 Gunyah/crosvm path and panel timing work; no S26 access/compatibility proof. Clock-floor experiments are not evidence for increasing thermal limits.
- oosexgang/hakios-xnu-kernel@63fc2b4633bac3af8e57dadab9f5a8d4cb940438: hakios-metal direct AIR/Adreno PM4 path. A useful compiler/driver reference, not a drop-in KGSL driver or proof of A8xx support.
- denis0001-dev/OneiOS-S25-Ultra, SuperManzDev/OneiOS, NoNameBuilder/OneiOS, jonrazta89/OneiOS: additional portability, scheduler, stability and rendering references. Do not replace the tested owner/recovery policy with uncapped configurations.

Next code work: profile attribution of the serialized slow GPU lane, reuse live allocations rather than shorten cache lifetimes, audit copies and resolution, then investigate the zero-hit 0087 contiguous-fill predicate without weakening VM correctness. Use existing build, install, run and collection entry points. Keep the known working kernel and recovery artifacts. No claim that this first fix is sufficient for smooth 60 FPS.

## Refresh budget and reduced-render candidate

The same observed log reports a 60 Hz guest at 1080x2340 @3x, but the GPU policy default was 8333 us (120 Hz). Bind its default budget to the guest refresh rate (16667 us at 60 Hz), retaining real guest work-interval deadlines. This is a policy correction, not a higher clock or quota. The existing hot-path builder accepts explicit ONEIOS_HOTPATH_REUSE_GUEST=1 and ONEIOS_HOTPATH_RENDER_SCALE=2. It verifies the observed e1bc5e0 bundle, reconstructs and compares its previous switcher, reuses the exact guest kernel only when its source inputs and submodule are unchanged, and selects 720x1560 @2x only on explicit Edge 0. Default stays @3x. SurfaceControl already scales mismatched buffers and the input bridge exports the physical coordinate range for guest scaling. 2x reduces pixels and both full-copy byte counts by 55.6%, but may reduce sharpness; test native touch and surface scaling on the phone before accepting it. No new installer, no changed recovery or thermal policy. Native local CI and a separate operator-authorized staging decision are still required.
