// SPDX-License-Identifier: GPL-3.0-or-later
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include "shared_transport.inc"

// Minimal provider constants for the same startup builder embedded by
// build_ikernel_guest.rs. Do not parse roles/FPS out of arbitrary raw bytes.
#define ONEIOS_OP_SELECT_ROLE 0x10u
#define ONEIOS_OP_SET_SIZE    0x22u
#define ONEIOS_OP_SET_FPS     0x25u
#define ONEIOS_ROLE_WIDE      1u
#define ONEIOS_ROLE_FRONT     2u
#include "../camera-zoom/startup_options.inc"

static void put32(uint8_t *p, uint32_t v) {
  for (unsigned i = 0; i < 4; ++i) p[i] = (uint8_t)(v >> (i * 8));
}
static void put64(uint8_t *p, uint64_t v) {
  for (unsigned i = 0; i < 8; ++i) p[i] = (uint8_t)(v >> (i * 8));
}

static void send_tag(int socketFd, uint8_t tag, int *fds, size_t count) {
  struct iovec iov = { .iov_base = &tag, .iov_len = 1 };
  union {
    struct cmsghdr align;
    uint8_t bytes[CMSG_SPACE(4 * sizeof(int))];
  } control = {0};
  struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1 };
  if (count) {
    assert(count <= 4);
    msg.msg_control = control.bytes;
    msg.msg_controllen = CMSG_SPACE(count * sizeof(int));
    struct cmsghdr *header = CMSG_FIRSTHDR(&msg);
    header->cmsg_len = CMSG_LEN(count * sizeof(int));
    header->cmsg_level = SOL_SOCKET;
    header->cmsg_type = SCM_RIGHTS;
    memcpy(CMSG_DATA(header), fds, count * sizeof(int));
  }
  assert(sendmsg(socketFd, &msg, 0) == 1);
}

static void *reject_mapping(void *address, size_t size, int prot, int flags, int fd, off_t offset) {
  (void)address; (void)size; (void)prot; (void)flags; (void)fd; (void)offset;
  errno = ENOMEM;
  return MAP_FAILED;
}

static void check_startup(void) {
  const struct { int w, h, fps; bool native; } modes[] = {
    {0, 0, 0, false}, {4000, 3000, 0, true},  // Photo, no fixed movie FPS
    {1280, 720, 30, false}, {1280, 720, 120, true},
    {1920, 1080, 24, true}, {1920, 1080, 25, true}, {1920, 1080, 30, true}, {1920, 1080, 60, true},
    {3840, 2160, 24, true}, {3840, 2160, 30, true}, {3840, 2160, 60, true},
  };
  for (uint8_t role = 1; role <= 5; ++role) { // Wide, front, ultra, tele3, tele5
    for (size_t i = 0; i < sizeof(modes)/sizeof(modes[0]); ++i) {
      const int wire[] = {modes[i].w, modes[i].h, modes[i].fps};
      const bool native = oneios_use_profiled_start(true, modes[i].native, false);
      const bool oldWide = native && role == ONEIOS_ROLE_WIDE &&
                           wire[0] == 3840 && wire[1] == 2160 && wire[2] == 60;
      uint8_t original[32] = {0}, opts[32];
      size_t n = oneios_initial_options(original, native, role, wire);
      memcpy(opts, original, sizeof(opts));
      assert(oneios_request_shared(opts, n, n, native, oldWide) == n);
      assert(!memcmp(opts, original, sizeof(opts))); // No partial opt-in with no space.
      if (oldWide) {
        assert(oneios_request_shared(opts, n, n + 1, native, true) == n);
        assert(!memcmp(opts, original, sizeof(opts)));
      }
      size_t used = oneios_request_shared(opts, n, sizeof(opts), native, oldWide);
      assert(used == n + (oldWide ? 2 : 1));
      size_t at = native ? n - 1 : n;
      assert(!memcmp(opts, original, at)); // Role/tuple/legacy controls unchanged.
      if (oldWide) assert(opts[at++] == 5);
      assert(opts[at++] == 7);
      if (native) { assert(original[n - 1] == 6); assert(opts[at++] == 6); }
      assert(at == used);
    }
  }
  uint8_t invalid[5] = {4, 2};
  assert(oneios_request_shared(invalid, 0, sizeof(invalid), true, false) == 0);
  assert(oneios_request_shared(invalid, 2, sizeof(invalid), true, false) == 2 && invalid[1] == 2);
  assert(oneios_request_shared(invalid, 2, sizeof(invalid), false, true) == 2 && invalid[1] == 2);
}

static void check_mapping(uint32_t w, uint32_t h) {
  const size_t slotBytes = oneios_shared_slot_bytes(w, h);
  assert(slotBytes == (size_t)w * h * 3 / 2);
  const size_t arenaBytes = slotBytes * OneIOSSharedSlots;
  char path[] = "/tmp/oneios-camera-shared-XXXXXX";
  int writable = mkstemp(path);
  assert(writable >= 0 && !ftruncate(writable, (off_t)arenaBytes));
  int ro = open(path, O_RDONLY);
  assert(ro >= 0 && !unlink(path));
  uint8_t *producer = mmap(NULL, arenaBytes, PROT_READ | PROT_WRITE, MAP_SHARED, writable, 0);
  assert(producer != MAP_FAILED);

  int sv[2];
  assert(!socketpair(AF_UNIX, SOCK_STREAM, 0, sv));
  uint8_t tag = 0;
  int fd = -1;
  send_tag(sv[0], 0, NULL, 0);
  assert(oneios_shared_read_tag(sv[1], &tag, &fd) && tag == 0 && fd < 0);
  send_tag(sv[0], OneIOSSharedOffer, NULL, 0);
  assert(!oneios_shared_read_tag(sv[1], &tag, &fd) && fd < 0);
  send_tag(sv[0], OneIOSSharedOffer, (int[]){ro,ro}, 2);
  assert(!oneios_shared_read_tag(sv[1], &tag, &fd) && fd < 0);
  send_tag(sv[0], OneIOSSharedFrame, &ro, 1);
  assert(!oneios_shared_read_tag(sv[1], &tag, &fd) && fd < 0);

  uint8_t offer[OneIOSSharedOfferBytes] = {0};
  put64(offer, 17); put32(offer + 8, (uint32_t)slotBytes); put32(offer + 12, OneIOSSharedSlots);
  struct OneIOSSharedArena arena = {0};
  // Neither the offer nor a file of the wrong size may dictate the stride.
  assert(oneios_shared_map(&arena, dup(writable), offer, slotBytes) == OneIOSSharedInvalid);
  assert(oneios_shared_map(&arena, dup(ro), offer, slotBytes - 6) == OneIOSSharedInvalid);
  put32(offer + 8, (uint32_t)(slotBytes + 6));
  assert(oneios_shared_map(&arena, dup(ro), offer, slotBytes + 6) == OneIOSSharedInvalid);
  put32(offer + 8, (uint32_t)slotBytes);
  put32(offer + 12, 5);
  assert(oneios_shared_map(&arena, dup(ro), offer, slotBytes) == OneIOSSharedInvalid);
  put32(offer + 12, OneIOSSharedSlots);
  int unavailable = dup(ro);
  assert(oneios_shared_map_with(&arena, unavailable, offer, slotBytes, reject_mapping) == OneIOSSharedUnavailable);
  assert(!arena.epoch && !arena.data && fcntl(unavailable, F_GETFL) < 0);
  assert(oneios_shared_map_with(&arena, dup(writable), offer, slotBytes, reject_mapping) == OneIOSSharedInvalid);
  send_tag(sv[0], OneIOSSharedOffer, &ro, 1);
  assert(oneios_shared_read_tag(sv[1], &tag, &fd) && tag == OneIOSSharedOffer && fd >= 0);
  assert(oneios_shared_map(&arena, fd, offer, slotBytes) == OneIOSSharedMapped);
  assert(fcntl(fd, F_GETFL) == -1 && errno == EBADF);
  assert(arena.slotBytes == slotBytes);
  assert(oneios_shared_map(&arena, dup(ro), offer, slotBytes) == OneIOSSharedInvalid); // only one arena/connection

  uint8_t frame[OneIOSSharedFrameBytes] = {0};
  put64(frame, 17); put64(frame + 8, 1); put32(frame + 16, 3); put64(frame + 20, 123456789);
  producer[3 * slotBytes] = 77;
  producer[arenaBytes - 1] = 99;
  int64_t timestamp = 0;
  uint8_t *data = oneios_shared_frame(&arena, frame, &timestamp);
  assert(data && timestamp == 123456789 && data[0] == 77 && data[slotBytes - 1] == 99);
  assert(!oneios_shared_frame(&arena, frame, &timestamp)); // duplicate lease denied
  put64(frame + 8, 2);
  put32(frame + 16, 4);
  assert(!oneios_shared_frame(&arena, frame, &timestamp)); // out of arena
  put32(frame + 16, 0); put64(frame, 16);
  assert(!oneios_shared_frame(&arena, frame, &timestamp)); // wrong epoch
  put64(frame, 17); put64(frame + 20, UINT64_MAX);
  assert(!oneios_shared_frame(&arena, frame, &timestamp)); // signed timestamp overflow
  put64(frame + 20, 200);
  producer[0] = 22;
  assert(oneios_shared_frame(&arena, frame, &timestamp)[0] == 22);
  for (uint8_t other = 1; other <= 3; ++other) {
    // Snapshot, lens feedback and RAW use their original record formats.
    send_tag(sv[0], other, NULL, 0);
    assert(oneios_shared_read_tag(sv[1], &tag, &fd) && tag == other && fd < 0);
  }
  oneios_shared_unmap(&arena);
  oneios_shared_unmap(&arena);
  assert(!oneios_shared_frame(&arena, frame, &timestamp));
  munmap(producer, arenaBytes);
  close(ro); close(writable); close(sv[0]); close(sv[1]);
}

static void check_companion_mapping(void) {
  const size_t bytes=(size_t)OneIOSSharedPairBytes*OneIOSSharedSlots;
  char path[]="/tmp/oneios-camera-companion-XXXXXX";
  int rw=mkstemp(path);assert(rw>=0&&!ftruncate(rw,(off_t)bytes));
  int ro=open(path,O_RDONLY);assert(ro>=0&&!unlink(path));
  uint8_t *producer=mmap(NULL,bytes,PROT_READ|PROT_WRITE,MAP_SHARED,rw,0);assert(producer!=MAP_FAILED);
  int sv[2];assert(!socketpair(AF_UNIX,SOCK_STREAM,0,sv));
  int fd=-1;uint8_t tag=0;
  send_tag(sv[0],OneIOSSharedCompanionOffer,NULL,0);
  assert(!oneios_shared_read_tag(sv[1],&tag,&fd)&&fd<0);
  send_tag(sv[0],OneIOSSharedCompanionOffer,(int[]){ro,ro},2);
  assert(!oneios_shared_read_tag(sv[1],&tag,&fd)&&fd<0);
  send_tag(sv[0],OneIOSSharedCompanionFrame,&ro,1);
  assert(!oneios_shared_read_tag(sv[1],&tag,&fd)&&fd<0);
  uint8_t offer[OneIOSSharedOfferBytes]={0};
  put64(offer,33);put32(offer+8,OneIOSSharedPairBytes);put32(offer+12,OneIOSSharedSlots);
  struct OneIOSSharedArena a={0};
  int declined=dup(ro);
  assert(oneios_shared_map_companion(&a,declined,offer,OneIOSSharedUHDBytes,false)==OneIOSSharedInvalid);
  assert(fcntl(declined,F_GETFL)==-1&&errno==EBADF);
  assert(oneios_shared_map_companion(&a,dup(ro),offer,OneIOSSharedFHDBytes,true)==OneIOSSharedInvalid);
  assert(oneios_shared_map_companion(&a,dup(rw),offer,OneIOSSharedUHDBytes,true)==OneIOSSharedInvalid);
  assert(oneios_shared_map(&a,dup(ro),offer,OneIOSSharedUHDBytes)==OneIOSSharedInvalid);
  put32(offer+8,OneIOSSharedPairBytes-6);
  assert(oneios_shared_map_companion(&a,dup(ro),offer,OneIOSSharedUHDBytes,true)==OneIOSSharedInvalid);
  put32(offer+8,OneIOSSharedPairBytes);
  send_tag(sv[0],OneIOSSharedCompanionOffer,&ro,1);
  assert(oneios_shared_read_tag(sv[1],&tag,&fd)&&tag==OneIOSSharedCompanionOffer);
  assert(oneios_shared_map_companion(&a,fd,offer,OneIOSSharedUHDBytes,true)==OneIOSSharedMapped);
  assert(a.paired&&a.slotBytes==OneIOSSharedPairBytes);
  uint8_t desc[OneIOSSharedCompanionFrameBytes]={0};
  put64(desc,33);put64(desc+8,1);put32(desc+16,3);put64(desc+20,111);
  size_t start=(size_t)3*OneIOSSharedPairBytes;
  producer[start]=0x53;producer[start+OneIOSSharedUHDBytes-1]=0x64;
  producer[start+OneIOSSharedUHDBytes]=0x72;producer[bytes-1]=0x93;
  const uint8_t *aux=(const uint8_t*)1;int64_t pts=0;
  assert(!oneios_shared_frame(&a,desc,&pts)); // V2 label cannot address paired arena.
  desc[28]=2;
  assert(!oneios_shared_companion_frame(&a,desc,&pts,&aux)&&!aux&&a.lastSeq==0);
  desc[28]=1;
  uint8_t *primary=oneios_shared_companion_frame(&a,desc,&pts,&aux);
  assert(primary&&aux&&pts==111&&aux==primary+OneIOSSharedUHDBytes);
  assert(primary[0]==0x53&&primary[OneIOSSharedUHDBytes-1]==0x64&&aux[0]==0x72&&aux[OneIOSSharedFHDBytes-1]==0x93);
  assert(!oneios_shared_companion_frame(&a,desc,&pts,&aux)&&!aux);
  put64(desc+8,2);put64(desc+20,112);desc[28]=0; // slot reused, old tail must not be exposed
  primary=oneios_shared_companion_frame(&a,desc,&pts,&aux);
  assert(primary&&pts==112&&!aux&&primary[0]==0x53);
  put64(desc+8,3);put32(desc+16,4);desc[28]=1;
  assert(!oneios_shared_companion_frame(&a,desc,&pts,&aux)&&!aux&&a.lastSeq==2);
  put32(desc+16,1);put64(desc,32);
  assert(!oneios_shared_companion_frame(&a,desc,&pts,&aux)&&!aux);
  put64(desc,33);put64(desc+20,0);
  assert(!oneios_shared_companion_frame(&a,desc,&pts,&aux)&&!aux);
  oneios_shared_unmap(&a);
  assert(!oneios_shared_companion_frame(&a,desc,&pts,&aux)&&!aux);
  munmap(producer,bytes);close(ro);close(rw);close(sv[0]);close(sv[1]);
}

int main(void) {
  check_startup();
  check_companion_mapping();
  static const uint32_t valid[][2] = {
    {2,2}, {640,480}, {1280,720}, {1920,1080}, {1080,1920},
    {3840,2160}, {4000,3000}, {4096,3072}, {3072,4096},
  };
  for (size_t i = 0; i < sizeof(valid)/sizeof(valid[0]); ++i)
    check_mapping(valid[i][0], valid[i][1]);
  static const uint32_t invalid[][2] = {
    {0,2}, {2,0}, {1279,720}, {1920,1079}, {4098,2}, {2,4098},
    {3200,3200}, {UINT32_MAX-1,UINT32_MAX-1},
  };
  for (size_t i = 0; i < sizeof(invalid)/sizeof(invalid[0]); ++i)
    assert(!oneios_shared_slot_bytes(invalid[i][0], invalid[i][1]));
  puts("guest shared camera startup and wire matrix passed");
  return 0;
}
