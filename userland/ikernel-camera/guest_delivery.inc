// SPDX-License-Identifier: GPL-3.0-or-later
// Pure helper shared by the generated camera provider and its cloud C fixture.
// A full-stride plane need not enter GCD merely to split one contiguous copy.
// A cropped/padded row must keep the established row-copy path.
static inline bool oneios_guest_copy_packed_plane(void *dst, size_t dstStride,
                                           const void *src, size_t srcStride,
                                           size_t rowBytes, size_t rows) {
  if (!dst || !src || !rowBytes || !rows ||
      dstStride != rowBytes || srcStride != rowBytes || rows > SIZE_MAX / rowBytes)
    return false;
  memcpy(dst, src, rows * rowBytes);
  return true;
}

// Opt in per frame, not per process/thread. A resized or padded NV12 buffer,
// other mode, Photo/Still, or a lock/address failure follows the prior fill path.
// Make no writes before both destinations have been validated under the lock.
#ifdef ONEIOS_GUEST_DELIVERY_COREVIDEO
// A native companion is already exact FHD NV12 from the matching shutter.
// Copy visible bytes into the independent bound Fig pool, preserving padding.
// Range/color attachments remain the same as the original secondary path.
static inline bool oneios_guest_fill_private_companion(CVPixelBufferRef pixel,
                                                        const uint8_t *src,bool scope) {
  const size_t w=1920u,h=1080u;
  if (!scope || !src || !oneios_processed_nv12_output(pixel) ||
      CVPixelBufferGetWidthOfPlane(pixel,0)!=w || CVPixelBufferGetHeightOfPlane(pixel,0)!=h) return false;
  const size_t ys=CVPixelBufferGetBytesPerRowOfPlane(pixel,0),uvs=CVPixelBufferGetBytesPerRowOfPlane(pixel,1);
  if (ys<w || uvs<w || ys>SIZE_MAX/h || uvs>SIZE_MAX/(h/2)) return false;
  if (CVPixelBufferLockBaseAddress(pixel,0)) return false;
  uint8_t *y=CVPixelBufferGetBaseAddressOfPlane(pixel,0),*uv=CVPixelBufferGetBaseAddressOfPlane(pixel,1);
  bool copied=y && uv;
  if (copied) {
    if (!oneios_guest_copy_packed_plane(y,ys,src,w,w,h))
      for (size_t r=0;r<h;++r) memcpy(y+r*ys,src+r*w,w);
    const uint8_t *srcUV=src+w*h;
    if (!oneios_guest_copy_packed_plane(uv,uvs,srcUV,w,w,h/2))
      for (size_t r=0;r<h/2;++r) memcpy(uv+r*uvs,srcUV+r*w,w);
  }
  CVPixelBufferUnlockBaseAddress(pixel,0);
  return copied;
}

static inline bool oneios_guest_fill_private_packed(CVPixelBufferRef pixel,
                                                    const uint8_t *src,
                                                    size_t width, size_t height,
                                                    bool privateUHD60) {
  if (!privateUHD60 || !src || width!=3840 || height!=2160 ||
      !oneios_processed_nv12_output(pixel) ||
      CVPixelBufferGetWidthOfPlane(pixel,0)!=width ||
      CVPixelBufferGetHeightOfPlane(pixel,0)!=height ||
      CVPixelBufferGetBytesPerRowOfPlane(pixel,0)!=width ||
      CVPixelBufferGetBytesPerRowOfPlane(pixel,1)!=width)
    return false;
  if (CVPixelBufferLockBaseAddress(pixel,0)) return false;
  void *y=CVPixelBufferGetBaseAddressOfPlane(pixel,0), *uv=CVPixelBufferGetBaseAddressOfPlane(pixel,1);
  bool copied=y && uv &&
      oneios_guest_copy_packed_plane(y,width,src,width,width,height) &&
      oneios_guest_copy_packed_plane(uv,width,src+width*height,width,width,height/2);
  CVPixelBufferUnlockBaseAddress(pixel,0);
  return copied;
}
#endif

struct OneIOSGuestTiming { uint64_t samples, sumNs, maxNs; };
static void oneios_guest_timing_note(struct OneIOSGuestTiming *timing,
                                     uint64_t start, uint64_t end) {
  if (!start || end < start) return;
  uint64_t elapsed = end - start;
  ++timing->samples;
  timing->sumNs += elapsed;
  if (elapsed > timing->maxNs) timing->maxNs = elapsed;
}
static uint64_t oneios_guest_timing_avg_us(const struct OneIOSGuestTiming *timing) {
  return timing->samples ? timing->sumNs / timing->samples / 1000 : 0;
}

// Bounded GPU/decoder pool ownership remains unchanged; we never expose the shared mmap
// to Fig callbacks. The two prepared output buffers remain separately owned.
#define OneIOSGuestPrivatePairMax 2u
