// SPDX-License-Identifier: GPL-3.0-or-later
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
typedef struct MockPixel {
  size_t width,height,strides[2];
  void *planes[2];
  bool nv12, lockFails;
  unsigned locks,unlocks;
} *CVPixelBufferRef;
static bool oneios_processed_nv12_output(CVPixelBufferRef p) { return p && p->nv12; }
static size_t CVPixelBufferGetWidthOfPlane(CVPixelBufferRef p, unsigned i) { return i?p->width/2:p->width; }
static size_t CVPixelBufferGetHeightOfPlane(CVPixelBufferRef p, unsigned i) { return i?p->height/2:p->height; }
static size_t CVPixelBufferGetBytesPerRowOfPlane(CVPixelBufferRef p, unsigned i) { return p->strides[i]; }
static int CVPixelBufferLockBaseAddress(CVPixelBufferRef p, unsigned flags) { assert(!flags); ++p->locks; return p->lockFails; }
static void *CVPixelBufferGetBaseAddressOfPlane(CVPixelBufferRef p, unsigned i) { return p->planes[i]; }
static int CVPixelBufferUnlockBaseAddress(CVPixelBufferRef p, unsigned flags) { assert(!flags); ++p->unlocks; return 0; }
#define ONEIOS_GUEST_DELIVERY_COREVIDEO 1
#include "guest_delivery.inc"

static void test_private_scope(void) {
  const size_t w=3840,h=2160,ybytes=w*h, bytes=ybytes*3/2;
  uint8_t *src=malloc(bytes),*dst=malloc(bytes);
  assert(src&&dst);
  for (size_t i=0; i<bytes; ++i) src[i]=(uint8_t)((i*13)^(i>>9));
  memset(dst,0x5a,bytes);
  struct MockPixel p={w,h,{w,w},{dst,dst+ybytes},true,false,0,0};
  // Every ordinary mode and still keeps its old fill function, even at UHD dimensions.
  assert(!oneios_guest_fill_private_packed(&p,src,w,h,false));
  assert(!p.locks&&!p.unlocks&&dst[0]==0x5a);
  assert(!oneios_guest_fill_private_packed(&p,src,1920,1080,true));
  p.width=2944;p.height=1656;
  assert(!oneios_guest_fill_private_packed(&p,src,w,h,true));
  p.width=w;p.height=h;p.strides[1]=w+64;
  assert(!oneios_guest_fill_private_packed(&p,src,w,h,true));
  p.strides[1]=w;p.nv12=false;
  assert(!oneios_guest_fill_private_packed(&p,src,w,h,true));
  assert(!p.locks&&!p.unlocks&&dst[0]==0x5a);
  p.nv12=true;p.lockFails=true;
  assert(!oneios_guest_fill_private_packed(&p,src,w,h,true));
  assert(p.locks==1 && p.unlocks==0);
  p.lockFails=false;p.planes[1]=NULL;
  assert(!oneios_guest_fill_private_packed(&p,src,w,h,true));
  assert(p.locks==2&&p.unlocks==1);
  for (size_t i=0;i<bytes;++i) assert(dst[i]==0x5a);
  p.planes[1]=dst+ybytes;
  assert(oneios_guest_fill_private_packed(&p,src,w,h,true));
  assert(p.locks==3&&p.unlocks==2&&!memcmp(src,dst,bytes));
  free(src);free(dst);
}

static void test_companion_scope(void) {
  const size_t w=1920,h=1080,n=w*h*3/2;
  uint8_t *src=malloc(n);assert(src);
  for(size_t i=0;i<n;++i)src[i]=(uint8_t)((i*23u)^(i>>7));
  for(unsigned padded=0;padded<=1;++padded) {
    size_t ys=w+(padded?47:0),uvs=w+(padded?31:0);
    size_t yn=ys*h,un=uvs*(h/2);
    uint8_t *y=malloc(yn+2),*uv=malloc(un+2);assert(y&&uv);
    memset(y,0x5a,yn+2);memset(uv,0x5a,un+2);
    struct MockPixel p={w,h,{ys,uvs},{y+1,uv+1},true,false,0,0};
    assert(!oneios_guest_fill_private_companion(&p,NULL,true));
    assert(!oneios_guest_fill_private_companion(&p,src,false));
    p.width=3840;assert(!oneios_guest_fill_private_companion(&p,src,true));p.width=w;
    p.nv12=false;assert(!oneios_guest_fill_private_companion(&p,src,true));p.nv12=true;
    p.strides[1]=w-1;assert(!oneios_guest_fill_private_companion(&p,src,true));p.strides[1]=uvs;
    assert(!p.locks&&!p.unlocks);
    p.lockFails=true;assert(!oneios_guest_fill_private_companion(&p,src,true));
    assert(p.locks==1&&p.unlocks==0);
    p.lockFails=false;p.planes[1]=NULL;assert(!oneios_guest_fill_private_companion(&p,src,true));
    assert(p.locks==2&&p.unlocks==1);
    for(size_t i=0;i<yn+2;++i)assert(y[i]==0x5a);
    for(size_t i=0;i<un+2;++i)assert(uv[i]==0x5a);
    p.planes[1]=uv+1;assert(oneios_guest_fill_private_companion(&p,src,true));
    assert(p.locks==3&&p.unlocks==2);
    for(size_t r=0;r<h;++r) {
      assert(!memcmp(y+1+r*ys,src+r*w,w));
      for(size_t x=w;x<ys;++x)assert(y[1+r*ys+x]==0x5a);
    }
    for(size_t r=0;r<h/2;++r) {
      assert(!memcmp(uv+1+r*uvs,src+w*h+r*w,w));
      for(size_t x=w;x<uvs;++x)assert(uv[1+r*uvs+x]==0x5a);
    }
    assert(y[0]==0x5a&&y[yn+1]==0x5a&&uv[0]==0x5a&&uv[un+1]==0x5a);
    free(y);free(uv);
  }
  free(src);
}

int main(void) {
  test_companion_scope();
  // Exercise full-size UHD luma and chroma, smaller FHD, and one-row edge.
  const size_t pairs[][2] = {{3840,2160},{3840,1080},{1920,1080},{1920,540},{2,1}};
  for (size_t i=0; i<sizeof(pairs)/sizeof(pairs[0]); ++i) {
    const size_t width=pairs[i][0], rows=pairs[i][1], size=width*rows;
    uint8_t *src=malloc(size), *dst=malloc(size+2);
    assert(src && dst);
    for (size_t x=0; x<size; ++x) src[x]=(uint8_t)((x*17u) ^ (x>>10));
    memset(dst,0x5a,size+2);
    assert(oneios_guest_copy_packed_plane(dst+1,width,src,width,width,rows));
    assert(!memcmp(dst+1,src,size) && dst[0]==0x5a && dst[size+1]==0x5a);
    // The caller must use the existing row/scale fallback for padded/cropped geometry.
    memset(dst,0x5a,size+2);
    assert(!oneios_guest_copy_packed_plane(dst+1,width+64,src,width,width,rows));
    assert(!oneios_guest_copy_packed_plane(dst+1,width,src,width+64,width,rows));
    assert(!oneios_guest_copy_packed_plane(dst+1,width,src,width,width-1,rows));
    for (size_t x=0; x<size+2; ++x) assert(dst[x]==0x5a);
    free(src); free(dst);
  }
  uint8_t a[4]={0}, b[4]={1,2,3,4};
  assert(!oneios_guest_copy_packed_plane(a,2,b,2,2,SIZE_MAX));
  assert(!oneios_guest_copy_packed_plane(a,2,b,2,0,2));
  assert(!oneios_guest_copy_packed_plane(NULL,2,b,2,2,2));
  assert(!oneios_guest_copy_packed_plane(a,2,NULL,2,2,2));
  struct OneIOSGuestTiming t={0};
  assert(oneios_guest_timing_avg_us(&t)==0);
  oneios_guest_timing_note(&t,0,1000000); // unavailable start ignored
  oneios_guest_timing_note(&t,5000,4000); // invalid monotonic duration ignored
  assert(t.samples==0);
  oneios_guest_timing_note(&t,1000,4000);
  oneios_guest_timing_note(&t,5000,14000);
  assert(t.samples==2 && t.sumNs==12000 && t.maxNs==9000);
  assert(oneios_guest_timing_avg_us(&t)==6);
  assert(OneIOSGuestPrivatePairMax==2);
  test_private_scope();
  return 0;
}
