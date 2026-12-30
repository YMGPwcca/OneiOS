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
  OneIOSSharedUHDOptIn = 5, // original fixed Wide UHD60 implementation
  OneIOSSharedOptIn = 7,    // exact preview header size, not a capability claim
  OneIOSSharedCompanionOptIn = 8, // optional inside exact PRIVATE UHD60 startup
  OneIOSSharedOffer = 4,
  OneIOSSharedFrame = 5,
  OneIOSSharedCompanionOffer = 9, // separate SCM_RIGHTS tag
  OneIOSSharedCompanionFrame = 10,
  OneIOSSharedReady = 0x26,
  OneIOSSharedRelease = 0x27,
  // The largest packed wire surface is bounded by the helper camera ABI.
  // Swapping axes is legal; e.g. the front camera may publish portrait frames.
  OneIOSSharedLongEdge = 4096,
  OneIOSSharedShortEdge = 3072,
  OneIOSSharedSlots = 4,
  OneIOSSharedMaxSlotBytes = OneIOSSharedLongEdge * OneIOSSharedShortEdge * 3 / 2,
  OneIOSSharedOfferBytes = 16,
  OneIOSSharedLeaseBytes = 20,
  OneIOSSharedFrameBytes = 28,
  OneIOSSharedCompanionFrameBytes = 29, // original lease+PTS followed by presence flag
  OneIOSSharedUHDBytes = 3840 * 2160 * 3 / 2,
  OneIOSSharedFHDBytes = 1920 * 1080 * 3 / 2,
  OneIOSSharedPairBytes = OneIOSSharedUHDBytes + OneIOSSharedFHDBytes,
};

struct OneIOSSharedArena {
  uint8_t *data;
  uint64_t epoch;
  uint64_t lastSeq;
  size_t slotBytes;
  bool paired;
};

static uint32_t oneios_shared_u32(const uint8_t *p) {
  return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static uint64_t oneios_shared_u64(const uint8_t *p) {
  return oneios_shared_u32(p) | (uint64_t)oneios_shared_u32(p + 4) << 32;
}

static size_t oneios_request_shared(uint8_t *opts, size_t n, size_t capacity,
                                    bool nativeStart, bool legacyUHD) {
  // Byte 7 is a capability, not a mode change. Native requests must still
  // commit atomically with byte 6 last; do not invent a commit for legacy
  // requests (a SelectRole payload may itself end in a small integer).
  size_t extra = legacyUHD ? 2 : 1;
  if (!n || n > capacity || extra > capacity - n ||
      (nativeStart && opts[n - 1] != 6) || (legacyUHD && !nativeStart)) return n;
  size_t end = nativeStart ? n - 1 : n;
  if (legacyUHD) opts[end++] = OneIOSSharedUHDOptIn;
  opts[end++] = OneIOSSharedOptIn;
  if (nativeStart) opts[end++] = 6;
  return end;
}

static size_t oneios_shared_slot_bytes(uint32_t w, uint32_t h) {
  if (w < 2 || h < 2 || ((w | h) & 1) ||
      w > OneIOSSharedLongEdge || h > OneIOSSharedLongEdge ||
      (w > OneIOSSharedShortEdge && h > OneIOSSharedShortEdge)) return 0;
  return (size_t)w * h * 3 / 2;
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
  const bool offer = *tag == OneIOSSharedOffer || *tag == OneIOSSharedCompanionOffer;
  if (!valid || (offer ? count != 1 : count != 0)) {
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
  if (arena->epoch) munmap(arena->data, arena->slotBytes * OneIOSSharedSlots);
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
    size_t expectedSlotBytes, OneIOSSharedMapFn map) {
  enum OneIOSSharedMapResult result = OneIOSSharedInvalid;
  uint64_t epoch = oneios_shared_u64(offer);
  struct stat st;
  int flags = fcntl(fd, F_GETFL);
  // expectedSlotBytes is derived locally from the negotiated preview
  // dimensions; never size a map or compute a stride from the peer alone.
  if (!arena->epoch && epoch && expectedSlotBytes >= 6 && expectedSlotBytes <= OneIOSSharedMaxSlotBytes &&
      expectedSlotBytes % 6 == 0 && flags >= 0 && (flags & O_ACCMODE) == O_RDONLY &&
      oneios_shared_u32(offer + 8) == expectedSlotBytes && oneios_shared_u32(offer + 12) == OneIOSSharedSlots &&
      fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && fstat(fd, &st) == 0 && S_ISREG(st.st_mode) &&
      st.st_size == (off_t)(expectedSlotBytes * OneIOSSharedSlots)) {
    size_t arenaBytes = expectedSlotBytes * OneIOSSharedSlots;
    void *mapped = map(NULL, arenaBytes, PROT_READ, MAP_SHARED, fd, 0);
    if (mapped == MAP_FAILED) {
      result = OneIOSSharedUnavailable;
    } else if (!mapped) {
      munmap(mapped, arenaBytes);
      result = OneIOSSharedUnavailable;
    } else {
      arena->data = mapped;
      arena->slotBytes = expectedSlotBytes;
      arena->epoch = epoch;
      result = OneIOSSharedMapped;
    }
  }
  if (fd >= 0) close(fd);
  return result;
}

static enum OneIOSSharedMapResult oneios_shared_map(
    struct OneIOSSharedArena *arena, int fd, const uint8_t offer[OneIOSSharedOfferBytes],
    size_t expectedSlotBytes) {
  return oneios_shared_map_with(arena, fd, offer, expectedSlotBytes, mmap);
}

// Require local exact UHD60 opt-in, then the complete paired offer
// before accepting any pixel descriptor. The legacy offer remains valid on
// an older host and is never reinterpreted as a paired mapping.
static enum OneIOSSharedMapResult oneios_shared_map_companion(
    struct OneIOSSharedArena *arena, int fd, const uint8_t offer[OneIOSSharedOfferBytes],
    size_t expectedPrimaryBytes, bool requested) {
  if (!requested || expectedPrimaryBytes != OneIOSSharedUHDBytes) {
    if (fd >= 0) close(fd);
    return OneIOSSharedInvalid;
  }
  enum OneIOSSharedMapResult result = oneios_shared_map(arena, fd, offer, OneIOSSharedPairBytes);
  if (result == OneIOSSharedMapped) arena->paired = true;
  return result;
}

static uint8_t *oneios_shared_frame_common(struct OneIOSSharedArena *arena,
                                    const uint8_t frame[OneIOSSharedFrameBytes], int64_t *timestamp,
                                    bool paired) {
  uint64_t epoch = oneios_shared_u64(frame);
  uint64_t seq = oneios_shared_u64(frame + 8);
  uint32_t slot = oneios_shared_u32(frame + 16);
  uint64_t ts = oneios_shared_u64(frame + 20);
  if (!arena->epoch || arena->paired != paired || epoch != arena->epoch || seq <= arena->lastSeq ||
      slot >= OneIOSSharedSlots || !ts || ts > INT64_MAX ||
      (paired && arena->slotBytes != OneIOSSharedPairBytes))
    return NULL;
  __atomic_thread_fence(__ATOMIC_ACQUIRE);
  arena->lastSeq = seq;
  *timestamp = (int64_t)ts;
  // The historical fill API accepts uint8_t * but the source is read-only.
  // No pointer/reference to this region is attached to any Fig output.
  return arena->data + (size_t)slot * arena->slotBytes;
}


// V2 descriptors can never address the companion tail.
static uint8_t *oneios_shared_frame(struct OneIOSSharedArena *arena,
                                    const uint8_t frame[OneIOSSharedFrameBytes], int64_t *timestamp) {
  return oneios_shared_frame_common(arena, frame, timestamp, false);
}

static uint8_t *oneios_shared_companion_frame(struct OneIOSSharedArena *arena,
                                    const uint8_t frame[OneIOSSharedCompanionFrameBytes],
                                    int64_t *timestamp, const uint8_t **companion) {
  *companion = NULL;
  // An absent companion is deliberately not read, even if the free slot
  // retains bytes from a previously released paired picture.
  if (frame[OneIOSSharedFrameBytes] > 1) return NULL;
  uint8_t *payload = oneios_shared_frame_common(arena, frame, timestamp, true);
  if (payload && frame[OneIOSSharedFrameBytes]) *companion = payload + OneIOSSharedUHDBytes;
  return payload;
}
