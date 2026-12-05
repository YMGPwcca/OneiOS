// SPDX-License-Identifier: MIT
// virtio-gpu 3D: what virtio_gpu.c asks of the renderer behind it (VirtIO 1.2 5.7 with crosvm's DRM native context).
// The real renderer is gpu3d_kgsl.c: Droid-VM's drm2kgsl (virglrenderer's msm protocol served on /dev/kgsl-3d0),
// linked into xnuhost (static; no helper process). The unit tests put a fake one here and drive the device with
// generated command streams.
#ifndef XNUHOST_GPU3D_H
#define XNUHOST_GPU3D_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct xh_virtio xh_virtio;

// A guest memory segment of a HOST3D_GUEST blob: guest physical address and length (virtio_gpu_mem_entry).
typedef struct { uint64_t addr; uint32_t length, pad; } xh_gpu_entry;

enum { XH_GPU_CAPSET_DRM = 6 };
enum { XH_GPU_BLOB_GUEST = 1, XH_GPU_BLOB_HOST3D = 2, XH_GPU_BLOB_HOST3D_GUEST = 3 };
enum { XH_GPU_BLOB_FLAG_MAPPABLE = 1, XH_GPU_BLOB_FLAG_GUEST_HANDLE = 8 };
enum { XH_GPU_MAP_CACHE_CACHED = 1, XH_GPU_MAP_CACHE_UNCACHED = 2, XH_GPU_MAP_CACHE_WC = 3 };

// The device calls this when a context's ring passes `fence` (and every earlier fence of that ring). Any thread.
typedef void (*xh_gpu3d_retire)(xh_virtio *dev, uint32_t ctx, uint32_t ring, uint64_t fence);

typedef struct xh_gpu3d xh_gpu3d;
/* Opaque preparation for a guest blob: the independently safe udmabuf part
 * before the serialized renderer import/bind/publication. */
typedef struct xh_gpu3d_blob_prep xh_gpu3d_blob_prep;
struct xh_gpu3d {
  void *opaque;
  // Capsets: count, then each one's id, highest version and size; the bytes of one.
  unsigned (*capset_count)(xh_gpu3d *b);
  bool     (*capset_info)(xh_gpu3d *b, unsigned index, uint32_t *id, uint32_t *version, uint32_t *size);
  size_t   (*capset)(xh_gpu3d *b, uint32_t id, uint32_t version, void *out, size_t max);
  // Contexts. Returns 0 or a negative errno.
  int      (*ctx_create)(xh_gpu3d *b, uint32_t ctx, uint32_t capset, const char *name, size_t name_length);
  void     (*ctx_destroy)(xh_gpu3d *b, uint32_t ctx);
  int      (*submit)(xh_gpu3d *b, uint32_t ctx, const void *commands, size_t size);
  // A fence on `ring` of `ctx`: retired later through `retire`, or at once (from inside this call).
  int      (*submit_fence)(xh_gpu3d *b, uint32_t ctx, uint32_t ring, uint64_t fence);
  // Blobs. HOST3D_GUEST blobs (a context's BOs) come with the guest's pages; HOST3D ones (a context's shmem) are the
  // renderer's; GUEST ones (ctx 0: the display's surfaces, made with the GUEST_HANDLE flag) are only made known, so
  // that a context can attach them. create_blob borrows the entries only for the call; a backend retaining the layout
  // must copy it. Command calls are serialized by the device; retire can arrive on another thread.
  int      (*create_blob)(xh_gpu3d *b, uint32_t ctx, uint32_t res, uint32_t blob_mem, uint32_t flags, uint64_t blob_id,
                          uint64_t size, const xh_gpu_entry *entries, unsigned nentries);
  /* Optional host-only preparation split. blob_prepare may run off the command
   * gate and must touch no renderer table; create_blob_prepared consumes the
   * preparation and runs the existing serialized import/bind/publication. */
  int      (*blob_prepare)(xh_gpu3d *b, const xh_gpu_entry *entries, unsigned nentries,
                           uint64_t blob_id, uint64_t size, xh_gpu3d_blob_prep **out);
  void     (*blob_prep_discard)(xh_gpu3d *b, xh_gpu3d_blob_prep *prep);
  int      (*create_blob_prepared)(xh_gpu3d *b, uint32_t ctx, uint32_t res, uint32_t blob_mem, uint32_t flags,
                                   uint64_t blob_id, uint64_t size, xh_gpu3d_blob_prep *prep);
  // Where a host blob is in the pool the guest knows (/arm-io/virtio-gpu drm-host-pool), and how to cache it.
  int      (*map_blob)(xh_gpu3d *b, uint32_t res, uint64_t *pool_offset, uint32_t *map_info);
  int      (*attach)(xh_gpu3d *b, uint32_t ctx, uint32_t res, bool attach);
  void     (*unref)(xh_gpu3d *b, uint32_t res);
  // Optional (NULL: none). The guest's word on who submits (OneiOSAdreno.cpp oneios_gpu_hint; drm2kgsl/oneios_gpu_policy.h
  // OG_HINT_*): byte 0 the task's role and DarwinBG, byte 1 the thread's QoS, byte 2 the time to the frame's deadline. Called
  // right after a context is made (CTX_CREATE's context_init bits 8-23; byte 2 is 0) and before each SUBMIT_3D (the command
  // header's three padding bytes). An older guest sends zeros.
  void     (*hint)(xh_gpu3d *b, uint32_t ctx, const uint8_t hint[3]);
  // Optional paired backend drain provider. Close only after host lanes
  // are parked. Poll may perform timeout=0 ioctls; no guaranteed syscall
  // wall-clock bound. Resume MUST be try-lock-only, with no ioctl,
  // callback, or device-lock acquisition. All return negative errno on
  // failure, -EAGAIN for retry; a successful close returns a nonzero ticket.
  int (*drain_close)(xh_gpu3d *b, uint64_t *ticket);
  int (*drain_poll)(xh_gpu3d *b, uint64_t ticket);
  int (*drain_resume)(xh_gpu3d *b, uint64_t ticket);
  // Set by the device before the first context.
  xh_gpu3d_retire retire;
  xh_virtio *dev;
};

// The virtio-gpu device with 3D (features VIRGL, RESOURCE_BLOB, CONTEXT_INIT, CREATE_GUEST_HANDLE; capsets from `b`).
// Its control queue is served by a thread of its own: a 3D command never runs in a vCPU's trap handler, and a
// command fenced on a context's ring is returned to the guest only when its fence retires (what crosvm does, and
// what UniXNU-droidvm's DroidVMVirtioGpu3D.cpp waits for). Guest blobs can be the scanout (SET_SCANOUT_BLOB); the 2D
// commands stay. With b == NULL it is xh_virtio_gpu_create's 2D device.
xh_virtio *xh_virtio_gpu_create_3d(uint64_t base, unsigned spi, unsigned width, unsigned height, xh_gpu3d *b);
// Host ingress gate for a future thermal quiesce provider. Closing parks
// the fast lane at a chain boundary and lets the previously dequeued slow
// work finish. Guest avail entries stay queued; no synthetic error/reply.
// Status is a HOST-only receipt: it says nothing about unfenced GPU work,
// backend autonomous submissions, KGSL reset, or device/IO completion.
// Calls are nonblocking try-lock operations, returning -EAGAIN on contention.
// The external caller must bound retries using CLOCK_BOOTTIME and verify
// ownership, backend drain, and safe resume independently. No live caller
// is enabled by this interface.
struct xh_gpu_gate_state {
  bool lanes_idle, host_drained, reset_invalidated;
  unsigned pending_fences, retiring_callbacks;
};
int xh_virtio_gpu_gate_close(xh_virtio *dev, uint64_t *ticket);
int xh_virtio_gpu_gate_status(xh_virtio *dev, uint64_t ticket, struct xh_gpu_gate_state *out);
int xh_virtio_gpu_gate_resume(xh_virtio *dev, uint64_t ticket);

// Combined host + backend GPU quiesce. One public ticket, independent
// backend ticket retained privately. 0 from close means ingress closed,
// not drained. Poll returns 0 only after both host and backend receipts;
// -EAGAIN means retry under the independent owner's BOOTTIME deadline.
// Terminal failure latches and never reopens ingress. Raw host resume
// cannot reopen a combined ticket. Resume must be explicitly authorized
// by the future supervisor, after CPU/thermal/IO conditions are verified.
// These in-process APIs do not certify global GPU idle, IO drain or
// safe temperature. No live caller or external control protocol yet.
int xh_virtio_gpu_quiesce_close(xh_virtio *dev, uint64_t *ticket);
int xh_virtio_gpu_quiesce_poll(xh_virtio *dev, uint64_t ticket);
int xh_virtio_gpu_quiesce_resume(xh_virtio *dev, uint64_t ticket);

// Test hook: waits until the 3D device's thread has nothing left to do.
// Do not call while the ingress gate is closed.
void xh_virtio_gpu_idle(xh_virtio *dev);
#ifdef XH_HOST_TEST
// Host-only regression hook: snapshot the in-memory VirtIO wait metrics.
// Never changes device state, no guest code or physical GPU required.
#include "gpu_fence_perf.h"
bool xh_virtio_gpu_fence_perf_snapshot(xh_virtio *dev, struct xh_fence_perf *out);
#endif

// gpu3d_kgsl.c: drm2kgsl on /dev/kgsl-3d0. Guest pages are imported through /dev/udmabuf from the RAM memfd
// (`ram_fd`, guest physical `ram_phys` at offset 0, `ram_size` bytes); host blobs (the contexts' shmem) are carved
// from the pool, a range of that memfd the kernel does not use: guest physical `pool_pa`, `pool_size` bytes,
// mapped at `pool_host` here. The memfd must carry F_SEAL_SHRINK (udmabuf refuses one without). NULL when there is
// no KGSL, no udmabuf, no dma heap or no drm2kgsl in this build; `why` says. One per process.
typedef void (*xh_gpu3d_log)(int level, const char *line);      // 0 error, 1 info, 2 debug
xh_gpu3d *xh_gpu3d_kgsl_open(int ram_fd, uint64_t ram_phys, uint64_t ram_size, void *pool_host, uint64_t pool_pa,
                             uint64_t pool_size, xh_gpu3d_log log, const char **why);
// gpu3d.c: guest physical segments of the RAM memfd as dma-bufs (/dev/udmabuf). The kernel caps one udmabuf at
// size_limit_mb MiB and list_limit runs of pages (64 and 1024 by default, and on the Galaxy S24 Ultra), so a blob
// becomes as many udmabufs ("chunks") as it needs, in the blob's order: a chunk ends where the next page would pass
// either limit. Adjacent segments are joined. The limits used are the kernel's (/sys/module/udmabuf/parameters) but
// never more than 64 MiB and 1024, so every host splits a blob the way the phone does.
typedef struct { int fd; uint64_t size; } xh_gpu_chunk;
// The chunks of a blob: their count (1 or more) and `*out` (malloc'ed; the caller closes the fds and frees it), or -1
// and errno (EINVAL: a segment outside the RAM or not whole pages, or the memfd without F_SEAL_SHRINK).
int xh_gpu3d_udmabufs(int ram_fd, uint64_t ram_phys, uint64_t ram_size, const xh_gpu_entry *entries, unsigned n, xh_gpu_chunk **out);
void xh_gpu3d_chunks_free(xh_gpu_chunk *chunks, unsigned n);
// One udmabuf of segments that fit one (E2BIG when they need more).
int xh_gpu3d_udmabuf(int ram_fd, uint64_t ram_phys, uint64_t ram_size, const xh_gpu_entry *entries, unsigned n);
// The limits in use: bytes and runs per udmabuf. Setting them is for the tests (0, 0 reads the kernel's again).
void xh_gpu3d_udmabuf_limits(uint64_t *bytes, unsigned *runs);
void xh_gpu3d_udmabuf_set_limits(uint64_t bytes, unsigned runs);
#endif
