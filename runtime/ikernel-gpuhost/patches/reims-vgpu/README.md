# Reims overlays for Android

[iDroid PR 4215](https://github.com/tiann/iDroid/pull/4215) pins
[Reims e343e4c1](https://github.com/steelbrain/reims-vgpu/commit/e343e4c18365b9e0fcd17b6f6b4bdc8f9fa9fbf1).
The GPU builder enables Linux configuration sites for Android, applies all 56 patches
in [iDroid manifest order](https://github.com/tiann/iDroid/blob/409148180bd899feae6a7394d98bbe96addc552f/gpu/patches/reims-vgpu/series),
then the 32 numbered patches here, then the three
[userland patches](../../../../userland/metal/ikernel-patches/reims-vgpu).
The gaps in the numbering keep earlier patch references stable.

[0029](0029-android-require-hardware-metal.patch) handles automatic profiles with
`ONEIOS_REQUIRE_METAL=1`. Reims filters Vulkan candidates before selecting a
device and confirms hardware device creation to the GPU host through
`rvg_android_hardware_gpu_opened`. The GPU host checks that result during the
[startup handshake](../../PROTOCOL.md#automatic-profile-startup). The existing
Vulkan capabilities and queue requirements still apply. Build both components
with `oneios-tool build ikernel gpuhost gpu --gpu-parts sources,lib`.

| Previous OneiOS patch | Where the change now lives |
| --- | --- |
| [0008](https://github.com/akshaynexus/OneiOS/commit/94dbe309) | Manifest entry 20 tracks copied buffers in runs of sync chunks. It also preserves pending Managed range indices through a refused commit and retry. |
| [0009](https://github.com/akshaynexus/OneiOS/commit/28466cb0) | Manifest entry 21 delivers IOSurface shared-event notifications on the registered queue, including the listener tests. |
| [0010](https://github.com/akshaynexus/OneiOS/commit/217a6cfc) | Reims implements Main10 sampling and checks Metal's recorded bounds. The remaining local patch requires exactly two planes for format 505 and tests full-range BT.709 and malformed surfaces. |
| [0020](https://github.com/akshaynexus/OneiOS/commit/e3f99e25) | Reims already uses 64-bit allocation IDs throughout the pool and fault records, including an atomic 64-bit test allocator. It also uses the surface constructor and staging-region counters. |

Patches 0003 and 0013 retain KMS refresh and the per-draw transfer tag. Patches 0006 and
0007 preserve the guest queue count and the host's extra command-buffer slots for all priority
classes. Upstream thread initialization runs before OneiOS assigns `rgfx-*` names and CFS
priorities to Android control, queue and lane workers. The frame scheduler uses those names to
distinguish compositor work from shader compilation. Patches 0016 through 0019 and 0021
preserve Turnip heap reclamation and speculative compile limits alongside the new host memory
limit and wake-path scheduling hooks.

Patch [0022](0022-ios-preflight-private-xr-srgb-textures.patch) asks the host about
private, device-placed BGR10_XR_sRGB scratch images before allocating an object.
For a cached IOSurface that needs a storage image it checks both the backing
image and the alternate buffer view. Both must be refused before returning nil.
At this pin the heap query and standalone create share the same format conversion
gate. Revisit this check if dedicated images gain support independently of heaps.
Only explicit refusals are cached for creation. The key includes the descriptor
and the cache belongs to the device serializer.

Patch [0023](0023-ios-decode-xr-capture.patch) handles a refused single-plane
`w30r` wallpaper capture in SpringBoard. It reads the packed XR codes and
uses Metal2Vulkan's signed sRGB lookup values in a GPU compute pass, producing
a private half-float texture before filtering. The consumer's command buffer
orders this work after its earlier waits and writers. The shared surface is
still the source. A failed pipeline creation leaves the original refusal intact.

Patch [0024](0024-apply-queue-policy-after-decoder-hints.patch) keeps the
upstream decoder priority hint for untagged work. Tagged lanes apply the
queue priorities from 0007 after the hint, including on worker restart.

Patch [0025](0025-android-turn-the-direct-window.patch) turns the guest's
picture 90 or 270 degrees clockwise in the direct window's existing
full-viewport pass with turned texture coordinates, adding no pass, copy or CPU
work. The host sets the turn with `rvg_android_set_panel_turn` before it
creates the device, and the window's layout and the mode offered the guest
exchange their sides. Without a turn every path is as before.

Patch [0034](0034-android-bound-precompile-journal-queue.patch) bounds pending
pipeline-recording data, including the item being written, to 128 MiB.
Recording never waits for disk space in the queue; work that cannot be queued
can be recorded again on a later sighting. This does not limit the GPU driver's
compiler memory. Patch [0035](0035-android-ignore-empty-precompile-path.patch) treats an empty `REIMS_VGPU_PRECOMPILE` as disabled instead of using a directory
relative to the host's working directory. Patch [0036](0036-android-cancel-precompile-pool-wait.patch)
checks for `stop` while replay waits for guest graphics work to drain, polling at the existing
50 ms interval. Busy work does not skip an entry, and a queued `force` request
is left untouched. Tests cover persistent-busy cancellation and normal
busy-to-idle continuation. Patch [0037](0037-android-pace-poster-command-buffers.patch)
paces wallpaper poster command buffers at 30 fps. Patch
[0038](0038-android-adaptive-poster-pacing-replay-and-client-metrics.patch)
adds adaptive poster pacing, boot replay and per-client metrics. Patch
[0039](0039-keep-poster-pacing-off-service-and-clean-up-replay.patch) keeps paced jobs off the inline service path,
cleans up on replay cancellation and does not retry entries removed during the first pass.

Patch [0040](0040-android-selective-pipeline-warmup.patch) replaces journal-wide replay with one
request-scoped pass over the lower-case keys in `hot.list`, in listed order and deduplicated.
`REIMS_VGPU_WARMUP_ID` scopes the atomically replaced `progress.<id>` marker; the worker
stops admitting driver calls at `REIMS_VGPU_WARMUP_DEADLINE_NS` (absolute `CLOCK_MONOTONIC`
nanoseconds), while an in-flight call may finish and report an overrun. No request or list means
no replay. The terminal ACK only releases the boot wait; after it, the worker logs
`pipeline-warmup request=… key=… result=… overrun_ns=…` for each requested key
in a validated list, including keys whose entries were missing or unavailable. A partial replay
reports requested and loaded counts separately. For an A/B run,
verify that each required key says `made` and check `overrun_ns`; an ACK alone does not prove
any pipeline was made. Opt-in `REIMS_VGPU_PIPELINE_TRACE` writes monotonic `pipeline-trace` lines only for
singleton pipeline waits causally matched from object ID to journal key; `cache_scope=journal_file`
does not claim driver-cache state (`driver_cache=unknown`).

Patch [0041](0041-android-validate-warmup-and-report-driver-deferrals.patch)
checks each bounded library blob against the journal key before giving it to the
platform. A keyed wait is measured only when the lane actually enters the pending
pipeline's wait, excluding lane bookkeeping. Replay does not start a new finish
after the deadline. `deferred_driver` means Vulkan creation was deliberately
deferred (Android compute or render pressure); `deadline_before_finish` means
the handle was compiled but the separate finish missed admission. Neither counts
as `made`. Even `made` is not proof of a driver cache hit or a warm draw variant.

Patch 0003 of the [userland patches](../../../../userland/metal/ikernel-patches/reims-vgpu) keeps one
OneiOS choice on top of [iDroid #3422](https://github.com/tiann/iDroid/pull/3422). Upstream shows a
present once its writers are submitted to the GPU on every device. On Android, OneiOS does so
only where xnuhost sets `IKERNEL_QUEUE_DISPLAY=1`. Since the December 19 update it does on every
phone, unless `ikernel-features` has `-queued-present`. The upstream change replaces the earlier
OneiOS 0003, which queued window reads behind accepted GPU writers. The Rust GPU host now sends the
frame signal (`RgfxPresentSurfaceWait`), which the patch's own comment still calls unused. Patches 0013, 0016 and 0018 were rebased onto the 19 new
manifest entries, and 0017 merges one import line. The others needed fresh context only.

Source preparation from the iDroid ab9709aa pin produced tree `360128a9dc36742aa85f364e3ad8c3daf0426d2a`
after the manifest and `da97ad8c9d8fab8f788aee65d82845512cf8026b` after all 78 patches.
The 225b97ce pin adds eight manifest entries. Our patches apply unchanged, and all 87 end at tree
`9682cce0678d011060a02c8fac348ed2b3dd61dc`.
The replay checks source preparation only. See [GPU validation](../../../../docs/gpu.md)
for device results.

The December 21 manifest supplies both halves of [iDroid #4099](https://github.com/tiann/iDroid/pull/4099).
Reims entry 56 replaces local 0026, paired with Metal entry 90 in place of 0032.
0010 retains the Main10 two-plane checks and 0013 scopes the KMS transfer to the actual draw.
0027 checks the swapchain format suffix. 0028 verifies the host-memory fallback by checking
the copy and both directions of a blit. Host-tested with isolated Vulkan tests on Radeon, not booted.
