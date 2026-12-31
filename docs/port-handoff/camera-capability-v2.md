# Camera compatibility and capture verification

The V54 profile, provider and host must agree on exact size, rate, transport
and eligible lens group. No model-name inference, guessed camera IDs or
nominal FPS fields establish hardware capability. See the
[capture bridge](../../runtime/bridges/camera/README.md) for negotiation,
logical rear-group discovery, PRIVATE probing and V2 transport.

## Photo and CameraUI

- Calibrated rear optics are 0.6×, 1×, 3× and 5×; Front is separate. A 2×
  crop is not a separate sensor, and laser AF belongs to vendor focus.
  Attribute logical frames to the reported physical member.
- S26 Ultra Photo defaults to processed YUV. A negotiated logical rear Photo
  session keeps preview and dedicated still output in one provider session,
  while the HAL selects the physical member and reports each captured lens.
  Separate V2 still descriptors share the bounded preview arena when negotiated;
  legacy physical Photo and RAW16 remain available. Video snapshots retain their
  movie frame and PTS. The 4096×3072 still bound is unchanged; no 24MP claim.
- The CameraUI adapter checks selectors, layouts and generated route evidence
  across 27.x. Preserve stock settings and PAL preferences; rebuild matching
  profile and ISP for contract changes. ABI checks do not certify all builds.

## Recording

- Atomic FVM1 Video starts own the exact requested tuple until a fresh Start.
  Fixed AE alone does not prove recorded FPS. Refuse unsupported size, rate or
  lens rather than relabeling footage or silently changing the optic.
- PRIVATE targets HD30/60 and UHD30/60 with individually qualified tuples,
  atomic acknowledgement and primary NV12 V2. The guest derives preview;
  older companion requests remain compatible with primary V2.
- Native UHD30/60 RAW1 avoids excess encoder input copies while preserving
  actual PTS, leases and one terminal result. Validate distinct saved MOV
  frames, not only source or encoder delivery.
- Normal 24 and constrained high-speed 120 require separate evidence. No
  inserted frames, rate aliases or native PAL labels establish their cadence.

## Acceptance

Stock S26 Ultra Photo trace (12MP, 2026-12-31): one logical camera session
configured once with 1920×1440 PRIVATE preview and 4000×3000 YUV/JPEG,
then saved four photos at 1×/0.6×/3×/5×, with respective capture members
56/58/52/54. Four RAW12 outputs were configured; this is neither a RAW16
nor a 24MP processed-still result. These Camera2 identifiers are evidence,
not direct-provider IDs. OneiOS logical Photo still requires a handset test
of the combined stream configuration, actual shutter member and uninterrupted
preview on zoom and capture.

Historical SM-S948B, iOS 27.3 (24C69), H.264: HD30 29.92 FPS, HD60 57.17 FPS
(4a991a23); UHD30 29.00 FPS/316 frames with clean finish and UHD60 40.67–42.66
FPS (f1074532). These are not all-lens or all-firmware qualification.

For each advertised tuple/lens verify first preview frame, actual physical
member, dimensions/rotation, zoom, Stop→Record and snapshots. Check decoded
MOV frame count / elapsed PTS, interval outliers, repetitions, audio continuity,
`raw_tx_budget`, finish errors and still color range using a chart/ramp. Do not
add queue counts to infer lost frames. Retain profiles on transient discovery failures.

Owners: fwprep (profile/inventory), camera-zoom (UI), ikernel-camera (provider),
camera_link (host), bridges/camera (capture), bridges/encoder (recording).
