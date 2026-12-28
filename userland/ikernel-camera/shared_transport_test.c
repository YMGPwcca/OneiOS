// SPDX-License-Identifier: GPL-3.0-or-later
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include "shared_transport.inc"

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

int main(void) {
  uint8_t opts[5] = {4, 6};
  assert(oneios_request_shared(opts, 2, 5, false) == 2 && opts[1] == 6);
  assert(oneios_request_shared(opts, 2, 2, true) == 2 && opts[1] == 6);
  assert(oneios_request_shared(opts, 2, 5, true) == 3 && opts[1] == 5 && opts[2] == 6);
  assert(oneios_shared_geometry(3840, 2160));
  assert(!oneios_shared_geometry(1920, 1080));

  char path[] = "/tmp/oneios-camera-shared-XXXXXX";
  int writable = mkstemp(path);
  assert(writable >= 0 && !ftruncate(writable, OneIOSSharedArenaBytes));
  int ro = open(path, O_RDONLY);
  assert(ro >= 0 && !unlink(path));
  uint8_t *producer = mmap(NULL, OneIOSSharedArenaBytes, PROT_READ | PROT_WRITE, MAP_SHARED, writable, 0);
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
  put64(offer, 17); put32(offer + 8, OneIOSSharedSlotBytes); put32(offer + 12, OneIOSSharedSlots);
  struct OneIOSSharedArena arena = {0};
  assert(oneios_shared_map(&arena, dup(writable), offer) == OneIOSSharedInvalid);
  put32(offer + 12, 5);
  assert(oneios_shared_map(&arena, dup(ro), offer) == OneIOSSharedInvalid);
  put32(offer + 12, OneIOSSharedSlots);
  int unavailable = dup(ro);
  assert(oneios_shared_map_with(&arena, unavailable, offer, reject_mapping) == OneIOSSharedUnavailable);
  assert(!arena.epoch && !arena.data && fcntl(unavailable, F_GETFL) < 0);
  assert(oneios_shared_map_with(&arena, dup(writable), offer, reject_mapping) == OneIOSSharedInvalid);
  send_tag(sv[0], OneIOSSharedOffer, &ro, 1);
  assert(oneios_shared_read_tag(sv[1], &tag, &fd) && tag == OneIOSSharedOffer && fd >= 0);
  assert(oneios_shared_map(&arena, fd, offer) == OneIOSSharedMapped);
  assert(fcntl(fd, F_GETFL) == -1 && errno == EBADF);
  assert(oneios_shared_map(&arena, dup(ro), offer) == OneIOSSharedInvalid); // only one arena/connection

  uint8_t frame[OneIOSSharedFrameBytes] = {0};
  put64(frame, 17); put64(frame + 8, 1); put32(frame + 16, 3); put64(frame + 20, 123456789);
  producer[3 * OneIOSSharedSlotBytes] = 77;
  producer[OneIOSSharedArenaBytes - 1] = 99;
  int64_t timestamp = 0;
  uint8_t *data = oneios_shared_frame(&arena, frame, &timestamp);
  assert(data && timestamp == 123456789 && data[0] == 77 && data[OneIOSSharedSlotBytes - 1] == 99);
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
  send_tag(sv[0], 1, NULL, 0);
  assert(oneios_shared_read_tag(sv[1], &tag, &fd) && tag == 1); // still remains legacy
  oneios_shared_unmap(&arena);
  oneios_shared_unmap(&arena);
  assert(!oneios_shared_frame(&arena, frame, &timestamp));
  munmap(producer, OneIOSSharedArenaBytes);
  close(ro); close(writable); close(sv[0]); close(sv[1]);
  puts("guest shared camera wire fixture passed");
  return 0;
}
