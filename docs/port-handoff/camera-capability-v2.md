# Camera: what a lens or recording option actually promises

This change starts at upstream `cb2f1d27`. It keeps camera routing in the V54
profile, guest provider, and host camera bridge. It does **not** infer a capture
mode from a Samsung model number or select a lens by changing Camera.app’s
private device-type enum. A normal file saved by the iOS Camera app is the
end-to-end test; a working viewfinder or a passing host test is not.

## Zoom and viewfinder

| User-facing control | Meaning |
| --- | --- |
| Wide / front | Separate routes. Front is not a member of the rear zoom group; a rear logical Android ID is not proof of a particular physical sensor. |
| Physical zoom stops | On S26 Ultra the rear controls are **0.6× ultrawide, 1× wide, 3× tele, 5× supertele** when those routes exist. Front is a separate camera, not a fifth rear stop. These are user-facing values, not measured focal lengths. The inventory keeps each lens’s optical ratio relative to wide separately; selecting a physical stop must not crop merely because its focal ratio differs from the label. Other devices keep their existing calibration or nominal fallback. |
| Zoom between optical stops | Crop from an eligible physical lens. A 2× crop of wide is not a new physical camera. A V54 telephoto port may contain both telephoto routes; keep their capabilities separate. |
| Fixed video format | A virtual device that allows free lens switching can publish only formats common to its members. An individually supported mode is not automatically a group mode. Do not switch the running stream to an unsupported lens or silently resize a different lens’s picture. |

Separate the `PrimaryScaler` (continuous preview frame) from the still output.
A 4:3 photo preview and a 16:9 recording are different requests. At a zoom
crossing, check the selected route **and** the framing on real pixels: use a
near/far target; look for aspect changes, stretched circles, mirrored or
rotated output, stale frames, or a black viewfinder following a rejected mode.
A logical Android camera ID may select a constituent sensor internally: a
role label alone does not prove which sensor captured a frame. Retain the
physical ID (or capture-result active physical ID on a logical route) for
claims about hardware. A role opening does not demonstrate that an iOS build
shows a button for that role.

**Camera UI on iOS 27.x.** The V54 profile supplies the lens roles and zoom
coordinates; the optional Camera.app adapter only maps compatible controls to
those coordinates. It does not create a physical lens or change the device
type. On an S26 Ultra the new adapter is selected using the target guest’s
iOS product version rather than a list of build numbers. It still has to
recognize the CameraUI interface, the layout passed to it, and the generated
rear profile. An unrecognized layout remains Apple’s, not a claim of working
native zoom on a new iOS release. The ordinary camera bridge and front camera
do not require this adapter. Older runtime packages without the new adapter
do not gain 27.x compatibility by updating the host tool alone.

**Current S26 Ultra normal Video policy (profile v10 + adapter v27.5).**
Offer **30 or 60 FPS only**, at the selected resolution and only if that
lens or group actually supports it. 24 and 120 are reserved for future Pro
Video work; they are not converted to 25, 30 or 60. The profile filters
static and measured inventory for every role, virtual device, Fig stream,
standby entry and named preset. Photo formats and the generic camera wire
protocol are unchanged. The S26 Ultra-only `iDroidNormalMovie30And60Only`
boolean also vetoes recognized, correctly typed normal-Video capability
getters in Camera.app, including UHD24 and UHD120. The adapter leaves
unknown/external devices and incompatible selectors alone. Changing the
host tool alone does not install the new picker adapter; the guest stamp
with both `s26-zoom-v10` and `camera-ui=v27.5` distinguishes the matching
pair. This is not proof that a given firmware drew the menu or recorded 60 FPS.

**PAL row (since profile v9 / adapter v27.2).** Publishing HD/4K presets does not
remove CameraUI's PAL group. The generated profile declares
`iDroidMoviePALSupported = false`. Only Camera.app reads the override: if the
two exact CameraUI-owned boolean getters for supported/enabled PAL Video
are present with the expected ABI, their effective answers are false. The
[24C69 CameraUI method inventory](https://ravel.dbg.re/binary?build=24C69&domain=dyld_cache&path=%2FSystem%2FLibrary%2FPrivateFrameworks%2FCameraUI.framework%2FCameraUI)
documents both instance methods on that build; no build number, private
format enum or code address selects the behavior. If either contract is
missing or has changed, both remain stock. Rebuild and stage the matching
Camera UI dylib and profile: the guest stamp identifies a verified new
dylib as `camera-ui=v27.2`; a v27.1 zoom-only dylib does not gain the
picker fix from the host tool. When consulted, each getter logs its first
query once; installation alone is not evidence the picker called it.
This does not write PAL preferences (including in Settings), switch a selected
format itself, or change the provider’s Slo-mo rates or the encoder. The
effective getters are Camera.app-wide; other controls in that app may also
consult them.
Check both opening the Video picker and reopening Camera with a previously
selected PAL mode on the target firmware; host tests are not a UI test.

**UHD60 eligibility (v27.3 camera UI dylib; not an iOS build pin).**
A stock Photo→Video request for 4K60 can arrive on a profile that only
publishes a lower UHD rate. Camera then logged that it had no preset or device
format, retained the Photo format, and rebuilt a failing movie graph.
The full native trace does not identify the internal failing graph edge.

The adapter now vetoes a stock UHD60 capability query only on a fully
recognized S26 Ultra side with no published UHD60 and a corroborated HD30
mode. It checks all generated physical/virtual groups and route inventories
independently for front and back. Partial, contradictory, newer or missing
declarations leave stock behavior intact. The specific front/back getters
stay independent; the per-device getter can additionally veto a recognized
built-in *rear virtual* type using CameraUI's own type conversion and AVFoundation's
named constants. Ambiguous Wide and external device types pass through. All
selectors and implementation owners are checked before use; there is no
private integer configuration, fixed address or persistent preference update.

The marker `camera-ui=v27.3` means the verified binary contains this hook.
A `oneios-camera-uhd60-v1: first veto` message means that getter was actually
queried. Neither proves that CameraUI's saved-selection sanitizer consulted
it, nor that the picker reopened in UHD30. Check a switch back to Video
from Photo with a retained 4K60 choice: the *actual* selected format must be
an advertised movie tuple and frames must resume. A default rate may be
chosen by stock CameraUI, never by relabeling a 30 FPS capture as 60.

The follow-up S26 Ultra handset trace on `2d1704c9` showed that the rear
virtual veto was consulted, but Camera then attempted UHD60 on physical
Wide/Ultra Wide and also offered UHD120. Its physical zoom factory used
identity-origin stock points, unlike the grouped virtual zoom factory;
this is why the two layouts can alternate. The physical zoom mapper must
not be changed to disguise that mode selection. A fixed-rate guest format
request is not proof of the corresponding host frame cadence.

The `camera-ui=v27.4` adapter extends the same typed eligibility checks to
known physical built-in types only when both front and rear lack the tuple;
unknown/external types continue to use the original per-device answer. It
checks UHD120 separately, requiring a coherent ordinary-movie inventory, and
only reduces known high-rate UHD maximum getters to a positively corroborated
24/30 rate. It preserves 1080p60 and never raises a native maximum. Incomplete
or inconsistent capabilities remain stock. No persistent settings, private
configuration numbers, or zoom-routing thresholds are changed. The `v27.4`
marker describes the shim revision, not the iOS version. Typed method ABI
checks cover several iOS 27.x caches; execution on a new build still needs
handset verification.

On the wire, the legacy `SET_FPS` / fixed-AE bit (`2`) is **not** a
recording-mode promise; Photo can use it and retain its dedicated still
surface. Only an atomic named Video request (begin options `4`, end `6`)
negotiates the per-route `FVM1` fixed-video map and sets both fixed AE and
exact-video (`4`) on the helper start. If the map is absent or the tuple
is not listed, the exact mode is refused; legacy preview and Photo remain
available. The two `4`s belong to different protocols.

The fixed-movie transaction also owns its FPS after options are complete.
The older provider could replay a cached legacy Photo rate immediately
after publishing the new start; an initial coalesced read then demoted
Video to the legacy path, while late delivery could close the stream.
Do not replay that rate for a profiled named movie; the host ignores a
standalone obsolete legacy rate while the complete fixed tuple owns the
socket, regardless of packet boundaries. A fresh atomic Start changes
that ownership, and Photo/legacy streams still accept their ordinary
rate controls. This fixes the transport state error; it does not establish
that the recorded clip or moving preview achieves its selected FPS.

Fig may change a movie’s frame-rate limits after selecting its format. The
provider treats those numbers as bounds, not a promise to capture at the
upper limit. A fixed 24, 30, 60 or 120 request can change to another listed
mode only at the same resolution on the current lens. If that tuple is
unavailable the current stream stays live; neither a local property write
nor a 120 Hz display establishes 120 FPS capture. The current S26 Ultra
normal profile never lists 24 or 120.

### Dedicated Video snapshot contract (S26 Ultra)

A named Video mode using the separate transport records a single native movie
stream. The host can also return that same frame and PTS when a snapshot is
requested; it does not open a second full-resolution Photo surface. Report the
movie dimensions for the processed StillImage and its passive intermediate tap,
not the Photo sensor size. This does not remove the snapshot callback. On
actual format transitions, an incompatible old snapshot pool must be released
from the configuration; a new caller-supplied binding remains visible exactly
as negotiated. Photo and shared/legacy transports retain their existing
still-capable profile.

The S26 Ultra iOS 27.3 log on ba5fd442 showed repeated 1080p30 format selection
followed by AVFoundation -11800 / underlying -12780 before the guest called
Start. The observed movie wire reported 1920×1080 for both preview and snapshot,
while the old device format exposed the full-resolution Photo dimensions.
This patch corrects that independent contradiction. It does not establish that
the hidden CMCapture assertion is resolved, or that 24/60/120 fps capture works.
An offline decode with the matching shared cache can isolate the original
assertion without a new device boot.

## Recording matrix and proof

For each role, evaluate this same matrix; do not assume every box is green:

| Negotiated YUV output | Fixed rates to evaluate (frames/s) |
| --- | --- |
| 1280 × 720 | 24, 30, 60, 120 |
| 1920 × 1080 | 24, 30, 60, 120 |
| 3840 × 2160 | 24, 30, 60, 120 |

Four rear routes give **48 candidates**; including front gives **60**. Keep a
separate result for each route, where it was enumerated (framework/NDK or
session/HAL), and the exact phone, firmware and build. Meaning of the stages:

1. **Absent / unknown:** absent lens, partial inventory, or no exact evidence.
   A variable AE range such as `[15,30]` does not establish fixed `[30,30]`.
2. **Requestable:** exact normal-session YUV size and fixed AE range. Firmware
   preparation intersects these with per-size timing information. A bounded
   native probe may refine an understated duration for its own route at ≤60;
   that is not an encoder or iOS test. For 120, require normal-session duration
   consistent with 120 **on that size and lens**. Never combine “4K supported”
   on one row with “120 supported” on another.
3. **Live:** verify actual incoming camera role, dimensions and frame timestamps
   after opening, and after any lens change. A `CAMERA_START` acknowledgement,
   the requested fixed rate, and a stable UI preview are not footage.
4. **Recorded:** save and reopen a movie made with iOS Camera on a continuously
   moving subject, preferably with a visible reference clock/frame counter.
   Check both the start and a sustained section after any switch. Inspect codec,
   coded dimensions, display rotation and sample timestamps, not merely the
   container’s nominal rate. Count frames/elapsed PTS; inspect interval outliers
   and compare successive decoded pictures against the moving reference to catch
   repeats. Check audio continuity, audio/video drift and preview framing.

For example, on the saved artifact (not on the phone):

```sh
ffprobe -v error -select_streams v:0 -show_entries \
  stream=codec_name,width,height,avg_frame_rate,r_frame_rate,time_base:stream_side_data=rotation \
  -of json clip.mov
ffprobe -v error -select_streams v:0 -show_frames \
  -show_entries frame=best_effort_timestamp_time -of csv=p=0 clip.mov
```

`r_frame_rate=120/1` alone cannot prove 120 different captured images/s. The
viewfinder takes the latest frame; fixed recording consumes retained samples in
sequence from a bounded ring. A slow consumer can still overrun it, and the
guest movie encoder has its own throughput limits. A 3840×2160 NV12 stream at
120 fps already carries about 1.49 GB/s of picture payload before copying and
encoding. A slower path should be reported, not relabeled as 120. The bridge configures ordinary YUV capture;
Android [constrained high-speed sessions](https://developer.android.com/reference/android/hardware/camera2/CameraDevice#createConstrainedHighSpeedCaptureSession(java.util.List,android.hardware.camera2.CameraCaptureSession.StateCallback,android.os.Handler))
require a different session and compatible preview/encoder surfaces. This
change does not implement that lane or 120→30 slow-motion encoding.

## Still photos, RAW and laser AF

Prefer processed YUV for the ordinary Photo output. Android’s ISP does the
sensor development; the provider must deliver actual 8-bit NV12 planes in the
negotiated video/full range, with compatible geometry and strides. Current
tag-1 native still packets do **not** carry a source color-range/dataspace tag;
validating the destination pixel type alone cannot certify end-to-end black and
white levels. Compare a neutral ramp/color chart in the actual saved photo; a
range mismatch needs source metadata and a single conversion at the boundary,
not a Camera.app pixel-format alias. A Bayer RAW16 buffer is not YUV with a
different tag. Where the separate optional RAW sensor path is enabled, it must
be developed into the requested pixel buffer; a DNG
used internally for development is not user-facing Apple ProRAW export.
`ONEIOS_CAMERA_RAW=0` forces a processed HAL source; `=1` requests calibrated
sensor RAW where available. Unset, empty and unrecognized values follow the
model default (processed on S26 Ultra). A failed RAW attempt can fall back to
YUV within the recovery bounds.

The Ultra sensor ratings (wide 200 MP, ultrawide 50 MP, tele 3× 10 MP,
supertele 5× 50 MP) identify modules, not four guaranteed output dimensions.
The current host still lane is bounded by 4096×3072; actual sizes can be
smaller. A [maximum-resolution stream map and pixel mode](https://developer.android.com/reference/android/hardware/camera2/CameraCharacteristics#SCALER_STREAM_CONFIGURATION_MAP_MAXIMUM_RESOLUTION)
would need separate negotiation and transport before claiming a native 50/200 MP
still. A larger interpolated file or EXIF value is not evidence. Laser AF assists
the vendor focus system; it is neither a fifth imaging lens nor a guarantee of
focus lock. A matching `camctl` can report AF, manual focus and manual exposure
separately (`--control-caps`); a positive minimum focus distance does not
establish these three controls. Verify near/far AF and sharpness on each
focus-capable physical route. For a still, record actual sensor route,
input/output dimensions, color range, orientation and framing, including a
shutter immediately after switching.

If an S26 Ultra camera is busy during V54 preparation, the last working
profile is retained and marked pending. The next switch retries the camera
profile without reinstalling unchanged guest binaries. A completed guest kit
install alone does not establish that a new camera profile was activated.

## Code map

- `tools/oneios-tool/crates/oneios-fwprep/src/{camera,camera_inventory,camera_photo}.rs`: inventory, grouped Fig profiles, photo capabilities.
- `userland/camera-zoom/route_{inventory,metadata}.inc`, `userland/ikernel-camera/formats.inc`, and `tools/oneios-tool/crates/oneios-tool/src/build_ikernel_guest.rs`: guest route and selected output format.
- `runtime/xnuhost/src/ikernel_host/camera_link.rs`: camera/helper handoff, viewfinder framing, fixed-format acceptance.
- `runtime/bridges/camera/{meta,core,backend_hal,backend_ndk,ring}.rs`: actual Android output, session type and delivery limits.

### Experimental PRIVATE rear-group Video (S26 Ultra)

`ikernel-camera-private-video=1` opts into an experiment; the default is off.
The independent optional `ikernel-camera-private-companion=1` setting
(default 0) enables the V3 FHD companion only for exact PRIVATE UHD60 on
S26 Ultra and only when both peers negotiate it. Existing V2 primary with
guest-derived FHD preview remains the default; handset recordings showed lower
cadence with the companion despite successful delivery.
Guest preparation requires matching staged camera-provider and camctl capability
markers and a metadata-only, no-camera-open `query-private-video` eligibility
receipt per eligible exact tuple (1920×1080 or 3840×2160 at 30 or 60 FPS).
All accepted receipts must describe a single calibrated complete rear logical
group; one positive tuple cannot establish another. These receipts are not
frame-cadence or encoder measurements.
A missing/ineligible helper or incomplete guest triple graph leaves the normal
30/60 profile unchanged. Switching the flag off regenerates the ordinary profile
from the saved stock plist; it removes the separate PRIVATE marker/graph shapes.

The experiment publishes only positively declared PRIVATE modes on Back Triple
Camera; already-supported ordinary formats remain selectable unchanged. A
typed CameraUI adapter enables the experimental 4K60 capability solely for the
triple camera with exact profile/format/preset evidence.
Back Camera is a socket owner, and a constituent lacking independently qualified
YUV receives only a graph shape; neither is falsely published as a newly
supported physical mode. Native role tables, front-camera modes, processed
Photo, and other ordinary Video tuples stay unchanged. The guest requires the
PRIVATE-specific logical ACK and shared arena before accepting frames; normal
logical ACKs, copied V1 preview, partial/standalone groups, and physical fallback
cannot satisfy the experimental request. An explicit in-flight Video snapshot
may receive its single tagged still payload; unsolicited or RAW still data is
rejected. The Android parent/backend is selected by current
provider metadata rather than fixed camera IDs or iOS version offsets.

Wide-only handset PRIVATE readback at around 60 FPS establishes the direction,
not that every member or iOS video recording works. UHD60 mixed rear lenses,
physical-member identity across zoom, actual iOS viewfinder, encoded MOV PTS,
and stop/restart behavior still need a short handset run. The 24/120/PAL UI
options remain excluded for normal S26 Ultra Video.
