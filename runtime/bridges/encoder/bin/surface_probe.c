// SPDX-License-Identifier: MIT
// Stock Camera2 control, intentionally independent of the OneiOS takeover, guest MOV,
// audio and encoder IPC. Uses only public Android camera/media APIs and no temporary file.
#include "surface_evidence.h"
#include <android/hardware_buffer.h>
#include <android/native_window.h>
#include <camera/NdkCameraManager.h>
#include <media/NdkImageReader.h>
#include <media/NdkMediaCodec.h>
#include <media/NdkMediaCodecInfo.h>
#include <media/NdkMediaCodecStore.h>
#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

enum { SURF_FHD_W = 1920, SURF_FHD_H = 1080 };
static int64_t now_ms(void) {
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
    return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}
// Callback state has process lifetime: NDK callbacks can finish after close.
// This is a one-shot executable; never used inside the production encoder service.
static struct {
    pthread_mutex_t lock;
    struct sample_series sensor;
    char wanted[128], member[128];
    int32_t fps;
    float last_zoom;
    unsigned missing_ts, wrong_member, missing_member, wrong_rate, results;
    atomic_uint preview, failed, closed, seq_end, seq_aborted, lost;
    atomic_int device_error;
} obs = { .lock = PTHREAD_MUTEX_INITIALIZER };
static void disconnected(void *ctx, ACameraDevice *d) {
    (void)ctx; (void)d; atomic_store(&obs.device_error, ACAMERA_ERROR_CAMERA_DISCONNECTED);
}
static void device_error(void *ctx, ACameraDevice *d, int err) {
    (void)ctx; (void)d; atomic_store(&obs.device_error, err);
}
static void session_closed(void *ctx, ACameraCaptureSession *s) {
    (void)ctx; (void)s; atomic_store(&obs.closed, 1);
}
static void session_state(void *ctx, ACameraCaptureSession *s) { (void)ctx; (void)s; }
static void seq_aborted(void *ctx, ACameraCaptureSession *s, int seq) {
    (void)ctx; (void)s; (void)seq; atomic_store(&obs.seq_aborted, 1);
}
static void seq_end(void *c, ACameraCaptureSession *s, int seq, int64_t frame) {
    (void)c; (void)s; (void)seq; (void)frame; atomic_store(&obs.seq_end, 1);
}
static void failed(void *c, ACameraCaptureSession *s, ACaptureRequest *r, ACameraCaptureFailure *f) {
    (void)c; (void)s; (void)r; (void)f; atomic_fetch_add(&obs.failed, 1);
}
static void lost(void *c, ACameraCaptureSession *s, ACaptureRequest *r, ANativeWindow *w, int64_t frame) {
    (void)c; (void)s; (void)r; (void)w; (void)frame; atomic_fetch_add(&obs.lost, 1);
}
static void result(void *ctx, ACameraCaptureSession *s, ACaptureRequest *r, const ACameraMetadata *m) {
    (void)ctx; (void)s; (void)r;
    ACameraMetadata_const_entry v;
    pthread_mutex_lock(&obs.lock);
    bool steady = obs.results++ >= SURF_WARMUP;
    if (ACameraMetadata_getConstEntry(m, ACAMERA_SENSOR_TIMESTAMP, &v) == ACAMERA_OK &&
        v.type == ACAMERA_TYPE_INT64 && v.count == 1 && v.data.i64[0] > 0) {
        sample_add(&obs.sensor, v.data.i64[0]);
    } else ++obs.missing_ts;
    if (ACameraMetadata_getConstEntry(m, ACAMERA_CONTROL_AE_TARGET_FPS_RANGE, &v) != ACAMERA_OK ||
        v.type != ACAMERA_TYPE_INT32 || v.count != 2 ||
        v.data.i32[0] != obs.fps || v.data.i32[1] != obs.fps) obs.wrong_rate += steady;
    obs.last_zoom = NAN;
    if (ACameraMetadata_getConstEntry(m, ACAMERA_CONTROL_ZOOM_RATIO, &v) == ACAMERA_OK &&
        v.type == ACAMERA_TYPE_FLOAT && v.count == 1 && isfinite(v.data.f[0]) && v.data.f[0] > 0)
        obs.last_zoom = v.data.f[0];
    if (ACameraMetadata_getConstEntry(m, ACAMERA_LOGICAL_MULTI_CAMERA_ACTIVE_PHYSICAL_ID, &v) == ACAMERA_OK &&
        v.type == ACAMERA_TYPE_BYTE && v.count >= 2 && v.count <= sizeof(obs.member) &&
        v.data.u8[v.count-1] == 0 && strnlen((const char *)v.data.u8, v.count) == v.count-1) {
        memcpy(obs.member, v.data.u8, v.count);
        if (obs.wanted[0] && strcmp(obs.wanted, obs.member)) obs.wrong_member += steady;
    } else {
        obs.member[0] = 0; // never attribute the last result to a prior frame's physical lens
        obs.missing_member += steady;
    }
    pthread_mutex_unlock(&obs.lock);
}
static void preview_ready(void *ctx, AImageReader *r) {
    (void)ctx;
    AImage *img = NULL;
    if (AImageReader_acquireNextImage(r, &img) == AMEDIA_OK && img != NULL) {
        atomic_fetch_add(&obs.preview, 1); AImage_delete(img);
    }
}
static bool has_fixed_fps(const ACameraMetadata *m, int32_t fps) {
    ACameraMetadata_const_entry e;
    if (ACameraMetadata_getConstEntry(m, ACAMERA_CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES, &e) ||
        e.type != ACAMERA_TYPE_INT32 || (e.count % 2)) return false;
    for (size_t i = 0; i + 1 < e.count; i += 2)
        if (e.data.i32[i] == fps && e.data.i32[i + 1] == fps) return true;
    return false;
}
#include "surface_camera_inventory.h"

// Hardware classification comes from the public API36 codec store, not a name heuristic.
// Resolve at runtime so the existing encctl binary still loads on supported older devices.
static AMediaCodec *hardware_encoder(const AMediaFormat *f) {
    const AMediaCodecInfo *info = NULL;
    media_status_t (*next)(const AMediaFormat *, const AMediaCodecInfo **) =
        dlsym(RTLD_DEFAULT, "AMediaCodecStore_findNextEncoderForFormat");
    AMediaCodecType (*type)(const AMediaCodecInfo *) =
        dlsym(RTLD_DEFAULT, "AMediaCodecInfo_getMediaCodecInfoType");
    const char *(*name)(const AMediaCodecInfo *) = dlsym(RTLD_DEFAULT, "AMediaCodecInfo_getCanonicalName");
    if (!next || !type || !name) return NULL;
    for (unsigned i = 0; i < 256 && next(f, &info) == AMEDIA_OK && info; ++i) {
        const char *n = name(info);
        if (n && type(info) == AMediaCodecType_HARDWARE_ACCELERATED) {
            AMediaCodec *c = AMediaCodec_createCodecByName(n);
            if (c) { printf("codec=%s hardware=store-confirmed\n", n); return c; }
        }
    }
    return NULL;
}
struct au_evidence {
    struct sample_series pts;
    unsigned keys, formats;
    bool eos, bad;
    int w, h;
};
static bool drain_one(AMediaCodec *c, struct au_evidence *o, int w, int h) {
    AMediaCodecBufferInfo bi = {0};
    ssize_t index = AMediaCodec_dequeueOutputBuffer(c, &bi, 10000);
    if (index == AMEDIACODEC_INFO_TRY_AGAIN_LATER || index == AMEDIACODEC_INFO_OUTPUT_BUFFERS_CHANGED) return true;
    if (index == AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED) {
        const char *mime = NULL;
        AMediaFormat *f = AMediaCodec_getOutputFormat(c);
        if (!f) return false;
        bool ok = AMediaFormat_getInt32(f, AMEDIAFORMAT_KEY_WIDTH, &o->w) &&
                  AMediaFormat_getInt32(f, AMEDIAFORMAT_KEY_HEIGHT, &o->h) &&
                  AMediaFormat_getString(f, AMEDIAFORMAT_KEY_MIME, &mime) && mime &&
                  !strcmp(mime, "video/hevc") && o->w == w && o->h == h;
        ++o->formats; AMediaFormat_delete(f); return ok;
    }
    if (index < 0) { fprintf(stderr, "codec.dequeue=%zd\n", index); return false; }
    if (bi.flags & AMEDIACODEC_BUFFER_FLAG_PARTIAL_FRAME) o->bad = true;
    if (bi.size < 0 || bi.offset < 0) o->bad = true;
    if (bi.size > 0 && !(bi.flags & (AMEDIACODEC_BUFFER_FLAG_CODEC_CONFIG |
            AMEDIACODEC_BUFFER_FLAG_MUXER_DATA | AMEDIACODEC_BUFFER_FLAG_DECODE_ONLY))) {
        size_t cap = 0;
        const uint8_t *data = AMediaCodec_getOutputBuffer(c, (size_t)index, &cap);
        if (!data || bi.offset < 0 || (size_t)bi.offset > cap || (size_t)bi.size > cap - (size_t)bi.offset)
            o->bad = true; // metadata-only or inaccessible output is not an encoded AU
        else sample_add(&o->pts, bi.presentationTimeUs);
        if (bi.flags & AMEDIACODEC_BUFFER_FLAG_KEY_FRAME) ++o->keys;
    }
    if (bi.flags & AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM) o->eos = true;
    return AMediaCodec_releaseOutputBuffer(c, (size_t)index, false) == AMEDIA_OK && !o->bad;
}

#define REQUIRE(call) do { int _rc = (call); if (_rc) { fprintf(stderr, "%s: %d\n", #call, _rc); goto done; } } while (0)
#define NEED(predicate, why) do { if (!(predicate)) { fprintf(stderr, "%s\n", (why)); goto done; } } while (0)
// Do not stop releasing the other resources if a camera or codec rejects cleanup.
#define CLEANUP(call) do { int _rc = (call); if (_rc) { fprintf(stderr, "cleanup %s: %d\n", #call, _rc); status = 1; } } while (0)

int oneios_stock_surface_probe(const char *id, int w, int h, int fps, int zoom_milli, const char *member) {
    ACameraManager *mgr = NULL;
    ACameraMetadata *chars = NULL;
    char selected_id[PUBLIC_ID_MAX] = {0}, expected_anchor[PUBLIC_ID_MAX] = {0};
    ACameraDevice *dev = NULL;
    ACameraCaptureSession *sess = NULL;
    ACaptureRequest *req = NULL;
    ACaptureSessionOutputContainer *out = NULL;
    ACaptureSessionOutput *outputs[2] = {0};
    ACameraOutputTarget *targets[2] = {0};
    AImageReader *reader = NULL;
    AMediaCodec *codec = NULL;
    AMediaFormat *format = NULL;
    ANativeWindow *windows[2] = {0}; // [0] owned codec window, [1] borrowed preview window.
    bool started = false;
    int status = 1;
    struct au_evidence au = {0};
    // Includes binder entry and teardown. A stuck vendor call must not keep filming.
    struct sigaction act = { .sa_handler = SIG_DFL };
    sigset_t unblock;
    sigemptyset(&act.sa_mask); sigemptyset(&unblock); sigaddset(&unblock, SIGALRM);
    if (sigaction(SIGALRM, &act, NULL) || pthread_sigmask(SIG_UNBLOCK, &unblock, NULL)) return 1;
    alarm(20);
    setvbuf(stdout, NULL, _IONBF, 0);
    printf("source=android-public-camera2-control guest=false camera=%s size=%dx%d fps=%d requested_zoom_milli=%d\n", id ? id : "inventory-only", w, h, fps, zoom_milli);
    obs.fps = fps;
    if (member) {
        NEED(strlen(member) < sizeof(obs.wanted), "expected member too long");
        snprintf(obs.wanted, sizeof(obs.wanted), "%s", member);
    }
    // A standalone native executable starts with no binder callback thread pool. This
    // starts only this client's threads. Never install a service or alter permissions.
    void *binder = dlopen("libbinder_ndk.so", RTLD_NOW | RTLD_LOCAL);
    NEED(binder, "binder_ndk unavailable");
    void (*start_threads)(void) = dlsym(binder, "ABinderProcess_startThreadPool");
    NEED(start_threads, "binder callback pool unavailable");
    start_threads(); // keep library handle valid through all callbacks, until _exit().
    mgr = ACameraManager_create(); NEED(mgr, "camera manager unavailable");
    REQUIRE(public_inventory(mgr, id, w, h, fps, zoom_milli, member, selected_id, expected_anchor, &chars));
    if (!id) { status = 0; goto done; } // inventory mode never opens camera or codec
    id = selected_id;
    if (!member && expected_anchor[0]) {
        member = expected_anchor;
        snprintf(obs.wanted, sizeof(obs.wanted), "%s", member);
    }
    format = AMediaFormat_new(); NEED(format, "no codec format");
    AMediaFormat_setString(format, AMEDIAFORMAT_KEY_MIME, "video/hevc");
    AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_WIDTH, w);
    AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_HEIGHT, h);
    AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_COLOR_FORMAT, 0x7f000789); // COLOR_FormatSurface
    AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_FRAME_RATE, fps);
    // Reproduce the hardware video bitrate requests in the S26 Ultra stock resource
    // captures. 2160p30's value was recorded in allocation history, not a clip proof.
    int bit_rate = 1000000 * (w == SURF_FHD_W ? (fps == 30 ? 34 : 56) : (fps == 30 ? 96 : 120));
    AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_BIT_RATE, bit_rate);
    printf("requested_bitrate_bps=%d\n", bit_rate);
    AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_I_FRAME_INTERVAL, 1);
    AMediaFormat_setInt32(format, "max-bframes", 0);
    codec = hardware_encoder(format); NEED(codec, "no verified hardware HEVC encoder for the Surface format (API36+ required)");
    REQUIRE(AMediaCodec_configure(codec, format, NULL, NULL, AMEDIACODEC_CONFIGURE_FLAG_ENCODE));
    REQUIRE(AMediaCodec_createInputSurface(codec, &windows[0]));
    REQUIRE(AMediaCodec_start(codec)); started = true;
    REQUIRE(AImageReader_newWithUsage(SURF_FHD_W, SURF_FHD_H, AIMAGE_FORMAT_PRIVATE,
            AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE, 3, &reader));
    AImageReader_ImageListener listener = { .onImageAvailable = preview_ready };
    REQUIRE(AImageReader_setImageListener(reader, &listener));
    REQUIRE(AImageReader_getWindow(reader, &windows[1]));
    ACameraDevice_StateCallbacks device_cbs = { .onDisconnected = disconnected, .onError = device_error };
    REQUIRE(ACameraManager_openCamera(mgr, id, &device_cbs, &dev));
    REQUIRE(ACameraDevice_createCaptureRequest(dev, TEMPLATE_RECORD, &req));
    int32_t range[2] = {fps, fps};
    REQUIRE(ACaptureRequest_setEntry_i32(req, ACAMERA_CONTROL_AE_TARGET_FPS_RANGE, 2, range));
    if (zoom_milli > 0) {
        float z = (float)zoom_milli / 1000.0f;
        ACameraMetadata_const_entry e;
        NEED(!ACameraMetadata_getConstEntry(chars, ACAMERA_CONTROL_ZOOM_RATIO_RANGE, &e) &&
             e.type == ACAMERA_TYPE_FLOAT && e.count == 2 && z >= e.data.f[0] && z <= e.data.f[1],
             "requested zoom is outside advertised standard range");
        REQUIRE(ACaptureRequest_setEntry_float(req, ACAMERA_CONTROL_ZOOM_RATIO, 1, &z));
    }
    REQUIRE(ACaptureSessionOutputContainer_create(&out));
    for (unsigned i = 0; i < 2; ++i) {
        REQUIRE(ACaptureSessionOutput_create(windows[i], &outputs[i]));
        REQUIRE(ACaptureSessionOutputContainer_add(out, outputs[i]));
        REQUIRE(ACameraOutputTarget_create(windows[i], &targets[i]));
        REQUIRE(ACaptureRequest_addTarget(req, targets[i]));
    }
    int query = ACameraDevice_isSessionConfigurationSupported(dev, out);
    printf("surface_pair_query=%d (outputs only; fixed AE verified separately)\n", query);
    NEED(query == ACAMERA_OK || query == ACAMERA_ERROR_UNSUPPORTED_OPERATION, "unsupported capture surface pair");
    ACameraCaptureSession_stateCallbacks scb = {
        .onClosed = session_closed, .onReady = session_state, .onActive = session_state
    };
    REQUIRE(ACameraDevice_createCaptureSessionWithSessionParameters(dev, out, req, &scb, &sess));
    ACameraCaptureSession_captureCallbacks cbs = { .onCaptureCompleted = result, .onCaptureFailed = failed,
        .onCaptureSequenceCompleted = seq_end, .onCaptureSequenceAborted = seq_aborted, .onCaptureBufferLost = lost };
    int seq = -1;
    REQUIRE(ACameraCaptureSession_setRepeatingRequest(sess, &cbs, 1, &req, &seq));
    int64_t until = now_ms() + 6500;
    while (au.pts.n < (unsigned)fps * 2 + SURF_WARMUP && !au.eos && now_ms() < until) {
        NEED(!atomic_load(&obs.device_error) && !atomic_load(&obs.closed), "camera error/disconnected");
        NEED(drain_one(codec, &au, w, h), "codec returned invalid output");
    }
    bool reached_window = au.pts.n >= (unsigned)fps * 2 + SURF_WARMUP;
    NEED(!au.eos, "unexpected EOS during capture");
    REQUIRE(ACameraCaptureSession_stopRepeating(sess));
    until = now_ms() + 2200;
    while (!atomic_load(&obs.seq_end) && !atomic_load(&obs.seq_aborted) && now_ms() < until) NEED(drain_one(codec, &au, w, h), "codec drain before EOS failed");
    NEED(atomic_load(&obs.seq_end), "repeat sequence did not finish");
    REQUIRE(AMediaCodec_signalEndOfInputStream(codec));
    until = now_ms() + 2000;
    while (!au.eos && now_ms() < until) NEED(drain_one(codec, &au, w, h), "codec drain to EOS failed");
    pthread_mutex_lock(&obs.lock);
    struct cadence sensor = evaluate(&obs.sensor, (unsigned)fps, 1000000000);
    struct cadence video = evaluate(&au.pts, (unsigned)fps, 1000000);
    unsigned previews = atomic_load(&obs.preview), failures = atomic_load(&obs.failed), losses = atomic_load(&obs.lost);
    printf("sensor_samples=%u sensor_fps=%.2f max_sensor_gap_ms=%.2f encoder_AUs=%u encoded_pts_fps=%.2f max_pts_gap_ms=%.2f\n",
        obs.sensor.n, sensor.fps, sensor.max_gap_ms, au.pts.n, video.fps, video.max_gap_ms);
    printf("format=%dx%d key_access_units=%u eos=%d preview_images=%u capture_failures=%u buffer_losses=%u "
           "active_member_last=%s expected=%s steady_missing_member=%u steady_wrong_member=%u steady_wrong_AE=%u missing_ts=%u\n",
        au.w, au.h, au.keys, au.eos, previews, failures, losses, obs.member[0] ? obs.member : "unknown",
        member ? member : "not-required", obs.missing_member, obs.wrong_member, obs.wrong_rate, obs.missing_ts);
    if (obs.results && isfinite(obs.last_zoom)) printf("result_zoom_last=%.3f\n", (double)obs.last_zoom);
    else puts("result_zoom_last=unknown");
    status = !(reached_window && !atomic_load(&obs.seq_aborted) && sensor.accepted && video.accepted && previews >= (unsigned)fps && au.eos && au.formats &&
        au.keys && !au.bad && !failures && !losses && !atomic_load(&obs.device_error) &&
        !obs.missing_ts && !obs.wrong_rate && (!member || (!obs.missing_member && !obs.wrong_member)));
    pthread_mutex_unlock(&obs.lock);
done:
    if (sess) ACameraCaptureSession_close(sess);
    if (dev) CLEANUP(ACameraDevice_close(dev));
    if (req) ACaptureRequest_free(req);
    if (out) ACaptureSessionOutputContainer_free(out);
    for (unsigned i = 0; i < 2; ++i) {
        if (targets[i]) ACameraOutputTarget_free(targets[i]);
        if (outputs[i]) ACaptureSessionOutput_free(outputs[i]);
    }
    if (reader) AImageReader_delete(reader);
    if (started) CLEANUP(AMediaCodec_stop(codec));
    if (windows[0]) ANativeWindow_release(windows[0]);
    if (codec) CLEANUP(AMediaCodec_delete(codec));
    if (format) CLEANUP(AMediaFormat_delete(format));
    if (chars) ACameraMetadata_free(chars);
    if (mgr) ACameraManager_delete(mgr);
    if (id) printf("stock_surface_control=%s guest_iOS_MOV=untested\n", status ? "not-proven" : "pass");
    else printf("stock_inventory=%s capture=none guest_iOS_MOV=untested\n", status ? "not-proven" : "listed");
    alarm(0); return status;
}
