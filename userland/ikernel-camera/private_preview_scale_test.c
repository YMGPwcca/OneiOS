// SPDX-License-Identifier: GPL-3.0-or-later
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>
#include <stdio.h>
#include <time.h>

// Model dispatch_apply_f with a real reusable six-worker host pool. This
// verifies concurrent independent strips and measures steady-state overhead;
// it is not a timing claim for iOS Grand Central Dispatch.
typedef int dispatch_queue_t;
#define DISPATCH_QUEUE_PRIORITY_DEFAULT 0
#define dispatch_get_global_queue(priority, flags) 0
enum { HostWorkers=6 };
static pthread_t host_threads[HostWorkers];
static pthread_mutex_t host_lock=PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t host_work=PTHREAD_COND_INITIALIZER,host_done=PTHREAD_COND_INITIALIZER;
static size_t host_next,host_count,host_remaining,host_generation;
static bool host_stop;
static void *host_context;
static void (*host_callback)(void *,size_t);

static void *host_worker(void *opaque) {
  (void)opaque;
  size_t generation=0;
  assert(!pthread_mutex_lock(&host_lock));
  for (;;) {
    while (!host_stop && generation==host_generation) assert(!pthread_cond_wait(&host_work,&host_lock));
    if (host_stop) break;
    generation=host_generation;
    // Reverse index scheduling detects unwanted dependence on prior strips.
    while (host_next<host_count) {
      size_t i=host_count-(++host_next);
      void *context=host_context;
      void (*fn)(void *,size_t)=host_callback;
      assert(!pthread_mutex_unlock(&host_lock));
      fn(context,i);
      assert(!pthread_mutex_lock(&host_lock));
      if (!--host_remaining) assert(!pthread_cond_signal(&host_done));
    }
  }
  assert(!pthread_mutex_unlock(&host_lock));
  return NULL;
}

static void host_start(void) {
  for(unsigned i=0;i<HostWorkers;++i) assert(!pthread_create(&host_threads[i],NULL,host_worker,NULL));
}

static void host_finish(void) {
  assert(!pthread_mutex_lock(&host_lock));
  assert(!host_remaining);
  host_stop=true;
  assert(!pthread_cond_broadcast(&host_work));
  assert(!pthread_mutex_unlock(&host_lock));
  for(unsigned i=0;i<HostWorkers;++i) assert(!pthread_join(host_threads[i],NULL));
}

static void dispatch_apply_f(size_t count,dispatch_queue_t queue,void *context,void (*fn)(void *,size_t)) {
  (void)queue;
  assert(count && count<=HostWorkers);
  assert(!pthread_mutex_lock(&host_lock));
  assert(!host_remaining);
  host_context=context;host_callback=fn;
  host_count=host_remaining=count;host_next=0;++host_generation;
  assert(!pthread_cond_broadcast(&host_work));
  while(host_remaining) assert(!pthread_cond_wait(&host_done,&host_lock));
  assert(!pthread_mutex_unlock(&host_lock));
}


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
#include "guest_delivery.inc"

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

// Compare the two- and three-row paths against the original three-tap Q7
// expression for all normalized coefficient triples, including 128 and 0.
// Padded destination and NULL unused third input exercise the no-read path.
static void compare_vertical(void) {
  enum { Bytes=64,Padding=19 };
  uint8_t input[3][Bytes],expected[Bytes+Padding],out[Bytes+Padding];
  for(unsigned i=0;i<3;++i) for(unsigned x=0;x<Bytes;++x)
    input[i][x]=x%4==0?0:x%4==1?255:next();
  for(unsigned wa=0;wa<=128;++wa) for(unsigned wb=0;wb<=128-wa;++wb) {
    unsigned wc=128-wa-wb;
    struct OneIOSAreaTap p={{0,1,2},{(uint8_t)wa,(uint8_t)wb,(uint8_t)wc}};
    memset(expected,0x5a,sizeof(expected));
    for(unsigned x=0;x<Bytes;++x)
      expected[x]=(uint8_t)((input[0][x]*wa+input[1][x]*wb+input[2][x]*wc+64)/128);
    for(unsigned vector=0;vector<=1;++vector) {
      memset(out,0x5a,sizeof(out));
      oneios_area_vertical(input[0],input[1],wc?input[2]:NULL,out,Bytes,&p,vector!=0);
      assert(!memcmp(out,expected,sizeof(out)));
    }
  }
}

// Preserve the original exact Q7 computation as a fixture-only oracle.
// This independently selects all three vertical rows (even zero weights)
// and applies the previous arithmetic to every destination byte.
static void original_q7_plane(const uint8_t *src,unsigned sw,unsigned sh,size_t ss,
                               uint8_t *dst,unsigned dw,unsigned dh,size_t ds,unsigned channels) {
  struct OneIOSAreaPlane p;
  assert(oneios_area_prepare(&p,src,sw,sh,ss,dst,dw,dh,ds,channels));
  uint8_t rows[ONEIOS_AREA_TAPS][ONEIOS_AREA_MAX_ROW];
  unsigned cached[ONEIOS_AREA_TAPS]={UINT_MAX,UINT_MAX,UINT_MAX};
  for(unsigned y=0;y<dh;++y) {
    struct OneIOSAreaTap t=oneios_area_tap(sh,dh,y);
    const uint8_t *row[ONEIOS_AREA_TAPS];
    for(unsigned i=0;i<ONEIOS_AREA_TAPS;++i) {
      unsigned from=t.index[i],slot=from%ONEIOS_AREA_TAPS;
      if(cached[slot]!=from) {
        oneios_area_horizontal(src+(size_t)from*ss,rows[slot],p.blocks,p.bytes,false);
        cached[slot]=from;
      }
      row[i]=rows[slot];
    }
    for(unsigned x=0;x<p.bytes;++x) {
      unsigned sum=row[0][x]*t.weight[0]+row[1][x]*t.weight[1]+row[2][x]*t.weight[2];
      dst[(size_t)y*ds+x]=(uint8_t)((sum+64)/128);
    }
  }
}

// Compare against the original serial per-plane scalar arithmetic and
// independent destination strides. Include extended rows and row padding in
// equality checks, then repeat with the vector and parallel combinations.
static void compare_pair(unsigned sw,unsigned sh,unsigned dw,unsigned dh) {
  size_t sY=sw+19,sUV=sw+37,dY=dw+33,dUV=dw+57;
  size_t srcBytes=sY*sh+sUV*(sh/2),yBytes=dY*(dh+4),uvBytes=dUV*(dh/2+3);
  uint8_t *src=malloc(srcBytes),*y=malloc(yBytes),*uv=malloc(uvBytes),*sy=malloc(yBytes),*suv=malloc(uvBytes);
  assert(src&&y&&uv&&sy&&suv);
  for(size_t i=0;i<srcBytes;++i) src[i]=next();
  memset(sy,0x5a,yBytes);memset(suv,0x5a,uvBytes);
  original_q7_plane(src,sw,sh,sY,sy,dw,dh,dY,1);
  original_q7_plane(src+sY*sh,sw/2,sh/2,sUV,suv,dw/2,dh/2,dUV,2);
  for(unsigned vector=0;vector<=1;++vector) for(unsigned jobs=0;jobs<=2;++jobs) {
    memset(y,0x5a,yBytes);memset(uv,0x5a,uvBytes);
    assert(oneios_guest_scale_pair(src,sw,sh,sY,sUV,y,uv,dw,dh,dY,dUV,vector!=0,jobs));
    assert(!memcmp(sy,y,yBytes)&&!memcmp(suv,uv,uvBytes));
  }
  // A bad geometry must run no strip and must not modify either plane.
  assert(!oneios_guest_scale_pair(src,sw,sh,sY,sUV,y,uv,dw,dh,dw-1,dUV,true,1));
  assert(!oneios_guest_scale_pair(src,sw,sh,sY,sUV,y,uv,dw,dh,dY,dw-1,true,1));
  assert(!oneios_guest_scale_pair(src,sw,sh,sY,sUV,y,uv,dw,dh,dY,dUV,true,3));
  assert(!memcmp(sy,y,yBytes)&&!memcmp(suv,uv,uvBytes));
  free(src);free(y);free(uv);free(sy);free(suv);
}

// Independent normalized Q7 oracle: horizontal half/half then vertical
// half/half. A single 4-tap round is not the same at rounding edges.
static void reference_half(const uint8_t *src,size_t ss,uint8_t *dst,size_t ds,
                            unsigned dw,unsigned dh,unsigned channels) {
  for(unsigned y=0;y<dh;++y) for(unsigned x=0;x<dw;++x) for(unsigned c=0;c<channels;++c) {
    size_t i=(size_t)y*2u*ss+2u*x*channels+c;
    unsigned top=(src[i]*64u+src[i+channels]*64u+64u)/128u;
    unsigned bottom=(src[i+ss]*64u+src[i+ss+channels]*64u+64u)/128u;
    dst[(size_t)y*ds+(size_t)x*channels+c]=(uint8_t)((top*64u+bottom*64u+64u)/128u);
  }
}
static void compare_half_pair(unsigned sw,unsigned sh) {
  unsigned dw=sw/2,dh=sh/2;
  size_t sY=sw+19,sUV=sw+37,dY=dw+33,dUV=dw+57;
  size_t srcBytes=sY*sh+sUV*(sh/2),yBytes=dY*(dh+4),uvBytes=dUV*(dh/2+3);
  uint8_t *src=malloc(srcBytes),*y=malloc(yBytes),*uv=malloc(uvBytes),*sy=malloc(yBytes),*suv=malloc(uvBytes);
  assert(src&&y&&uv&&sy&&suv);
  for(size_t i=0;i<srcBytes;++i) src[i]=next();
  // Explicit saturated, odd-rounding, distinct U/V patterns on unaligned
  // UV rows alongside random full-frame values.
  for(unsigned r=0;r<sh/2;++r) for(unsigned x=0;x<sw;x+=4) {
    uint8_t *p=src+sY*sh+r*sUV+x;
    if (x%16==0) { p[0]=0;p[1]=255;p[2]=(uint8_t)(r&1u);p[3]=254; }
  }
  memset(sy,0x5a,yBytes);memset(suv,0x5a,uvBytes);
  reference_half(src,sY,sy,dY,dw,dh,1);
  reference_half(src+sY*sh,sUV,suv,dUV,dw/2,dh/2,2);
  for(unsigned vector=0;vector<=1;++vector) {
    memset(y,0x5a,yBytes);memset(uv,0x5a,uvBytes);
    assert(oneios_guest_half_pair(src,sw,sh,sY,sUV,y,uv,dw,dh,dY,dUV,vector!=0));
    assert(!memcmp(sy,y,yBytes)&&!memcmp(suv,uv,uvBytes));
  }
  assert(!oneios_guest_half_pair(src,sw,sh,sY,sUV,y,uv,dw,dh,dw-1,dUV,true));
  assert(!oneios_guest_half_pair(src,sw,sh,sY,sUV,y,uv,dw,dh,dY,dw-1,true));
  assert(!oneios_guest_half_pair(src,sw,sh,sw-1,sUV,y,uv,dw,dh,dY,dUV,true));
  assert(!oneios_guest_half_pair(src,sw,sh,sY,SIZE_MAX,y,uv,dw,dh,dY,dUV,true));
  assert(!oneios_guest_half_pair(src,sw,sh,sY,sUV,y,uv,dw,dh-2,dY,dUV,true));
  assert(!oneios_guest_half_pair(src,sw,sh,sY,sUV,y,NULL,dw,dh,dY,dUV,true));
  assert(!memcmp(sy,y,yBytes)&&!memcmp(suv,uv,uvBytes));
  free(src);free(y);free(uv);free(sy);free(suv);
}
static void test_half_scope(void) {
  const unsigned sw=3840,sh=2160,dw=1920,dh=1080;
  size_t srcBytes=(size_t)sw*sh*3/2,ds=dw+64;
  uint8_t *src=malloc(srcBytes),*y=malloc(ds*(dh+8)),*uv=malloc(ds*(dh/2+8));
  assert(src&&y&&uv);memset(src,37,srcBytes);memset(y,0x5a,ds*(dh+8));memset(uv,0x5a,ds*(dh/2+8));
  struct MockPixel p={dw,dh,{ds,ds},{y,uv},0x34323076u,false,0,0};
  bool half=true;
  assert(!oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,false,true,&half)&&!half);
  assert(!oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,true,false,&half)&&!half);
  p.format=0x78343230u;
  assert(!oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,true,true,&half)&&!half);
  p.format=0x34323076u;p.w=dw+2;
  assert(!oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,true,true,&half)&&!half);
  p.w=dw;
  assert(!p.locks&&!p.unlocks&&y[0]==0x5a&&uv[0]==0x5a);
#if defined(ONEIOS_AREA_NEON)||defined(ONEIOS_AREA_SSSE3)
  p.fail_lock=true;
  assert(!oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,true,true,&half)&&!half);
  assert(p.locks==1&&!p.unlocks);
  p.fail_lock=false;p.plane[1]=NULL;
  assert(!oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,true,true,&half)&&!half);
  assert(p.locks==2&&p.unlocks==1&&y[0]==0x5a);
  p.plane[1]=uv;
  assert(oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,true,true,&half)&&half);
  assert(p.locks==3&&p.unlocks==2);
  p.format=0x34323066u;
  assert(oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,true,true,&half)&&half);
  assert(p.locks==4&&p.unlocks==3);
  for(unsigned i=0;i<dh+8;++i) for(size_t x=0;x<ds;++x)
    assert(y[(size_t)i*ds+x] == (i<dh&&x<dw?37:0x5a));
  for(unsigned i=0;i<dh/2+8;++i) for(size_t x=0;x<ds;++x)
    assert(uv[(size_t)i*ds+x] == (i<dh/2&&x<dw?37:0x5a));
#endif
  free(src);free(y);free(uv);
}


static void compare_fused(bool padded) {
  const unsigned w=3840,h=2160,hw=w/2,hh=h/2;
  const size_t len=(size_t)w*h,ps=w+(padded?19:0),pus=w+(padded?37:0),hs=hw+33,hus=hw+57;
  size_t a=ps*(h+3),b=pus*(hh+3),c=hs*(hh+3),d=hus*(hh/2+3);
  uint8_t *src=malloc(len*3/2),*py=malloc(a),*pu=malloc(b),*sy=malloc(c),*su=malloc(d),*ry=malloc(c),*ru=malloc(d);
  assert(src&&py&&pu&&sy&&su&&ry&&ru);
  for(size_t i=0;i<len*3/2;++i) src[i]=next();
  memset(ry,0x5a,c);memset(ru,0x5a,d);
  reference_half(src,w,ry,hs,hw,hh,1);
  reference_half(src+len,w,ru,hus,hw/2,hh/2,2);
  for(unsigned vector=0;vector<=1;++vector) {
    memset(py,0x5a,a);memset(pu,0x5a,b);memset(sy,0x5a,c);memset(su,0x5a,d);
    assert(oneios_guest_fused_pair(src,w,h,py,pu,ps,pus,sy,su,hs,hus,vector!=0));
    for(unsigned y=0;y<h+3;++y) {
      if(y<h)assert(!memcmp(py+y*ps,src+(size_t)y*w,w));
      for(size_t x=y<h?w:0;x<ps;++x)assert(py[y*ps+x]==0x5a);
    }
    for(unsigned y=0;y<hh+3;++y) {
      if(y<hh)assert(!memcmp(pu+y*pus,src+len+(size_t)y*w,w));
      for(size_t x=y<hh?w:0;x<pus;++x)assert(pu[y*pus+x]==0x5a);
    }
    assert(!memcmp(sy,ry,c)&&!memcmp(su,ru,d));
  }
  // Every destination and overlap is checked before either image is written.
  assert(!oneios_guest_fused_pair(src,w,h,py,pu,w-1,pus,sy,su,hs,hus,true));
  assert(!oneios_guest_fused_pair(src,w,h,py,pu,ps,pus,sy,su,hw-1,hus,true));
  assert(!oneios_guest_fused_pair(src,w,h,py,pu,ps,pus,sy,su,hs,SIZE_MAX,true));
  assert(!oneios_guest_fused_pair(src,w,h,py,NULL,ps,pus,sy,su,hs,hus,true));
  assert(!oneios_guest_fused_pair(src,w,h,py,pu,ps,pus,sy,NULL,hs,hus,true));
  assert(!oneios_guest_fused_pair(src,w,h,py,pu,ps,pus,py,su,hs,hus,true));
  assert(!oneios_guest_fused_pair(src,w,h,py,pu,ps,pus,sy,src,hs,hus,true));
  assert(!memcmp(sy,ry,c)&&!memcmp(su,ru,d));
  if(!padded) {
    struct MockPixel primary={w,h,{ps,pus},{py,pu},0x34323076u,false,0,0};
    struct MockPixel secondary={hw,hh,{hs,hus},{sy,su},0x34323066u,false,0,0};
    assert(!oneios_guest_fill_private_fused(&primary,&secondary,src,w,h,false));
    assert(!oneios_guest_fill_private_fused(&primary,&primary,src,w,h,true));
    assert(!oneios_guest_fill_private_packed(&primary,src,w,h,false));
    assert(!primary.locks&&!secondary.locks);
#if defined(ONEIOS_AREA_NEON)||defined(ONEIOS_AREA_SSSE3)
    assert(oneios_guest_private_fusion_primary(&primary,w,h));
    secondary.w+=2;
    assert(!oneios_guest_fill_private_fused(&primary,&secondary,src,w,h,true));
    secondary.w=hw;secondary.format=0x78343230u;
    assert(!oneios_guest_fill_private_fused(&primary,&secondary,src,w,h,true));
    secondary.format=0x34323066u;primary.fail_lock=true;
    assert(!oneios_guest_fill_private_fused(&primary,&secondary,src,w,h,true));
    assert(primary.locks==1&&!primary.unlocks&&!secondary.locks);
    primary.fail_lock=false;secondary.fail_lock=true;
    memset(py,0x5a,a);memset(pu,0x5a,b);memset(sy,0x5a,c);memset(su,0x5a,d);
    assert(!oneios_guest_fill_private_fused(&primary,&secondary,src,w,h,true));
    assert(primary.locks==2&&primary.unlocks==1&&secondary.locks==1&&!secondary.unlocks);
    assert(py[0]==0x5a&&pu[0]==0x5a&&sy[0]==0x5a&&su[0]==0x5a);
    secondary.fail_lock=false;secondary.plane[1]=NULL;
    assert(!oneios_guest_fill_private_fused(&primary,&secondary,src,w,h,true));
    assert(primary.locks==3&&primary.unlocks==2&&secondary.locks==2&&secondary.unlocks==1);
    assert(py[0]==0x5a&&pu[0]==0x5a&&sy[0]==0x5a&&su[0]==0x5a);
    secondary.plane[1]=su;
    assert(oneios_guest_fill_private_fused(&primary,&secondary,src,w,h,true));
    assert(primary.locks==4&&primary.unlocks==3&&secondary.locks==3&&secondary.unlocks==2);
    assert(!memcmp(py,src,len)&&!memcmp(pu,src+len,len/2)&&!memcmp(sy,ry,c)&&!memcmp(su,ru,d));
    // In a failed or missing secondary, primary remains independently fillable;
    // a rejected primary never invalidates the actual valid secondary path.
    secondary.fail_lock=true;
    assert(!oneios_guest_fill_private_fused(&primary,&secondary,src,w,h,true));
    assert(oneios_guest_fill_private_packed(&primary,src,w,h,true));
    secondary.fail_lock=false;
    bool half=false;
    assert(oneios_guest_fill_private_scaled_preview(&secondary,src,w,h,true,true,&half)&&half);
    assert(!memcmp(py,src,len)&&!memcmp(pu,src+len,len/2)&&!memcmp(sy,ry,c)&&!memcmp(su,ru,d));
#endif
  }
  free(src);free(py);free(pu);free(sy);free(su);free(ry);free(ru);
}

static uint64_t benchmark_now(clockid_t clock) {
  struct timespec ts;
  assert(!clock_gettime(clock,&ts));
  return (uint64_t)ts.tv_sec*1000000000u+(uint64_t)ts.tv_nsec;
}
static int benchmark_order(const void *a,const void *b) {
  uint64_t x=*(const uint64_t *)a,y=*(const uint64_t *)b;
  return (x>y)-(x<y);
}

static void benchmark_pair(void) {
  enum { SW=3840,SH=2160,DW=2944,DH=1656,HW=1920,HH=1080,N=90 };
  size_t yStride=DW+128,uvStride=DW+128,halfStride=HW+128;
  size_t srcLen=(size_t)SW*SH*3/2;
  uint8_t *src=malloc(srcLen),*y=malloc(yStride*DH),*uv=malloc(uvStride*DH/2);
  uint8_t *hy=malloc(halfStride*HH),*huv=malloc(halfStride*HH/2);
  assert(src&&y&&uv&&hy&&huv);
  for(size_t i=0;i<srcLen;++i) src[i]=next();
  uint64_t wall[4][N],cpu[4][N];
  for(unsigned warm=0;warm<12;++warm) {
    unsigned config=warm%4;
    if(config==3) assert(oneios_guest_half_pair(src,SW,SH,SW,SW,hy,huv,HW,HH,halfStride,halfStride,true));
    else assert(oneios_guest_scale_pair(src,SW,SH,SW,SW,y,uv,DW,DH,yStride,uvStride,true,config));
  }
  // Interleave the existing 2944x1656 route with the experimental actual
  // FHD pool. This is a deliberate resolution/workload comparison, not an
  // equal-output or handset FPS claim.
  for(unsigned i=0;i<N;++i) for(unsigned j=0;j<4;++j) {
    unsigned config=(i+j)%4;
    uint64_t c=benchmark_now(CLOCK_PROCESS_CPUTIME_ID),start=benchmark_now(CLOCK_MONOTONIC);
    if(config==3) assert(oneios_guest_half_pair(src,SW,SH,SW,SW,hy,huv,HW,HH,halfStride,halfStride,true));
    else assert(oneios_guest_scale_pair(src,SW,SH,SW,SW,y,uv,DW,DH,yStride,uvStride,true,config));
    wall[config][i]=benchmark_now(CLOCK_MONOTONIC)-start;
    cpu[config][i]=benchmark_now(CLOCK_PROCESS_CPUTIME_ID)-c;
  }
  for(unsigned config=0;config<4;++config) {
    qsort(wall[config],N,sizeof(uint64_t),benchmark_order);
    qsort(cpu[config],N,sizeof(uint64_t),benchmark_order);
    printf("path=%s workers=%u UHD->%ux%u n=%u wall_ms p50=%.3f p95=%.3f cpu_ms p50=%.3f p95=%.3f\n",
           config==3?"half-q7":"area-q7",config==3?1:config?3*config:1,
           config==3?HW:DW,config==3?HH:DH,N,wall[config][N/2]/1e6,wall[config][(95*N+99)/100-1]/1e6,
           cpu[config][N/2]/1e6,cpu[config][(95*N+99)/100-1]/1e6);
  }
  free(src);free(y);free(uv);free(hy);free(huv);
}

// Same actual source and destination bytes for both modes, four rotating
// buffers to avoid a tiny warm working set. Measure only image work.
static void benchmark_fused(void) {
  enum { W=3840,H=2160,HW=W/2,HH=H/2,N=180,S=4 };
  const size_t len=(size_t)W*H,half=(size_t)HW*HH;
  uint8_t *src[S],*p[S],*q[S],*ref=malloc(half*3/2);
  assert(ref);
  for(unsigned j=0;j<S;++j) {
    src[j]=malloc(len*3/2);p[j]=malloc(len*3/2);q[j]=malloc(half*3/2);
    assert(src[j]&&p[j]&&q[j]);
    for(size_t i=0;i<len*3/2;++i)src[j][i]=next();
  }
  uint64_t wall[2][N],cpu[2][N];
  for(unsigned i=0;i<N+8;++i)for(unsigned m=0;m<2;++m){
    unsigned mode=(i+m)%2,j=(2*i+i/2+m)%S;
    uint64_t start=benchmark_now(CLOCK_MONOTONIC),c=benchmark_now(CLOCK_PROCESS_CPUTIME_ID);
    if(!mode) {
      memcpy(p[j],src[j],len);memcpy(p[j]+len,src[j]+len,len/2);
      assert(oneios_guest_half_pair(src[j],W,H,W,W,q[j],q[j]+half,HW,HH,HW,HW,true));
    } else assert(oneios_guest_fused_pair(src[j],W,H,p[j],p[j]+len,W,W,q[j],q[j]+half,HW,HW,true));
    uint64_t c1=benchmark_now(CLOCK_PROCESS_CPUTIME_ID),end=benchmark_now(CLOCK_MONOTONIC);
    if(i<8) {
      assert(!memcmp(src[j],p[j],len*3/2));
      reference_half(src[j],W,ref,HW,HW,HH,1);
      reference_half(src[j]+len,W,ref+half,HW,HW/2,HH/2,2);
      assert(!memcmp(ref,q[j],half*3/2));
    } else {
      wall[mode][i-8]=end-start;cpu[mode][i-8]=c1-c;
    }
  }
  for(unsigned mode=0;mode<2;++mode) {
    qsort(wall[mode],N,sizeof(uint64_t),benchmark_order);
    qsort(cpu[mode],N,sizeof(uint64_t),benchmark_order);
    printf("dual-output path=%s n=%u wall_ms p50=%.3f p95=%.3f cpu_ms p50=%.3f p95=%.3f\n",
        mode?"fused":"separate",N,wall[mode][N/2]/1e6,wall[mode][N*95/100]/1e6,cpu[mode][N/2]/1e6,cpu[mode][N*95/100]/1e6);
  }
  for(unsigned j=0;j<S;++j){free(src[j]);free(p[j]);free(q[j]);}free(ref);
}

static void test_scope(void) {
  const unsigned sw=3840,sh=2160,dw=2944,dh=1656;
  size_t srcBytes=(size_t)sw*sh*3/2,ds=dw+64;
  uint8_t *src=malloc(srcBytes),*y=malloc(ds*(dh+8)),*uv=malloc(ds*(dh/2+8));
  assert(src&&y&&uv); memset(src,37,srcBytes);memset(y,0x5a,ds*(dh+8));memset(uv,0x5a,ds*(dh/2+8));
  struct MockPixel p={dw,dh,{ds,ds},{y,uv},0x34323076u,false,0,0};
  // Only actual PRIVATE secondary scope. Full-size primary, other ratios, and
  // failed format/geometry go through the ordinary provider path.
  assert(!oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,false,true,NULL));
  p.format=0x78343230u;assert(!oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,true,true,NULL)); // x420/P010 excluded
  p.format=0x34323076u; // actual 420v log shape
  p.w=dw+2;assert(!oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,true,true,NULL));p.w=dw;
  assert(!p.locks&&!p.unlocks&&y[0]==0x5a&&uv[0]==0x5a);
#if defined(ONEIOS_AREA_NEON)||defined(ONEIOS_AREA_SSSE3)
  p.fail_lock=true;
  assert(!oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,true,true,NULL));
  assert(p.locks==1&&!p.unlocks);
  p.fail_lock=false;p.plane[1]=NULL;
  assert(!oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,true,true,NULL));
  assert(p.locks==2&&p.unlocks==1&&y[0]==0x5a);
  p.plane[1]=uv;
  assert(oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,true,true,NULL));
  assert(p.locks==3&&p.unlocks==2);
  p.format=0x34323066u; // same byte-plane layout in the 420f pool
  assert(oneios_guest_fill_private_scaled_preview(&p,src,sw,sh,true,true,NULL));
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

int main(int argc,char **argv) {
  // guest_delivery.inc is also the provider's timing helper; its own fixture exercises counters.
  (void)oneios_guest_timing_note; (void)oneios_guest_timing_avg_us;
  host_start();
  if(argc==2 && !strcmp(argv[1],"--benchmark")) {
    benchmark_pair();
    host_finish();
    return 0;
  }
  if (argc==2 && !strcmp(argv[1],"--benchmark-fused")) { benchmark_fused(); host_finish(); return 0; }
  assert(argc==1);
  assert(!oneios_area_geometry(3840,2160,1920,1080,3840,1920,1)); // ratio too large
  assert(!oneios_area_geometry(3840,2160,2944,1658,3840,2944,1)); // nonmatching aspect/crop
  assert(!oneios_area_geometry(3840,2160,3840,2160,3840,3840,1)); // primary exact
  assert(!oneios_area_geometry(3840,2160,2944,1656,3839,2944,1));
  assert(!oneios_area_geometry(3840,2160,2944,1656,3840,2943,1));
  assert(!oneios_area_geometry(31,31,24,24,31,24,1)); // vector row too short
  assert(!oneios_area_geometry(64,64,50,50,64,50,1)); // non-vector tail fallback
  compare_vertical();
  compare_plane(3840,2160,2944,1656,1);
  compare_plane(1920,1080,1472,828,2);
  compare_plane(48,48,32,32,1); // ratio bound and right-edge table clamping
  compare_plane(24,24,16,16,2);
  compare_plane(64,64,48,48,1);
  compare_plane(65,65,64,64,1); // near-unity normalized weights
  compare_pair(3840,2160,2944,1656);
  compare_pair(192,192,128,128); // all strip/row boundaries
  compare_pair(192,96,128,64); // asymmetric heights
  compare_pair(256,88,192,66); // uneven strip remainder in both planes
  compare_pair(288,162,256,144); // near-unity
  compare_half_pair(3840,2160);
  compare_half_pair(64,16);
  compare_half_pair(160,12);
  test_scope();
  test_half_scope();
  compare_fused(false);
  compare_fused(true);
  host_finish();
  return 0;
}
