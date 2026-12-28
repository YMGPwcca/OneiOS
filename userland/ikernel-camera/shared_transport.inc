// SPDX-License-Identifier: GPL-3.0-or-later
// Shared camera transport V2. One optional read-only arena per socket; no
// reinterpretation of legacy records. The producer owns slots until released,
// the guest copies into its normal Fig pools before it returns a slot.
#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

enum {
  OneIOSSharedOptIn = 5,
  OneIOSSharedOffer = 4,
  OneIOSSharedFrame = 5,
  OneIOSSharedReady = 0x26,
  OneIOSSharedRelease = 0x27,
  OneIOSSharedWidth = 3840,
  OneIOSSharedHeight = 2160,
  OneIOSSharedSlots = 4,
  OneIOSSharedSlotBytes = OneIOSSharedWidth * OneIOSSharedHeight * 3 / 2,
  OneIOSSharedArenaBytes = OneIOSSharedSlots * OneIOSSharedSlotBytes,
  OneIOSSharedOfferBytes = 16,
  OneIOSSharedLeaseBytes = 20,
  OneIOSSharedFrameBytes = 28,
};

struct OneIOSSharedArena {
  uint8_t *data;
  uint64_t epoch;
  uint64_t lastSeq;
};

static uint32_t oneios_shared_u32(const uint8_t *p) {
  return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static uint64_t oneios_shared_u64(const uint8_t *p) {
  return oneios_shared_u32(p) | (uint64_t)oneios_shared_u32(p + 4) << 32;
}

static size_t oneios_request_shared(uint8_t *opts, size_t n, size_t capacity, bool enabled) {
  // Native options have a final commit marker (6). Opt in before it, so
  // legacy hosts can ignore the new byte without changing their Start.
  if (!enabled || !n || n >= capacity || opts[n - 1] != 6) return n;
  opts[n - 1] = OneIOSSharedOptIn;
  opts[n] = 6;
  return n + 1;
}

static bool oneios_shared_geometry(uint32_t w, uint32_t h) {
  return w == OneIOSSharedWidth && h == OneIOSSharedHeight;
}

// Receive tag bytes via recvmsg, never read(), because the offer's sole file
// descriptor is attached to exactly that byte. Close all surprising rights.
static bool oneios_shared_read_tag(int socketFd, uint8_t *tag, int *arenaFd) {
  union {
    struct cmsghdr alignment;
    uint8_t bytes[CMSG_SPACE(4 * sizeof(int))];
  } controls;
  struct iovec iov = {.iov_base = tag, .iov_len = 1};
  struct msghdr msg;
  ssize_t n;
  do {
    memset(&msg, 0, sizeof(msg));
    memset(&controls, 0, sizeof(controls));
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = controls.bytes;
    msg.msg_controllen = sizeof(controls.bytes);
    n = recvmsg(socketFd, &msg, 0);
  } while (n < 0 && errno == EINTR);
  *arenaFd = -1;
  if (n <= 0) return false;
  bool valid = n == 1 && !(msg.msg_flags & (MSG_TRUNC | MSG_CTRUNC));
  unsigned count = 0;
  for (struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg); cmsg; cmsg = CMSG_NXTHDR(&msg, cmsg)) {
    const uint8_t *begin = (const uint8_t *)cmsg;
    const uint8_t *end = controls.bytes + (msg.msg_controllen < sizeof(controls.bytes)
        ? msg.msg_controllen : sizeof(controls.bytes));
    if (begin > end || (size_t)(end - begin) < sizeof(*cmsg) ||
        cmsg->cmsg_len < CMSG_LEN(0) || cmsg->cmsg_len > (size_t)(end - begin)) {
      valid = false;
      break;
    }
    size_t bytes = cmsg->cmsg_len - CMSG_LEN(0);
    if (cmsg->cmsg_level != SOL_SOCKET || cmsg->cmsg_type != SCM_RIGHTS) {
      valid = false;
      continue;
    }
    if (bytes % sizeof(int)) valid = false;
    for (size_t offset = 0; offset + sizeof(int) <= bytes; offset += sizeof(int)) {
      int item;
      memcpy(&item, CMSG_DATA(cmsg) + offset, sizeof(item));
      if (count++ == 0) *arenaFd = item;
      else close(item);
    }
  }
  if (!valid || (*tag == OneIOSSharedOffer ? count != 1 : count != 0)) {
    if (*arenaFd >= 0) close(*arenaFd);
    *arenaFd = -1;
    return false;
  }
  if (*arenaFd >= 0 && fcntl(*arenaFd, F_SETFD, FD_CLOEXEC) != 0) {
    close(*arenaFd);
    *arenaFd = -1;
    return false;
  }
  return true;
}

static void oneios_shared_unmap(struct OneIOSSharedArena *arena) {
  if (arena->epoch) munmap(arena->data, OneIOSSharedArenaBytes);
  memset(arena, 0, sizeof(*arena));
}

// Own fd from read_tag on every path. Require the exact, bounded, read-only
// shared file negotiated by the host; never mmap a socket or writable handle.
enum OneIOSSharedMapResult {
  OneIOSSharedInvalid,
  OneIOSSharedMapped,
  OneIOSSharedUnavailable, // trustworthy offer, but local mmap failed
};

typedef void *(*OneIOSSharedMapFn)(void *, size_t, int, int, int, off_t);

static enum OneIOSSharedMapResult oneios_shared_map_with(
    struct OneIOSSharedArena *arena, int fd, const uint8_t offer[OneIOSSharedOfferBytes],
    OneIOSSharedMapFn map) {
  enum OneIOSSharedMapResult result = OneIOSSharedInvalid;
  uint64_t epoch = oneios_shared_u64(offer);
  struct stat st;
  int flags = fcntl(fd, F_GETFL);
  if (!arena->epoch && epoch && flags >= 0 && (flags & O_ACCMODE) == O_RDONLY &&
      oneios_shared_u32(offer + 8) == OneIOSSharedSlotBytes &&
      oneios_shared_u32(offer + 12) == OneIOSSharedSlots &&
      fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && fstat(fd, &st) == 0 &&
      S_ISREG(st.st_mode) && st.st_size == OneIOSSharedArenaBytes) {
    void *mapped = map(NULL, OneIOSSharedArenaBytes, PROT_READ, MAP_SHARED, fd, 0);
    if (mapped == MAP_FAILED) {
      result = OneIOSSharedUnavailable;
    } else if (!mapped) {
      munmap(mapped, OneIOSSharedArenaBytes);
      result = OneIOSSharedUnavailable;
    } else {
      arena->data = mapped;
      arena->epoch = epoch;
      result = OneIOSSharedMapped;
    }
  }
  if (fd >= 0) close(fd);
  return result;
}

static enum OneIOSSharedMapResult oneios_shared_map(
    struct OneIOSSharedArena *arena, int fd, const uint8_t offer[OneIOSSharedOfferBytes]) {
  return oneios_shared_map_with(arena, fd, offer, mmap);
}

static uint8_t *oneios_shared_frame(struct OneIOSSharedArena *arena,
                                    const uint8_t frame[OneIOSSharedFrameBytes], int64_t *timestamp) {
  uint64_t epoch = oneios_shared_u64(frame);
  uint64_t seq = oneios_shared_u64(frame + 8);
  uint32_t slot = oneios_shared_u32(frame + 16);
  uint64_t ts = oneios_shared_u64(frame + 20);
  if (!arena->epoch || epoch != arena->epoch || seq <= arena->lastSeq ||
      slot >= OneIOSSharedSlots || !ts || ts > INT64_MAX)
    return NULL;
  __atomic_thread_fence(__ATOMIC_ACQUIRE);
  arena->lastSeq = seq;
  *timestamp = (int64_t)ts;
  // The historical fill API accepts uint8_t * but the source is read-only.
  // No pointer/reference to this region is attached to any Fig output.
  return arena->data + (size_t)slot * OneIOSSharedSlotBytes;
}
