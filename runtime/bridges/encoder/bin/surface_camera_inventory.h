// SPDX-License-Identifier: MIT
// Included by the NDK-only Camera2 standalone control.
#ifndef ONEIOS_SURFACE_CAMERA_INVENTORY_H
#define ONEIOS_SURFACE_CAMERA_INVENTORY_H
#include "surface_inventory.h"

enum { PUBLIC_PRIVATE = 0x22, PUBLIC_ID_MAX = 128, PUBLIC_MAX_CAMERAS = 64 };
static bool public_id_valid(const char *s) {
    if (!s) return false;
    size_t n = strnlen(s, PUBLIC_ID_MAX);
    if (!n || n >= PUBLIC_ID_MAX) return false;
    for (size_t i = 0; i < n; ++i) if ((unsigned char)s[i] < 33 || (unsigned char)s[i] > 126) return false;
    return true;
}

static bool public_private_output(const ACameraMetadata *m, int w, int h) {
    ACameraMetadata_const_entry e;
    if (ACameraMetadata_getConstEntry(m, ACAMERA_SCALER_AVAILABLE_STREAM_CONFIGURATIONS, &e) != ACAMERA_OK ||
        e.type != ACAMERA_TYPE_INT32 || e.count % 4) return false;
    for (size_t i = 0; i + 3 < e.count; i += 4)
        if (e.data.i32[i] == PUBLIC_PRIVATE && e.data.i32[i+1] == w &&
            e.data.i32[i+2] == h && e.data.i32[i+3] == 0) return true;
    return false;
}
static int64_t public_private_duration(const ACameraMetadata *m, int w, int h) {
    ACameraMetadata_const_entry e;
    if (ACameraMetadata_getConstEntry(m, ACAMERA_SCALER_AVAILABLE_MIN_FRAME_DURATIONS, &e) != ACAMERA_OK ||
        e.type != ACAMERA_TYPE_INT64 || e.count % 4) return 0;
    int64_t ns = 0;
    for (size_t i = 0; i + 3 < e.count; i += 4)
        if (e.data.i64[i] == PUBLIC_PRIVATE && e.data.i64[i+1] == w && e.data.i64[i+2] == h) {
            if ((ns && ns != e.data.i64[i+3]) || e.data.i64[i+3] <= 0) return 0;
            ns = e.data.i64[i+3];
        }
    return ns;
}
static void public_optics(const ACameraMetadata *m, struct surface_camera_caps *c) {
    ACameraMetadata_const_entry e;
    c->rear = ACameraMetadata_getConstEntry(m, ACAMERA_LENS_FACING, &e) == ACAMERA_OK &&
        e.type == ACAMERA_TYPE_BYTE && e.count == 1 && e.data.u8[0] == ACAMERA_LENS_FACING_BACK;
    if (ACameraMetadata_getConstEntry(m, ACAMERA_LENS_INFO_AVAILABLE_FOCAL_LENGTHS, &e) == ACAMERA_OK &&
        e.type == ACAMERA_TYPE_FLOAT && e.count == 1) c->focal_mm = e.data.f[0];
    if (ACameraMetadata_getConstEntry(m, ACAMERA_SENSOR_INFO_PHYSICAL_SIZE, &e) == ACAMERA_OK &&
        e.type == ACAMERA_TYPE_FLOAT && e.count == 2) c->sensor_width_mm = e.data.f[0];
    if (ACameraMetadata_getConstEntry(m, ACAMERA_CONTROL_ZOOM_RATIO_RANGE, &e) == ACAMERA_OK &&
        e.type == ACAMERA_TYPE_FLOAT && e.count == 2 && isfinite(e.data.f[0]) && isfinite(e.data.f[1]) &&
        e.data.f[0] > 0 && e.data.f[1] >= e.data.f[0]) {
        c->zoom_min = e.data.f[0]; c->zoom_max = e.data.f[1];
    }
}
// Enumerated public IDs are the only IDs eligible for open. Disclosed child IDs
// may be shown by camera metadata without being independently accessible. Read
// characteristics only for IDs the public manager enumerates; log undisclosed
// optics unavailable instead of making a separate hidden-ID request.
static bool public_list_contains(const ACameraIdList *list, const char *id) {
    for (int i = 0; i < list->numCameras; ++i)
        if (public_id_valid(list->cameraIds[i]) && !strcmp(list->cameraIds[i], id)) return true;
    return false;
}
static struct surface_camera_caps public_caps(ACameraManager *mgr, const ACameraIdList *list, const char *id,
        const ACameraMetadata *m, int w, int h, int fps, const char *member, char wide_anchor[PUBLIC_ID_MAX]) {
    struct surface_camera_caps c = {0};
    public_optics(m, &c);
    c.request_fixed = has_fixed_fps(m, fps);
    c.preview_private = public_private_output(m, 1920, 1080);
    c.video_private = public_private_output(m, w, h);
    c.preview_ns = public_private_duration(m, 1920, 1080);
    c.video_ns = public_private_duration(m, w, h);
    c.member_matches = !member;
    size_t n = 0;
    const char *const *ids = NULL;
    c.logical = ACameraMetadata_isLogicalMultiCamera(m, &n, &ids) && n >= 2 && n <= PUBLIC_MAX_CAMERAS && ids;
    unsigned anchor_matches = 0;
    if (c.logical) {
        for (size_t i = 0; i < n; ++i) {
            if (!public_id_valid(ids[i])) { c.logical = false; continue; }
            for (size_t j = 0; j < i; ++j)
                if (public_id_valid(ids[j]) && !strcmp(ids[i], ids[j])) c.logical = false;
            if (member && !strcmp(ids[i], member)) c.member_matches = true;
            bool listed = public_list_contains(list, ids[i]);
            printf("public_member parent=%s id=%s separately_listed=%d", id, ids[i], listed);
            if (listed && strcmp(id, ids[i])) {
                ACameraMetadata *child = NULL;
                camera_status_t rc = ACameraManager_getCameraCharacteristics(mgr, ids[i], &child);
                if (!rc && child) {
                    struct surface_camera_caps cc = {0}; public_optics(child, &cc);
                    if (same_wide_anchor(c, cc)) {
                        ++anchor_matches;
                        snprintf(wide_anchor, PUBLIC_ID_MAX, "%s", ids[i]);
                    }
                    printf(" focal_mm=%.3f sensor_width_mm=%.3f horiz_fov_deg=%.1f",
                        (double)cc.focal_mm, (double)cc.sensor_width_mm, horiz_fov(cc.focal_mm, cc.sensor_width_mm));
                } else printf(" characteristics_error=%d", rc);
                if (child) ACameraMetadata_free(child);
            } else printf(" separate_optics=not-queried");
            putchar('\n');
        }
    }
    if (!c.logical || anchor_matches != 1) wide_anchor[0] = 0;
    if (!c.logical && member) c.member_matches = false;
    return c;
}

// Keeps selected ID in a copied buffer (never a pointer into a freed list).
// Automatic selection is unique by metadata, not first ID, numeric ID, or
// Samsung package names, and never changes the caller's camera privileges.
static int public_inventory(ACameraManager *mgr, const char *wanted, int w, int h, int fps, int zoom,
        const char *member, char selected[PUBLIC_ID_MAX], char expected[PUBLIC_ID_MAX], ACameraMetadata **selected_chars) {
    ACameraIdList *list = NULL;
    camera_status_t rc = ACameraManager_getCameraIdList(mgr, &list);
    printf("camera_id_list_status=%d count=%d\n", rc, list ? list->numCameras : 0);
    if (rc || !list || list->numCameras < 0 || list->numCameras > PUBLIC_MAX_CAMERAS ||
        (list->numCameras && !list->cameraIds)) {
        if (list) ACameraManager_deleteCameraIdList(list);
        return rc ? rc : ACAMERA_ERROR_UNKNOWN;
    }
    bool automatic = wanted && !strcmp(wanted, "auto");
    bool listed_wanted = false;
    unsigned matches = 0, readable = 0;
    camera_status_t wanted_error = ACAMERA_OK;
    for (int i = 0; i < list->numCameras; ++i) {
        const char *id = list->cameraIds[i];
        if (!public_id_valid(id)) continue;
        bool named = wanted && !automatic && !strcmp(wanted, id);
        listed_wanted |= named;
        ACameraMetadata *m = NULL;
        rc = ACameraManager_getCameraCharacteristics(mgr, id, &m);
        if (rc || !m) {
            printf("public_camera id=%s characteristics_error=%d\n", id, rc ? rc : ACAMERA_ERROR_UNKNOWN);
            if (named) wanted_error = rc ? rc : ACAMERA_ERROR_UNKNOWN;
            if (m) ACameraMetadata_free(m);
            continue;
        }
        ++readable;
        char anchor[PUBLIC_ID_MAX] = {0};
        struct surface_camera_caps c = public_caps(mgr, list, id, m, w, h, fps, member, anchor);
        bool eligible = public_mode_candidate(c, (unsigned)fps, zoom);
        bool attempt = public_mode_attempt(c, (unsigned)fps, zoom);
        bool auto_eligible = public_wide_attempt(c, (unsigned)fps, zoom);
        printf("public_camera id=%s logical=%d rear=%d focal_mm=%.3f sensor_width_mm=%.3f horiz_fov_deg=%.1f "
               "zoom=%.3f..%.3f fixed_%d=%d preview_private=%d preview_ns=%lld video_private=%d video_ns=%lld "
               "expected_member_matches=%d metadata_eligible=%d diagnostic_attempt=%d auto_wide_attempt=%d calibrated_wide_member=%s (metadata only)\n",
            id, c.logical, c.rear, (double)c.focal_mm, (double)c.sensor_width_mm, horiz_fov(c.focal_mm, c.sensor_width_mm),
            (double)c.zoom_min, (double)c.zoom_max, fps, c.request_fixed, c.preview_private,
            (long long)c.preview_ns, c.video_private, (long long)c.video_ns, c.member_matches, eligible, attempt, auto_eligible, anchor[0] ? anchor : "unknown");
        for (size_t mode = 0; mode < 2; ++mode) {
            int mw = mode ? 3840 : 1920, mh = mode ? 2160 : 1080;
            struct surface_camera_caps mode_caps = c;
            mode_caps.video_private = public_private_output(m, mw, mh);
            mode_caps.video_ns = public_private_duration(m, mw, mh);
            mode_caps.member_matches = true;
            for (unsigned f = 30; f <= 60; f += 30) {
                mode_caps.request_fixed = has_fixed_fps(m, (int)f);
                printf("public_mode id=%s %dx%d@%u fixed_ae=%d private_output=%d min_ns=%lld metadata_eligible=%d\n",
                    id, mw, mh, f, mode_caps.request_fixed, mode_caps.video_private,
                    (long long)mode_caps.video_ns, public_mode_candidate(mode_caps, f, 0));
            }
        }
        if ((automatic && auto_eligible) || (named && attempt)) {
            if (++matches == 1) {
                if (!eligible)
                    printf("public_mode_warning id=%s static_min_duration_does_not_certify_requested_rate; bounded public session query only\n", id);
                snprintf(selected, PUBLIC_ID_MAX, "%s", id);
                if (automatic && !member && (zoom == 1000) && anchor[0])
                    snprintf(expected, PUBLIC_ID_MAX, "%s", anchor);
                *selected_chars = m; m = NULL;
            }
        }
        if (m) ACameraMetadata_free(m);
    }
    ACameraManager_deleteCameraIdList(list);
    if (!wanted) return readable ? ACAMERA_OK : ACAMERA_ERROR_CAMERA_DISCONNECTED;
    if (matches != 1) {
        if (*selected_chars) ACameraMetadata_free(*selected_chars);
        *selected_chars = NULL; selected[0] = 0; expected[0] = 0;
        if (automatic) {
            fprintf(stderr, "auto_public_wide_candidates=%u; need one public logical wide parent with exact size and fixed AE metadata\n", matches);
            return ACAMERA_ERROR_UNSUPPORTED_OPERATION;
        }
        fprintf(stderr, "requested_camera=%s listed=%d matching_mode=%u characteristics_error=%d\n",
            wanted, listed_wanted, matches, wanted_error);
        return !listed_wanted ? ACAMERA_ERROR_INVALID_PARAMETER : wanted_error ? wanted_error : ACAMERA_ERROR_UNSUPPORTED_OPERATION;
    }
    printf("selected_public_camera=%s selection=%s expected_member=%s\n", selected,
        automatic ? "unique-metadata-wide" : "explicit-listed", member ? member : expected[0] ? expected : "not-established");
    return ACAMERA_OK;
}
#endif
