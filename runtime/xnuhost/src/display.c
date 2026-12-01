// SPDX-License-Identifier: MIT
// Where the guest's frames go. Three back ends (docs/booter.md, "Display and input"):
//   shm   The frame lives in a memfd. A display helper connects to <session>/display.sock, receives
//         the memfd and the geometry, and is told of every changed rectangle. In a OneOS takeover
//         session One UI's surfaceflinger and composer keep running and hold the panel, so a root
//         SurfaceControl layer (OneOS's boot-status helper pattern) is the only way to the glass;
//         the helper owns that layer and copies from the memfd. This is the default.
//   drm   Direct KMS scanout of a dumb buffer on /dev/dri/card0, for a session in which
//         surfaceflinger and the composer are stopped (xnuhost is then the DRM master).
//   none  The frame is kept in memory only (tests, headless bring-up).
#define _GNU_SOURCE
#include "xnuhost.h"
#include "xnuhost/frame_trace.h"
#include "xnuhost/display_quiesce.h"
#include "quiesce_peer.h"
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

static xh_display display;
static enum { BACK_NONE, BACK_SHM, BACK_DRM } backend;

xh_display *xh_display_get(void) { return display.pixels ? &display : NULL; }

// ---- shm ----------------------------------------------------------------------------------------
// Wire format, little-endian, one SOCK_SEQPACKET message each:
//   hello  { "XHD1", u32 width, u32 height, u32 stride, u32 format } + the memfd (SCM_RIGHTS); format 1: B,G,R,X 8-bit
//          sRGB, 2: R,G,B,A half floats, linear extended sRGB (include/xnuhost/pixels.h, display-format=)
//   flush  { "XHDF", u32 x, u32 y, u32 w, u32 h } + optional 20-byte v1 or 44-byte v2 timing tail
// and from the helper, once, straight after it connects, whatever xnuhost does with it:
//   panel  { "XHDP", u32 width, u32 height, u32 hz, u32 0 }   the mode surfaceflinger runs the panel in
struct shm_message { char magic[4]; uint32_t a, b, c, d; };
static int shm_fd = -1, listen_fd = -1, client_fd = -1, first_client = -1;
static pthread_mutex_t client_lock = PTHREAD_MUTEX_INITIALIZER;
static char socket_path[600];
static bool frame_trace_enabled;
static uint64_t frame_seq;  // protected by client_lock
// A nonblocking send can fail even though the shadow pixels have changed.
// The next flush must repair all damage, not assume disjoint rectangles
// will be repeated. Reset on a new connection (which gets a full frame).
static bool need_full_damage;
// Protected by client_lock. A replacement helper is not evidence that
// the previous helper stopped using its shared mapping. Refuse quiesce
// on that connection history until an external owner can prove it.
static bool helper_ready, helper_ever_attached, helper_replaced, helper_panel_seen;
static bool display_closed, display_q_sent, display_q_acked, display_r_sent;
static int display_fault;
static uint64_t display_ticket;
// Once pinned, this connection and its pidfd belong to the process lifetime.
// No rebind or replacement, even between quiescence cycles.
static struct xhqp_peer helper_identity = { .pidfd = -1 };
static void notify_flush(unsigned x, unsigned y, unsigned w, unsigned h,
                         const struct xh_frame_scanout *scanout);

static uint64_t display_mono_ns(void)
{
  struct timespec t;
  if (clock_gettime(CLOCK_MONOTONIC, &t)) return 0;
  return (uint64_t)t.tv_sec * UINT64_C(1000000000) + (uint64_t)t.tv_nsec;
}

static void helper_attach(int fd)
{
  struct shm_message hello = { { 'X', 'H', 'D', '1' }, display.width, display.height, display.stride, display.format };
  char control[CMSG_SPACE(sizeof(int))];
  struct iovec iov = { &hello, sizeof hello };
  struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1, .msg_control = control, .msg_controllen = sizeof control };
  memset(control, 0, sizeof control);
  struct cmsghdr *cm = CMSG_FIRSTHDR(&msg);
  cm->cmsg_level = SOL_SOCKET;
  cm->cmsg_type = SCM_RIGHTS;
  cm->cmsg_len = CMSG_LEN(sizeof(int));
  memcpy(CMSG_DATA(cm), &shm_fd, sizeof(int));
  pthread_mutex_lock(&client_lock);
  // Never hand the shadow mapping to a replacement after identity binding.
  if (display_closed || helper_identity.pidfd >= 0 || sendmsg(fd, &msg, MSG_NOSIGNAL | MSG_DONTWAIT) != (ssize_t)sizeof hello) {
    pthread_mutex_unlock(&client_lock);
    close(fd);
    return;
  }
  if (helper_ever_attached) helper_replaced = true;
  helper_ever_attached = true;
  if (client_fd >= 0) close(client_fd);          // the newest helper wins
  client_fd = fd;
  helper_ready = false;
  helper_panel_seen = false;
  need_full_damage = true;
  pthread_mutex_unlock(&client_lock);
  LOGI("display: a helper connected");
  notify_flush(0, 0, display.width, display.height, NULL); // not a new guest-rendered frame
  pthread_mutex_lock(&client_lock);
  // helper_attach is serialized by initialization / the accept thread.
  if (client_fd == fd) helper_ready = true;
  pthread_mutex_unlock(&client_lock);
}

static void *accept_main(void *arg)
{
  (void)arg;
  for (;;) {
    int fd = accept4(listen_fd, NULL, NULL, SOCK_CLOEXEC);
    if (fd < 0) { if (errno == EINTR) continue; return NULL; }
    helper_attach(fd);
  }
}

static int wait_readable(int fd, int timeout_ms)
{
  struct pollfd p = { fd, POLLIN, 0 };
  int ready;
  do ready = poll(&p, 1, timeout_ms); while (ready < 0 && errno == EINTR);
  return ready;
}

// The socket first: the helper that reports the panel's mode connects to it before the frame has a size.
static int shm_listen(const xh_config *c)
{
  if (!*c->session) return 0;                       // no session folder: nobody to connect
  struct sockaddr_un addr = { .sun_family = AF_UNIX };
  snprintf(socket_path, sizeof socket_path, "%s/display.sock", c->session);
  if (strlen(socket_path) >= sizeof addr.sun_path) { LOGE("display: session path too long for a socket"); return -1; }
  strcpy(addr.sun_path, socket_path);
  unlink(socket_path);
  listen_fd = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0);
  // Enable before listen so even an early panel report carries credentials.
  // Legacy rendering remains usable if the kernel lacks this option;
  // identity binding will then fail closed.
  int passcred = 1;
  if (listen_fd >= 0 && setsockopt(listen_fd, SOL_SOCKET, SO_PASSCRED, &passcred, sizeof passcred))
    LOGI("display: credentialed barrier unavailable (%s)", strerror(errno));
  if (listen_fd < 0 || bind(listen_fd, (struct sockaddr *)&addr, sizeof addr) || listen(listen_fd, 2)) {
    LOGE("display: %s: %s", socket_path, strerror(errno));
    return -1;
  }
  return 0;
}

// The mode surfaceflinger runs the panel in, from the helper the fork's switch starts beside xnuhost. Bounded: a
// session without a helper shows nothing anyway, and must still boot. A helper that connected but reports nothing
// keeps its connection and gets the hello all the same.
#define HELPER_CONNECT_MS 10000
#define HELPER_REPORT_MS  8000                      // under the 10 s a helper waits for the hello
static bool helper_report(xh_panel_mode *panel)
{
  if (listen_fd < 0) return false;
  if (wait_readable(listen_fd, HELPER_CONNECT_MS) <= 0) { LOGI("display: no helper connected within %d s", HELPER_CONNECT_MS / 1000); return false; }
  first_client = accept4(listen_fd, NULL, NULL, SOCK_CLOEXEC);
  if (first_client < 0) return false;
  if (wait_readable(first_client, HELPER_REPORT_MS) <= 0) { LOGI("display: the helper did not report the panel's mode"); return false; }
  struct shm_message m;
  ssize_t n = recv(first_client, &m, sizeof m, MSG_DONTWAIT);
  if (n >= 0 && xh_panel_report(&m, (size_t)n, panel)) return true;
  LOGI("display: the helper's report of the panel's mode was not usable");
  return false;
}

static int shm_frame(void)
{
  size_t bytes = (size_t)display.stride * display.height;
  shm_fd = (int)syscall(SYS_memfd_create, "xnuhost-frame", 1u /* MFD_CLOEXEC */);
  if (shm_fd < 0 || ftruncate(shm_fd, (off_t)bytes)) return -1;
  display.pixels = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, shm_fd, 0);
  if (display.pixels == MAP_FAILED) { display.pixels = NULL; return -1; }
  if (first_client >= 0) { helper_attach(first_client); first_client = -1; }
  if (listen_fd < 0) return 0;
  pthread_t thread;
  return pthread_create(&thread, NULL, accept_main, NULL) ? -1 : 0;
}

// ---- drm ----------------------------------------------------------------------------------------
#if defined(__linux__) && __has_include(<drm/drm.h>)
#include <drm/drm.h>
#include <drm/drm_mode.h>
#include "drm_mailbox.h"
static int drm_fd = -1;
static uint32_t drm_crtc;
static unsigned drm_w, drm_h, drm_hz;
static struct { uint32_t fb, handle, stride; size_t size; uint8_t *map; } drm_slot[XHD_DRM_SLOTS];
static struct xh_drm_mailbox drm_box = {.front=0,.flip=-1,.ready=-1};
static pthread_mutex_t drm_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t drm_changed = PTHREAD_COND_INITIALIZER;
static pthread_t drm_thread;
static bool drm_started, drm_stop;

static void drm_destroy(void) {
  if (drm_fd < 0) return;
  pthread_mutex_lock(&drm_lock);
  drm_stop = true;
  pthread_cond_broadcast(&drm_changed);
  pthread_mutex_unlock(&drm_lock);
  if (drm_started) { pthread_join(drm_thread, NULL); drm_started = false; }
  // No worker or producer can access mappings after drm_stop is published.
  // Closing the DRM file releases its FBs and GEM handles; no scanout reuse.
  for (unsigned i=0; i<XHD_DRM_SLOTS; ++i) {
    if (drm_slot[i].map) munmap(drm_slot[i].map, drm_slot[i].size);
    drm_slot[i].map = NULL;
  }
  ioctl(drm_fd, DRM_IOCTL_DROP_MASTER, 0);
  close(drm_fd); drm_fd=-1;
}

static bool drm_flip_event(uint64_t seq) {
  // The page-flip ioctl only queues a swap; its event is the release of the
  // previous front buffer. No guess from wall time. A bad/stale event faults.
  uint64_t start = display_mono_ns();
  if (!start) return false;
  while (display_mono_ns() - start < UINT64_C(500000000)) {
    struct pollfd p = {.fd=drm_fd,.events=POLLIN};
    int n=poll(&p,1,50);
    if (n<0 && errno==EINTR) continue;
    if (n<0 || (p.revents & (POLLERR|POLLHUP|POLLNVAL))) return false;
    if (!(p.revents & POLLIN)) continue;
    uint8_t bytes[4096];
    ssize_t got=read(drm_fd,bytes,sizeof bytes);
    if (got<0 && (errno==EINTR || errno==EAGAIN)) continue;
    if (got<=0) return false;
    size_t at=0;
    while (at+(size_t)sizeof(struct drm_event)<=(size_t)got) {
      struct drm_event event;
      memcpy(&event,bytes+at,sizeof event);
      if (event.length<sizeof event || event.length>(size_t)got-at) return false;
      if (event.type==DRM_EVENT_FLIP_COMPLETE) {
        struct drm_event_vblank flip;
        if (event.length<sizeof flip) return false;
        memcpy(&flip,bytes+at,sizeof flip);
        return flip.user_data==seq;
      }
      at+=event.length;
    }
    if (at!=(size_t)got) return false;
  }
  return false;
}
static void *drm_present_main(void *unused) {
  (void)unused;
  pthread_mutex_lock(&drm_lock);
  while (!drm_stop && !drm_box.fault) {
    while (!drm_stop && !drm_box.fault && drm_box.ready<0)
      pthread_cond_wait(&drm_changed,&drm_lock);
    if (drm_stop || drm_box.fault) break;
    uint64_t seq=xh_drm_submit(&drm_box);
    if (!seq) { drm_box.fault=true; break; }
    uint32_t fb=drm_slot[drm_box.flip].fb;
    pthread_mutex_unlock(&drm_lock);
    struct drm_mode_crtc_page_flip request = {.crtc_id=drm_crtc,.fb_id=fb,
        .flags=DRM_MODE_PAGE_FLIP_EVENT,.user_data=seq};
    bool ok=!ioctl(drm_fd,DRM_IOCTL_MODE_PAGE_FLIP,&request) && drm_flip_event(seq);
    pthread_mutex_lock(&drm_lock);
    if (!ok || !xh_drm_complete(&drm_box,seq)) {
      drm_box.fault=true;
      LOGE("display: DRM flip failed or timed out; mailbox stopped (no front buffer reuse)");
    }
  }
  pthread_mutex_unlock(&drm_lock);
  return NULL;
}
static int drm_allocate_slot(unsigned i, unsigned width, unsigned height) {
  struct drm_mode_create_dumb dumb={.width=width,.height=height,.bpp=32};
  if (ioctl(drm_fd,DRM_IOCTL_MODE_CREATE_DUMB,&dumb)) return -1;
  if (!dumb.size || (uint64_t)(size_t)dumb.size != dumb.size || dumb.pitch<(uint64_t)width*4 ||
      (uint64_t)dumb.pitch*height>dumb.size) return -1;
  struct drm_mode_fb_cmd fb={.width=width,.height=height,.pitch=dumb.pitch,.bpp=32,.depth=24,.handle=dumb.handle};
  struct drm_mode_map_dumb map={.handle=dumb.handle};
  if (ioctl(drm_fd,DRM_IOCTL_MODE_ADDFB,&fb) || ioctl(drm_fd,DRM_IOCTL_MODE_MAP_DUMB,&map)) return -1;
  void *pixels=mmap(NULL,(size_t)dumb.size,PROT_READ|PROT_WRITE,MAP_SHARED,drm_fd,(off_t)map.offset);
  if (pixels==MAP_FAILED) return -1;
  drm_slot[i].fb=fb.fb_id; drm_slot[i].handle=dumb.handle;
  drm_slot[i].stride=dumb.pitch; drm_slot[i].size=(size_t)dumb.size; drm_slot[i].map=pixels;
  memset(pixels,0,(size_t)dumb.size);
  return 0;
}

// The panel's largest mode, without taking the display: the modes of the connected built-in panel's connector are
// read (no DRM master is needed for that, and nothing is set). Only a fallback in a session: this list need not
// hold the mode surfaceflinger runs (the helper's report does), and the Virtual connectors have to be skipped.
static bool panel_native(xh_panel_mode *native)
{
  int fd = open("/dev/dri/card0", O_RDWR | O_CLOEXEC);
  if (fd < 0) return false;
  bool found = false;
  uint32_t connectors[16];
  struct drm_mode_card_res res = { .connector_id_ptr = (uintptr_t)connectors, .count_connectors = 16 };
  if (!ioctl(fd, DRM_IOCTL_MODE_GETRESOURCES, &res))
    for (uint32_t i = 0; !found && i < res.count_connectors && i < 16; i++) {
      static struct drm_mode_modeinfo modes[256];      // the kernel copies none of them if they do not all fit
      struct drm_mode_get_connector conn = { .connector_id = connectors[i], .modes_ptr = (uintptr_t)modes, .count_modes = 256 };
      if (ioctl(fd, DRM_IOCTL_MODE_GETCONNECTOR, &conn) || conn.connection != 1 || !xh_panel_connector(conn.connector_type) || conn.count_modes > 256) continue;
      xh_panel_mode list[256];
      unsigned n = 0;
      for (uint32_t m = 0; m < conn.count_modes; m++) {
        unsigned hz = modes[m].vrefresh;
        if (!hz && modes[m].htotal && modes[m].vtotal) hz = (unsigned)(((uint64_t)modes[m].clock * 1000 + (uint64_t)modes[m].htotal * modes[m].vtotal / 2) / ((uint64_t)modes[m].htotal * modes[m].vtotal));
        list[n++] = (xh_panel_mode){ modes[m].hdisplay, modes[m].vdisplay, hz };
      }
      found = xh_panel_native(list, n, native);
    }
  close(fd);
  return found;
}

static int drm_init(void)
{
  drm_fd = open("/dev/dri/card0", O_RDWR | O_CLOEXEC | O_NONBLOCK);
  if (drm_fd < 0) { LOGE("display: /dev/dri/card0: %s", strerror(errno)); return -1; }
  if (ioctl(drm_fd, DRM_IOCTL_SET_MASTER, 0)) { LOGE("display: not the DRM master (is surfaceflinger's composer still running?): %s", strerror(errno)); return -1; }
  uint32_t crtcs[16], connectors[16], encoders[16];
  struct drm_mode_card_res res = { .crtc_id_ptr = (uintptr_t)crtcs, .count_crtcs = 16, .connector_id_ptr = (uintptr_t)connectors,
                                   .count_connectors = 16, .encoder_id_ptr = (uintptr_t)encoders, .count_encoders = 16 };
  if (ioctl(drm_fd, DRM_IOCTL_MODE_GETRESOURCES, &res)) { LOGE("display: KMS resources: %s", strerror(errno)); return -1; }
  for (uint32_t i = 0; i < res.count_connectors && i < 16; i++) {
    struct drm_mode_modeinfo modes[32];
    uint32_t conn_encoders[8];
    struct drm_mode_get_connector conn = { .connector_id = connectors[i], .modes_ptr = (uintptr_t)modes, .count_modes = 32,
                                           .encoders_ptr = (uintptr_t)conn_encoders, .count_encoders = 8 };
    if (ioctl(drm_fd, DRM_IOCTL_MODE_GETCONNECTOR, &conn) || conn.connection != 1 || !xh_panel_connector(conn.connector_type) || !conn.count_modes || conn.count_modes > 32 || !conn.count_encoders || conn.count_encoders > 8) continue;
    struct drm_mode_modeinfo mode = modes[0];
    for (uint32_t m = 0; m < conn.count_modes && m < 32; m++) if (modes[m].type & DRM_MODE_TYPE_PREFERRED) { mode = modes[m]; break; }
    struct drm_mode_get_encoder enc = { .encoder_id = conn.encoder_id ? conn.encoder_id : conn_encoders[0] };
    if (ioctl(drm_fd, DRM_IOCTL_MODE_GETENCODER, &enc)) continue;
    uint32_t crtc = enc.crtc_id;
    for (uint32_t k = 0; !crtc && k < res.count_crtcs && k < 16; k++) if (enc.possible_crtcs & (1u << k)) crtc = crtcs[k];
    if (!crtc) continue;
    for (unsigned slot=0;slot<XHD_DRM_SLOTS;++slot)
      if (drm_allocate_slot(slot,mode.hdisplay,mode.vdisplay)) return -1;
    struct drm_mode_crtc set = { .crtc_id=crtc,.fb_id=drm_slot[0].fb,.set_connectors_ptr=(uintptr_t)&connectors[i],
                                 .count_connectors=1,.mode=mode,.mode_valid=1 };
    if (ioctl(drm_fd,DRM_IOCTL_MODE_SETCRTC,&set)) return -1;
    drm_crtc=crtc; drm_w=mode.hdisplay; drm_h=mode.vdisplay; drm_hz=mode.vrefresh;
    if (pthread_create(&drm_thread,NULL,drm_present_main,NULL)) return -1;
    drm_started=true;
    LOGI("display: asynchronous KMS mailbox %ux%u on connector %u, crtc %u",drm_w,drm_h,connectors[i],crtc);
    return 0;
  }
  LOGE("display: no connected KMS connector");
  return -1;
}

static void drm_flush(unsigned x, unsigned y, unsigned w, unsigned h) {
  (void)x; (void)y; (void)w; (void)h;
  pthread_mutex_lock(&drm_lock);
  int slot=drm_stop ? -1 : xh_drm_writable(&drm_box);
  if (slot>=0) {
    // One copy into a non-front, non-inflight KMS buffer. The mailbox may
    // replace an unpublished READY image; the worker never reads the shadow.
    unsigned width=display.width<drm_w?display.width:drm_w;
    unsigned height=display.height<drm_h?display.height:drm_h;
    unsigned dx=(drm_w-width)/2,dy=(drm_h-height)/2;
    unsigned sx=(display.width-width)/2,sy=(display.height-height)/2;
    for (unsigned row=0;row<height;++row)
      memcpy(drm_slot[slot].map+(size_t)(dy+row)*drm_slot[slot].stride+(size_t)dx*4,
             display.pixels+(size_t)(sy+row)*display.stride+(size_t)sx*4,(size_t)width*4);
    if (xh_drm_publish(&drm_box,slot)) pthread_cond_signal(&drm_changed);
  }
  pthread_mutex_unlock(&drm_lock);
}
#else
static int drm_init(void) { LOGE("display: built without KMS support"); return -1; }
static void drm_flush(unsigned x, unsigned y, unsigned w, unsigned h) { (void)x; (void)y; (void)w; (void)h; }
static unsigned drm_w, drm_h, drm_hz;
static void drm_destroy(void) {}
static bool panel_native(xh_panel_mode *native) { (void)native; return false; }
#endif

int xh_display_init(const xh_config *c, unsigned *width, unsigned *height, unsigned *hz)
{
  backend = !strcmp(c->display, "drm") ? BACK_DRM : !strcmp(c->display, "shm") ? BACK_SHM : BACK_NONE;
  frame_trace_enabled = c->frame_trace && backend == BACK_SHM;
  frame_seq = 0;
  if (frame_trace_enabled)
    LOGI("display: frame-trace=1: XHDF v1/v2/v3 flush sequence and CLOCK_MONOTONIC timestamps; legacy damage prefix preserved; not panel-present timestamps");
  if (backend == BACK_DRM) {
    if (c->display_format == XH_PIXELS_RGBA16F) { LOGE("display: DRM requires 8-bit BGRX"); return -1; }
    if (drm_init()) { LOGE("display: KMS init failed: %s",strerror(errno)); drm_destroy(); return -1; }
  }
  if (backend == BACK_SHM && shm_listen(c)) return -1;
  // The guest's frame: what is configured, else the mode the display helper reports (surfaceflinger's, after its
  // --takeover has asked for the native one), else the largest of the built-in panel's DRM modes, else 1440x3120
  // at 120 Hz, the Galaxy S24 Ultra's. With the KMS back end, the mode that was set.
  xh_panel_mode panel = { 0, 0, 0 };
  // Only a session reads the host's panel: a bench run's host display is somebody's monitor.
  bool session = !strcmp(c->mode, "takeover"), pinned = c->width && c->height && c->hz;
  bool reported = false, known = false;
  if (backend == BACK_DRM) { panel = (xh_panel_mode){ drm_w, drm_h, drm_hz }; known = true; }
  else if (session && !pinned) {
    reported = backend == BACK_SHM && helper_report(&panel);
    known = reported || panel_native(&panel);
  }
  xh_panel_mode mode = xh_display_mode(c, known ? &panel : NULL);
  display.width = mode.width;
  display.height = mode.height;
  *hz = mode.hz;
  display.format = c->display_format ? c->display_format : XH_PIXELS_BGRX8;
  display.bpp = xh_pixels_bpp(display.format);
  display.stride = display.width * display.bpp;
  if (backend == BACK_SHM) {
    if (shm_frame()) { LOGE("display: shared frame: %s", strerror(errno)); return -1; }
  } else {
    display.pixels = calloc((size_t)display.stride, display.height);
    if (!display.pixels) return -1;
  }
  *width = display.width;
  *height = display.height;
  if (pinned && session) LOGI("display: the mode is the configured one (width, height, hz); the panel's was not asked for");
  else if (reported) LOGI("display: the display helper reports the panel at %ux%u, %u Hz", panel.width, panel.height, panel.hz);
  else if (known) LOGI("display: the built-in panel's largest DRM mode is %ux%u at %u Hz", panel.width, panel.height, panel.hz);
  else LOGI("display: the panel's modes were not read (%s): %ux%u at %u Hz assumed", session ? "no helper's report and no connected built-in panel in /dev/dri/card0" : "a bench run", XH_PANEL_WIDTH, XH_PANEL_HEIGHT, XH_PANEL_HZ);
  LOGI("display: %s, guest frame %ux%u at %u Hz, @%ux (%ux%u points)", c->display, display.width, display.height, mode.hz, c->scale,
       c->scale ? display.width / c->scale : 0, c->scale ? display.height / c->scale : 0);
  LOGI("display: the frame's pixels: %s, %u bytes a pixel, stride %u (display-format=%s)", xh_pixels_name(display.format), display.bpp,
       display.stride, display.format == XH_PIXELS_RGBA16F ? "rgba16f" : "bgrx");
  return 0;
}

bool xh_display_trace_enabled(void)
{
  return frame_trace_enabled;
}

static void notify_flush(unsigned x, unsigned y, unsigned w, unsigned h,
                         const struct xh_frame_scanout *scanout)
{
  if (backend != BACK_SHM) return;
  pthread_mutex_lock(&client_lock);
  if (display_closed) {
    // An unexpected notification means some producer was not parked.
    // The shadow copy may already have happened. Never certify it.
    display_fault = -EIO;
    need_full_damage = true;
    pthread_mutex_unlock(&client_lock);
    return;
  }
  if (client_fd >= 0) {
    bool repair = need_full_damage;
    if (repair) { x = y = 0; w = display.width; h = display.height; scanout = NULL; }
    struct shm_message m = { { 'X', 'H', 'D', 'F' }, x, y, w, h };
    // No initialization or timestamp call on the default frame-trace=0 hot path.
    struct xh_frame_trace_packet traced;
    struct xh_frame_trace_packet_v2 traced_scanout;
    struct xh_frame_trace_packet_v3 traced_provenance;
    const void *record = &m;
    size_t record_bytes = sizeof m;
    if (frame_trace_enabled) {
      memcpy(traced.magic, "XHDF", 4);
      traced.x = x; traced.y = y; traced.w = w; traced.h = h;
      traced.version = XH_FRAME_TRACE_VERSION;
      traced.seq = ++frame_seq;
      traced.flush_mono_ns = display_mono_ns();
      record = &traced;
      record_bytes = sizeof traced;
      // Do not attach stale/invalid copy samples or guess GPU fence ownership.
      if (scanout && scanout->start_ns &&
          scanout->start_ns <= scanout->copied_ns &&
          scanout->copied_ns <= traced.flush_mono_ns &&
          (scanout->kind == XH_FRAME_SCANOUT_BLOB || scanout->kind == XH_FRAME_SCANOUT_2D) &&
          scanout->resource_id) {
        traced_scanout.base = traced;
        traced_scanout.base.version = XH_FRAME_TRACE_VERSION_SCANOUT;
        traced_scanout.scanout_start_ns = scanout->start_ns;
        traced_scanout.scanout_copied_ns = scanout->copied_ns;
        traced_scanout.scanout_kind = scanout->kind;
        traced_scanout.resource_id = scanout->resource_id;
        record = &traced_scanout;
        record_bytes = sizeof traced_scanout;
        // v3 only when the source resource has a validated creation serial.
        // This is NOT a link to a Metal command, GPU fence or panel presentation.
        if (scanout->resource_generation) {
          traced_provenance.base = traced_scanout;
          traced_provenance.base.base.version = XH_FRAME_TRACE_VERSION_PROVENANCE;
          traced_provenance.queue_generation = scanout->queue_generation;
          traced_provenance.resource_generation = scanout->resource_generation;
          traced_provenance.owner_context = scanout->owner_context;
          traced_provenance.reserved = 0;
          record = &traced_provenance;
          record_bytes = sizeof traced_provenance;
        }
      }
    }
    // Retain damage on EAGAIN/EINTR/shortage. Never block the GPU worker
    // on the socket. A repair has v1 timing only, not a single source ID.
    ssize_t sent = send(client_fd, record, record_bytes, MSG_NOSIGNAL | MSG_DONTWAIT);
    if (sent == (ssize_t)record_bytes) need_full_damage = false;
    else {
      int error = sent < 0 ? errno : EIO;
      need_full_damage = true;
      if (error == EPIPE || error == ECONNRESET || error == ENOTCONN) {
        LOGI("display: the helper's socket is gone (%s): closed", strerror(error));
        close(client_fd); client_fd = -1;
      } else {
        static unsigned dropped;
        if (dropped++ % 1000 == 0)
          LOGI("display: flush notification failed (%s); full damage retained for next flush (%u failures)", strerror(error), dropped);
      }
    }
  }
  pthread_mutex_unlock(&client_lock);
}

// All wire I/O below is nonblocking; retry only under the caller's
// independent deadline. No lock is held across a native-window operation.
static int display_gate_lock(void)
{
  if (backend != BACK_SHM) return -ENOTSUP;
  int r = pthread_mutex_trylock(&client_lock);
  return r == EBUSY ? -EAGAIN : -r;
}
static int helper_identity_locked(void)
{
  if (display_fault) return display_fault;
  if (helper_identity.pidfd < 0) return -EPERM;
  if (client_fd < 0 || !helper_ready || helper_replaced) return display_fault = -ENOTCONN;
  int r = xhqp_check(&helper_identity, client_fd);
  if (r) display_fault = r;
  return r;
}
int xh_display_quiesce_bind_helper(int expected_pidfd, uid_t uid, gid_t gid)
{
  int r = display_gate_lock();
  if (r) return r;
  if (helper_identity.pidfd >= 0 || display_closed) r = -EBUSY;
  else if (display_fault) r = display_fault;
  else if (helper_replaced) r = -ESTALE;
  else if (client_fd < 0 || !helper_ready) r = -ENOTCONN;
  else r = xhqp_bind(&helper_identity, client_fd, expected_pidfd, uid, gid);
  pthread_mutex_unlock(&client_lock);
  return r;
}
int xh_display_quiesce_verify_helper(void)
{
  int r = display_gate_lock();
  if (r) return r;
  r = helper_identity_locked();
  pthread_mutex_unlock(&client_lock);
  return r;
}
static int display_ticket_locked(uint64_t t)
{
  if (!t || !display_closed || t != display_ticket) return -ESTALE;
  return helper_identity_locked();
}
static int display_barrier_send(char op, uint64_t t)
{
  struct xh_display_barrier p = xh_display_barrier_make(op, t);
  ssize_t n = send(client_fd, &p, sizeof p, MSG_DONTWAIT | MSG_NOSIGNAL);
  if (n == (ssize_t)sizeof p) return 0;
  if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) return -EAGAIN;
  return display_fault = -EIO;
}
// A configured-mode/bench helper may have sent the initial panel report
// without helper_report() reading it. Accept at most one such record.
// After ACK, any unsolicited packet or disconnected peer invalidates
// the receipt. Never accept a truncated or mismatched control record.
static int display_barrier_recv(char op, uint64_t t)
{
  for (unsigned i = 0; i < 2; i++) {
    struct xh_display_barrier p;
    int r = xhqp_recv(&helper_identity, client_fd, &p, sizeof p);
    if (r == -EAGAIN) return r;
    if (r) return display_fault = r;
    if (!helper_panel_seen && !memcmp(p.magic, "XHDP", 4)) {
      helper_panel_seen = true;
      continue;
    }
    if (op && xh_display_barrier_valid(&p, op) && xh_display_barrier_ticket(&p) == t) return 0;
    return display_fault = -EPROTO;
  }
  return -EAGAIN;
}
int xh_display_quiesce_close(uint64_t *ticket)
{
  if (!ticket) return -EINVAL;
  int r = display_gate_lock();
  if (r) return r;
  if (display_closed) r = -EBUSY;
  else if (!(r = helper_identity_locked())) {
    if (display_ticket == UINT64_MAX) r = -EOVERFLOW;
    else {
      display_closed = true;
      display_q_sent = display_q_acked = display_r_sent = false;
      *ticket = ++display_ticket;
    }
  }
  pthread_mutex_unlock(&client_lock);
  return r;
}
int xh_display_quiesce_poll(uint64_t ticket)
{
  int r = display_gate_lock();
  if (r) return r;
  r = display_ticket_locked(ticket);
  if (!r && display_r_sent) r = -EBUSY;
  if (!r && !display_q_sent) {
    r = display_barrier_send('Q', ticket);
    if (!r) display_q_sent = true;
  }
  if (!r && !display_q_acked) {
    r = display_barrier_recv('A', ticket);
    if (!r) display_q_acked = true;
  } else if (!r) {
    r = display_barrier_recv(0, ticket);
    if (r == -EAGAIN) r = 0;
  }
  pthread_mutex_unlock(&client_lock);
  return r;
}
int xh_display_quiesce_resume(uint64_t ticket)
{
  int r = display_gate_lock();
  if (r) return r;
  r = display_ticket_locked(ticket);
  if (!r && !display_q_acked) r = -EBUSY;
  if (!r && !display_r_sent) {
    r = display_barrier_recv(0, ticket);
    if (r == -EAGAIN) {
      r = display_barrier_send('R', ticket);
      if (!r) display_r_sent = true;
    }
  }
  if (!r && display_r_sent) {
    r = display_barrier_recv('B', ticket);
    if (!r) {
      display_closed = false;
      // The helper redraws on resume; the next producer notification
      // also repairs all damage, without claiming a new guest frame.
      need_full_damage = true;
    }
  }
  pthread_mutex_unlock(&client_lock);
  return r;
}

void xh_display_flush_scanout(unsigned x, unsigned y, unsigned w, unsigned h,
                              const struct xh_frame_scanout *scanout)
{
  xh_input_frame_shown();  // host guest-flush candidate, not a panel-present event
  if (backend == BACK_DRM) drm_flush(x, y, w, h);
  notify_flush(x, y, w, h, scanout);
}

void xh_display_flush(unsigned x, unsigned y, unsigned w, unsigned h)
{
  xh_display_flush_scanout(x, y, w, h, NULL);
}

void xh_display_close(void)
{
  if (listen_fd >= 0) { close(listen_fd); unlink(socket_path); }
#if defined(__linux__) && __has_include(<drm/drm.h>)
  drm_destroy();
#endif
}
