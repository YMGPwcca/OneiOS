# Camera compatibility and capture verification

The V54 profile, guest provider and host bridge negotiate the exact size, rate,
transport and eligible lens group. They must not manufacture capabilities from
model names, Camera.app controls, a nominal FPS field, or camera IDs assumed to
be the same on different firmware. The runtime supports generic camera profiles;
S26 Ultra-specific policy is scoped to the calibrated model and matching guest.

## Photo, zoom and CameraUI

- Rear optical stops: 0.6× ultrawide, 1× wide, 3× tele and 5× supertele when
  the corresponding physical routes are known. Front is a separate camera;
  2× is a wide crop, not an additional physical sensor. Keep calibrated optical
  ratios independent of UI labels and attribute logical frames to the reported
  active physical member, never a guessed one.
- Ordinary Photo uses the processed YUV path by default on S26 Ultra. Keep
  the full-size still and optional sensor RAW path distinct from dedicated
  Video snapshots, which use the actual movie frame and PTS. A Bayer RAW16
  buffer cannot be relabeled as NV12 or advertised as Apple ProRAW. Sensor
  megapixel ratings do not establish output dimensions; the current dedicated
  still lane is bounded by 4096×3072. Laser AF is part of vendor focus, not an
  additional imaging role.
- CameraUI uses checked selectors, layouts and generated route evidence across
  iOS 27.x rather than fixed offsets or a single build ID. Preserve native
  settings/choice semantics, including PAL preferences; capability corrections
  may refuse an unsupported tuple but must not invent a capture rate. Keep the
  old guest's compatibility checks and rebuild matching profile and ISP when
  their contract changes. ABI checks are not handset proof on every 27.x build.

## Movie transport

- Legacy `SET_FPS`/fixed AE is not a recording-mode guarantee. Atomic named
  Video requests negotiate exact per-route FVM1 modes, and the selected tuple
  owns its rate until a fresh Start. Photo/legacy requests retain their still
  path. Unsupported mode/lens requests must fail without relabeling footage or
  silently switching to a different physical lens.
- S26 Ultra `ikernel-camera-private-video=1` enables only individually qualified
  PRIVATE logical rear-group tuples; target Video modes are HD30/60 and UHD30/60.
  All four require matching size/rate inventory, calibrated group and atomic
  PRIVATE acknowledgement. V2 carries the primary NV12 frame; the guest
  derives preview for the current layout. The retired opt-in companion probe
  is not needed for this path. Legacy peers retain primary V2 compatibility.
- The host encoder uses the guest's actual PTS and configured resolution/rate.
  The existing exact native UHD30/60 RAW1 helper path avoids excess input copies;
  preserve lease ownership and a single terminal result. Neither source metadata
  nor encoder delivery alone establishes the saved MOV's distinct frame rate.
- Ordinary 24/120 capability must be justified separately. A constrained high
  speed session is not the normal video route; no fabricated frame insertion,
  rate alias or UI label can establish 120 FPS. PAL options and preferences
  remain distinct from hardware capability and measured output.

## Evidence and acceptance

On SM-S948B with iOS 27.3 (24C69), the last pre-cleanup runs recorded H.264:
HD30 29.92 FPS, HD60 57.17 FPS (head 4a991a23); UHD30 29.00 FPS with 316
frames and clean encoder completion (f1074532); UHD60 40.67–42.66 FPS on the
same head. UHD60 is still under investigation. These are single-device samples,
not certification for all lens/mode combinations or iOS versions.

For each advertised tuple and lens, verify actual first frame and preview,
physical member, dimensions/rotation, zoom and stop/restart, snapshots, saved
MOV decoded frame count / elapsed PTS and interval outliers, repeated images
and audio continuity. Check `raw_tx_budget`, encoder finish errors and still
color range (chart/ramp); do not count camera/encoder queues as lost frames by
addition. Retain existing profiles on transient camera discovery failures.

Code owners: `oneios-fwprep` profile/inventory, `userland/camera-zoom` UI adapter,
`userland/ikernel-camera` provider and guest generator, `camera_link` host routing,
`runtime/bridges/camera` capture and `runtime/bridges/encoder` recording.
