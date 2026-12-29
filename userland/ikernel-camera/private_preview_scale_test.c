// SPDX-License-Identifier: GPL-3.0-or-later
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

typedef struct MockPixel {
  unsigned w,h;
  size_t stride[2];
  uint8_t *plane[2];
  uint32_t format;
  bool fail_lock;
  unsigned locks,unlocks;
} *CVPixelBufferRef;
static inline bool oneios_processed_nv12_output(CVPixelBufferRef p) {
  return p && (p->format==0x34323076u || p->format==0x34323066u) && p->w>=2 && p->h>=2 && !((p->w|p->h)&1) &&
      p->stride[0]>=p->w && p->stride[1]>=p->w;
}
static inline size_t CVPixelBufferGetWidthOfPlane(CVPixelBufferRef p,unsigned i) { return i?p->w/2:p->w; }
static inline size_t CVPixelBufferGetHeightOfPlane(CVPixelBufferRef p,unsigned i) { return i?p->h/2:p->h; }
static inline size_t CVPixelBufferGetBytesPerRowOfPlane(CVPixelBufferRef p,unsigned i) { return p->stride[i]; }
static inline int CVPixelBufferLockBaseAddress(CVPixelBufferRef p,unsigned flags) { assert(!flags); ++p->locks; return p->fail_lock; }
static inline void *CVPixelBufferGetBaseAddressOfPlane(CVPixelBufferRef p,unsigned i) { return p->plane[i]; }
static inline int CVPixelBufferUnlockBaseAddress(CVPixelBufferRef p,unsigned flags) { assert(!flags); ++p->unlocks; return 0; }
#define ONEIOS_GUEST_DELIVERY_COREVIDEO 1
#include "private_preview_scale.inc"

static uint32_t rng=0x13ddde77;
static uint8_t next(void) {
  rng^=rng<<13; rng^=rng>>17; rng^=rng<<5;
  return (uint8_t)rng;
}

// Independent exact area oracle, not the production indexed/Q7 filter.
// Pixel footprints are normalized by the original source sample dimensions.
static unsigned overlap(unsigned lo,unsigned hi,unsigned n,unsigned d) {
  unsigned a=n*d,b=a+d,start=lo>a?lo:a,end=hi<b?hi:b;
  return end>start?end-start:0;
}
static unsigned reference(const uint8_t *src,unsigned sw,unsigned sh,size_t ss,
                          unsigned dw,unsigned dh,unsigned x,unsigned y,unsigned ch,unsigned c) {
  uint64_t total=0,scale=(uint64_t)sw*sh;
  unsigned l=x*sw,r=l+sw,t=y*sh,b=t+sh;
  for(unsigned sy=t/dh;sy<(b+dh-1)/dh;++sy)
    for(unsigned sx=l/dw;sx<(r+dw-1)/dw;++sx)
      total+=(uint64_t)src[(size_t)sy*ss+(size_t)sx*ch+c]*overlap(t,b,sy,dh)*overlap(l,r,sx,dw);
  return (unsigned)((total+scale/2)/scale);
}

static void compare_plane(unsigned sw,unsigned sh,unsigned dw,unsigned dh,unsigned channels) {
  size_t ss=sw*channels+13,ds=dw*channels+17,ns=ss*sh,nd=ds*(dh+8);
  uint8_t *src=malloc(ns),*v=malloc(nd),*s=malloc(nd);
  assert(src&&v&&s);
  for (size_t i=0;i<ns;++i) src[i]=next();
  memset(v,0x5a,nd); memset(s,0x5a,nd);
  assert(oneios_guest_scale_plane(src,sw,sh,ss,v,dw,dh,ds,channels,true));
  assert(oneios_guest_scale_plane(src,sw,sh,ss,s,dw,dh,ds,channels,false));
  assert(!memcmp(v,s,nd));
  for(unsigned y=0;y<dh;++y) {
    for(unsigned x=0;x<dw;++x)
      for(unsigned c=0;c<channels;++c) {
        unsigned expected=reference(src,sw,sh,ss,dw,dh,x,y,channels,c);
        int delta=(int)v[(size_t)y*ds+(size_t)x*channels+c]-(int)expected;
        assert(delta>=-2 && delta<=2);
      }
    for(size_t j=(size_t)dw*channels;j<ds;++j) assert(v[(size_t)y*ds+j]==0x5a);
  }
  for(size_t i=ds*dh;i<nd;++i) assert(v[i]==0x5a);
  if(channels==2) {
    for(unsigned y=0;y<sh;++y) for(unsigned x=0;x<sw;++x) {
      src[(size_t)y*ss+2*x]=17;src[(size_t)y*ss+2*x+1]=235;
    }
    assert(oneios_guest_scale_plane(src,sw,sh,ss,v,dw,dh,ds,channels,true));
    for(unsigned y=0;y<dh;++y) for(unsigned x=0;x<dw;++x) {
      assert(v[(size_t)y*ds+2*x]==17); assert(v[(size_t)y*ds+2*x+1]==235);
    }
  }
  free(src);free(v);free(s);
}

static void test_scope(void) {
  const unsigned sw=3840,sh=2160,dw=2944,dh=1656;
  size_t srcBytes=(size_t)sw*sh*3/2,ds=dw+64;
  uint8_t *src=malloc(srcBytes),*y=malloc(ds*(dh+8)),*uv=malloc(ds*(dh/2+8));
  assert(src&&y&&uv); memset(src,37,srcBytes);memset(y,0x5a,ds*(dh+8));memset(uv,0x5a,ds*(dh/2+8));
  struct MockPixel p={dw,dh,{ds,ds},{y,uv},0x34323076u,false,0,0};
  // Only actual PRIVATE secondary scope. Full-size primary, other ratios, and
  // failed format/geometry go through the ordinary provider path.
  assert(!oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,false));
  p.format=0x78343230u;assert(!oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,true)); // x420/P010 excluded
  p.format=0x34323076u; // actual 420v log shape
  p.w=dw+2;assert(!oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,true));p.w=dw;
  assert(!p.locks&&!p.unlocks&&y[0]==0x5a&&uv[0]==0x5a);
#if defined(ONEIOS_AREA_NEON)||defined(ONEIOS_AREA_SSSE3)
  p.fail_lock=true;
  assert(!oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,true));
  assert(p.locks==1&&!p.unlocks);
  p.fail_lock=false;p.plane[1]=NULL;
  assert(!oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,true));
  assert(p.locks==2&&p.unlocks==1&&y[0]==0x5a);
  p.plane[1]=uv;
  assert(oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,true));
  assert(p.locks==3&&p.unlocks==2);
  p.format=0x34323066u; // same byte-plane layout in the 420f pool
  assert(oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,true));
  assert(p.locks==4&&p.unlocks==3);
  for(unsigned r=0;r<dh;++r) {
    for(unsigned x=0;x<dw;++x) assert(y[(size_t)r*ds+x]==37);
    for(size_t x=dw;x<ds;++x) assert(y[(size_t)r*ds+x]==0x5a);
  }
  for(size_t i=ds*dh;i<ds*(dh+8);++i) assert(y[i]==0x5a);
  for(unsigned r=0;r<dh/2;++r) {
    for(unsigned x=0;x<dw;++x) assert(uv[(size_t)r*ds+x]==37);
    for(size_t x=dw;x<ds;++x) assert(uv[(size_t)r*ds+x]==0x5a);
  }
  for(size_t i=ds*(dh/2);i<ds*(dh/2+8);++i) assert(uv[i]==0x5a);
#endif
  free(src);free(y);free(uv);
}

int main(void) {
  assert(!oneios_area_geometry(3840,2160,1920,1080,3840,1920,1)); // ratio too large
  assert(!oneios_area_geometry(3840,2160,2944,1658,3840,2944,1)); // nonmatching aspect/crop
  assert(!oneios_area_geometry(3840,2160,3840,2160,3840,3840,1)); // primary exact
  assert(!oneios_area_geometry(3840,2160,2944,1656,3839,2944,1));
  assert(!oneios_area_geometry(3840,2160,2944,1656,3840,2943,1));
  assert(!oneios_area_geometry(31,31,24,24,31,24,1)); // vector row too short
  assert(!oneios_area_geometry(64,64,50,50,64,50,1)); // non-vector tail fallback
  compare_plane(3840,2160,2944,1656,1);
  compare_plane(1920,1080,1472,828,2);
  compare_plane(48,48,32,32,1); // ratio bound and right-edge table clamping
  compare_plane(24,24,16,16,2);
  compare_plane(64,64,48,48,1);
  compare_plane(65,65,64,64,1); // near-unity normalized weights
  test_scope();
  return 0;
}
