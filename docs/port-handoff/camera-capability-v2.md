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
- S26 Ultra Photo defaults to processed YUV with dedicated still/RAW routing.
  Video snapshots use the movie frame and its PTS. The still lane is bounded
  by 4096×3072; Bayer RAW16 is neither NV12 nor Apple ProRAW.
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
