// SPDX-License-Identifier: MIT
//! Camera socket V2: read-only, connection-local arena for the connection's negotiated tightly packed NV12 wire geometry.
//! Pixels are never written while a descriptor referring to their slot is in flight.
//! The socket carries descriptors and exact releases, not pixel bytes.
use std::ffi::CString;
use std::io::{self, IoSlice};
use std::os::fd::{AsFd, AsRawFd, BorrowedFd, FromRawFd, OwnedFd, RawFd};
use std::ptr::NonNull;
use std::sync::atomic::{fence, AtomicU64, Ordering};
use std::time::{Duration, Instant};

pub(super) const REQUEST: u8 = 5; // original Wide UHD60-only opt-in
pub(super) const DYNAMIC_REQUEST: u8 = 7; // independent, legacy-ignored startup option
pub(super) const COMPANION_REQUEST: u8 = 8; // optional, only in atomic PRIVATE UHD60 Start
pub(super) const OFFER: u8 = 4; // SCM_RIGHTS on tag byte only
pub(super) const FRAME: u8 = 5;
// Distinct tags; no old V2 frame or offer changes layout.
pub(super) const COMPANION_OFFER: u8 = 9;
pub(super) const COMPANION_FRAME: u8 = 10;
pub(super) const READY: u8 = 0x26;
pub(super) const RELEASE: u8 = 0x27;
pub(super) const UHD_SLOT_BYTES: usize = onecamera::proto::PRIVATE_UHD_BYTES;
pub(super) const COMPANION_SLOT_BYTES: usize = onecamera::proto::PRIVATE_PAIR_BYTES;
const MAX_SLOT_BYTES: usize = 4096 * 3072 * 3 / 2;

/// Use the fixed wire header's dimensions, not a HAL hint or a handset resolution table.
/// Either orientation is valid; out-of-envelope NV12 stays on V1.
pub(super) fn slot_bytes((w, h): (u32, u32)) -> Option<usize> {
    if w < 2 || h < 2 || (w | h) & 1 != 0 || w.max(h) > 4096 || w.min(h) > 3072 {
        return None;
    }
    Some(w as usize * h as usize * 3 / 2)
}

pub(super) const SLOTS: usize = 4;
const SEALS: libc::c_int = libc::F_SEAL_SEAL | libc::F_SEAL_SHRINK | libc::F_SEAL_GROW | 0x0010; // F_SEAL_FUTURE_WRITE

// Linux memfd_noexec policies can automatically add F_SEAL_EXEC. It prevents changes to
// executable permissions, not our already-present camera writer mapping. Require every
// safety seal but tolerate this additional known-compatible bit. F_SEAL_WRITE (and unknown
// future sealing modes) is not compatible with this live writable-mapping protocol.
fn required_seals_present(observed: libc::c_int) -> bool {
    const F_SEAL_EXEC: libc::c_int = 0x0020;
    observed >= 0 && observed & SEALS == SEALS && observed & !(SEALS | F_SEAL_EXEC) == 0
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct Token {
    pub epoch: u64,
    pub sequence: u64,
    pub slot: u32,
}

#[derive(Clone, Copy)]
struct Lease {
    token: Token,
    since: Instant,
    announced: bool,
    companion: bool,
}

pub(super) struct Arena {
    base: NonNull<u8>,
    slot_bytes: usize,
    paired: bool,
    readonly: OwnedFd,
    epoch: u64,
    next_sequence: u64,
    offered_at: Instant,
    ready: bool,
    retired: bool,
    leases: [Option<Lease>; SLOTS],
    pub sent: u64,
    pub released: u64,
    pub companion_sent: u64,
    pub companion_fallback_sent: u64,
    pub peak_inflight: usize,
    pub lease_age_sum: Duration,
    pub lease_age_max: Duration,
}

impl Arena {
    pub fn create(slot_bytes: usize) -> io::Result<Self> {
        Self::create_inner(slot_bytes, false)
    }

    pub fn create_companion() -> io::Result<Self> {
        Self::create_inner(COMPANION_SLOT_BYTES, true)
    }

    fn create_inner(slot_bytes: usize, paired: bool) -> io::Result<Self> {
        if !(6..=MAX_SLOT_BYTES).contains(&slot_bytes)
            || !slot_bytes.is_multiple_of(6)
            || (paired && slot_bytes != COMPANION_SLOT_BYTES)
        {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "camera v2 slot geometry"));
        }
        let bytes = slot_bytes * SLOTS;
        let writer = xh_core::fd::memfd(c"oneios-camera-v2", libc::MFD_CLOEXEC | libc::MFD_ALLOW_SEALING)?;
        let fd = writer.as_raw_fd();
        // Verify the read-only reopening refers to the same inode before it can be passed.
        let proc_path = CString::new(format!("/proc/self/fd/{fd}")).unwrap();
        // SAFETY: fd is a live, owned memfd; bytes is bounded above. proc_path is
        // NUL-terminated, and a successful open returns a new fd we uniquely own.
        let readonly = unsafe {
            if libc::ftruncate(fd, bytes as libc::off_t) != 0 {
                return Err(io::Error::last_os_error());
            }
            let ro = libc::open(proc_path.as_ptr(), libc::O_RDONLY | libc::O_CLOEXEC);
            if ro < 0 {
                return Err(io::Error::last_os_error());
            }
            OwnedFd::from_raw_fd(ro)
        };
        // SAFETY: both descriptors are live. stat is a C struct valid at zero, and
        // fstat writes into its correctly sized, aligned storage before fields are read.
        let valid = unsafe {
            let mut a: libc::stat = std::mem::zeroed();
            let mut b: libc::stat = std::mem::zeroed();
            libc::fstat(fd, &mut a) == 0
                && libc::fstat(readonly.as_raw_fd(), &mut b) == 0
                && a.st_dev == b.st_dev
                && a.st_ino == b.st_ino
                && a.st_size == bytes as libc::off_t
                && b.st_size == a.st_size
                && (libc::fcntl(readonly.as_raw_fd(), libc::F_GETFL) & libc::O_ACCMODE) == libc::O_RDONLY
        };
        if !valid {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "camera v2 arena identity"));
        }
        // SAFETY: map exclusively owned writable descriptor of verified size. A failed seal never publishes the fd.
        let at = unsafe {
            libc::mmap(std::ptr::null_mut(), bytes, libc::PROT_READ | libc::PROT_WRITE, libc::MAP_SHARED, fd, 0)
        };
        if at == libc::MAP_FAILED {
            return Err(io::Error::last_os_error());
        }
        let Some(base) = NonNull::new(at.cast::<u8>()) else {
            // SAFETY: mmap succeeded, so even a mapping at address zero is ours to unmap.
            unsafe { libc::munmap(at, bytes) };
            return Err(io::Error::other("camera v2 mmap returned NULL"));
        };
        // SAFETY: both fds are live; fcntl F_ADD_SEALS takes an integer mask, and
        // F_GET_SEALS requires no third argument. The mapping remains owned by us.
        let sealed = unsafe {
            libc::fcntl(fd, libc::F_ADD_SEALS, SEALS) == 0
                && required_seals_present(libc::fcntl(readonly.as_raw_fd(), libc::F_GET_SEALS))
        };
        if !sealed {
            // SAFETY: at and bytes describe the live mapping; no peer has received it.
            unsafe { libc::munmap(at, bytes) };
            return Err(io::Error::new(io::ErrorKind::Unsupported, "camera v2 fixed read-only arena unavailable"));
        }
        static NEXT_EPOCH: AtomicU64 = AtomicU64::new(1);
        let epoch = NEXT_EPOCH.fetch_add(1, Ordering::Relaxed);
        if epoch == 0 {
            // SAFETY: at and bytes describe the owned mapping, not yet published to a peer.
            unsafe { libc::munmap(at, bytes) };
            return Err(io::Error::other("camera v2 epoch exhausted"));
        }
        Ok(Self {
            base,
            slot_bytes,
            paired,
            readonly,
            epoch,
            next_sequence: 1,
            offered_at: Instant::now(),
            ready: false,
            retired: false,
            leases: [None; SLOTS],
            sent: 0,
            released: 0,
            companion_sent: 0,
            companion_fallback_sent: 0,
            peak_inflight: 0,
            lease_age_sum: Duration::ZERO,
            lease_age_max: Duration::ZERO,
        })
    }

    pub fn paired(&self) -> bool {
        self.paired
    }

    fn offer_tag(&self) -> u8 {
        if self.paired {
            COMPANION_OFFER
        } else {
            OFFER
        }
    }

    /// Only the first byte of the offer carries SCM_RIGHTS; do not attach a descriptor twice if payload is partial.
    pub fn send_tag(&self, fd: RawFd) -> io::Result<usize> {
        // SAFETY: caller's live socket; ownership is not transferred.
        let sock = unsafe { BorrowedFd::borrow_raw(fd) };
        xh_core::fd::send_with_fds(
            sock,
            &[IoSlice::new(&[self.offer_tag()])],
            &[self.readonly.as_fd()],
            libc::MSG_NOSIGNAL | libc::MSG_DONTWAIT,
        )
    }

    pub fn append_offer(&self, prefix: &mut Vec<u8>) {
        prefix.push(self.offer_tag());
        prefix.extend_from_slice(&self.epoch.to_le_bytes());
        prefix.extend_from_slice(&(self.slot_bytes as u32).to_le_bytes());
        prefix.extend_from_slice(&(SLOTS as u32).to_le_bytes());
    }

    pub fn confirm(&mut self, epoch: u64) -> Result<(), ()> {
        if epoch != self.epoch || self.ready {
            return Err(());
        }
        self.ready = true;
        Ok(())
    }

    pub fn awaiting_ready(&self) -> bool {
        !self.ready
    }
    pub fn needs_peer_control(&self) -> bool {
        !self.ready || self.leases.iter().any(Option::is_some)
    }
    pub fn active(&self) -> bool {
        self.ready && !self.retired
    }
    pub fn retire(&mut self) {
        self.retired = true;
    }

    /// Neither a timeout nor a lens change reclaims outstanding slots; timeout terminates the stream.
    pub fn timeout(&self, limit: Duration, now: Instant) -> Option<Duration> {
        let started = if !self.ready {
            Some(self.offered_at)
        } else {
            self.leases.iter().flatten().map(|lease| lease.since).min()
        };
        started.map(|since| limit.saturating_sub(now.saturating_duration_since(since)))
    }

    pub fn free(&self) -> Option<usize> {
        if !self.active() {
            return None;
        }
        self.leases.iter().position(Option::is_none)
    }

    /// Slot must remain unpublished while helper ring read writes into it.
    pub fn writable(&mut self, slot: usize) -> Option<&mut [u8]> {
        if !self.active() || slot >= SLOTS || self.leases[slot].is_some() {
            return None;
        }
        // SAFETY: valid mapped range, unleased slot, exclusive &mut self. No guest can read a live descriptor for it.
        Some(unsafe { std::slice::from_raw_parts_mut(self.base.as_ptr().add(slot * self.slot_bytes), self.slot_bytes) })
    }

    /// Ordinary transformed/padded output writes only the primary part
    /// even if the socket negotiated a companion arena.
    pub fn writable_primary(&mut self, slot: usize) -> Option<&mut [u8]> {
        let primary = if self.paired { UHD_SLOT_BYTES } else { self.slot_bytes };
        self.writable(slot).map(|dst| &mut dst[..primary])
    }

    pub fn publish(&mut self, slot: usize, ts: u64, prefix: &mut Vec<u8>) -> Result<Token, ()> {
        self.publish_companion(slot, ts, false, prefix)
    }

    pub fn publish_companion(
        &mut self,
        slot: usize,
        ts: u64,
        companion: bool,
        prefix: &mut Vec<u8>,
    ) -> Result<Token, ()> {
        if !self.active()
            || slot >= SLOTS
            || self.leases[slot].is_some()
            || ts == 0
            || ts > i64::MAX as u64
            || (companion && !self.paired)
        {
            return Err(());
        }
        let token = Token { epoch: self.epoch, sequence: self.next_sequence, slot: slot as u32 };
        self.next_sequence = self.next_sequence.checked_add(1).ok_or(())?;
        // Publish completed pixel writes before the socket can tell guest to read.
        fence(Ordering::Release);
        self.leases[slot] = Some(Lease { token, since: Instant::now(), announced: false, companion });
        self.peak_inflight = self.peak_inflight.max(self.leases.iter().flatten().count());
        prefix.push(if self.paired { COMPANION_FRAME } else { FRAME });
        prefix.extend_from_slice(&token.epoch.to_le_bytes());
        prefix.extend_from_slice(&token.sequence.to_le_bytes());
        prefix.extend_from_slice(&token.slot.to_le_bytes());
        prefix.extend_from_slice(&ts.to_le_bytes());
        if self.paired {
            prefix.push(u8::from(companion));
        }
        Ok(token)
    }

    // Publication enters the lease map before sendmsg; it is not releasable until the complete descriptor drained.
    pub fn announced(&mut self, token: Token) -> Result<(), ()> {
        let lease = self.leases.get_mut(token.slot as usize).and_then(Option::as_mut).ok_or(())?;
        if lease.token != token || lease.announced {
            return Err(());
        }
        lease.announced = true;
        self.sent += 1;
        if self.paired {
            if lease.companion {
                self.companion_sent += 1;
            } else {
                self.companion_fallback_sent += 1;
            }
        }
        Ok(())
    }

    pub fn release(&mut self, token: Token) -> Result<(), ()> {
        let slot = self.leases.get_mut(token.slot as usize).ok_or(())?;
        let lease = slot.filter(|lease| lease.token == token && lease.announced).ok_or(())?;
        let age = lease.since.elapsed();
        fence(Ordering::Acquire);
        *slot = None;
        self.released += 1;
        self.lease_age_sum = self.lease_age_sum.saturating_add(age);
        self.lease_age_max = self.lease_age_max.max(age);
        Ok(())
    }
}

impl Drop for Arena {
    fn drop(&mut self) {
        // SAFETY: only our mapping. A peer which still holds its read-only map sees a retired inode, never reused.
        unsafe { libc::munmap(self.base.as_ptr().cast(), self.slot_bytes * SLOTS) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::net::UnixStream;

    #[test]
    fn shared_slot_uses_valid_negotiated_geometry_and_rejects_unbounded_values() {
        for (w, h) in [(2, 2), (1280, 720), (1920, 1080), (2160, 3840), (4000, 3000), (3072, 4096)] {
            assert_eq!(slot_bytes((w, h)), Some((w * h * 3 / 2) as usize));
        }
        for dims in [(0, 0), (2, 1), (1921, 1080), (4098, 3072), (3072, 4098), (4096, 3074), (u32::MAX, 16)] {
            assert!(slot_bytes(dims).is_none());
        }
        for bytes in [0, 5, 7, MAX_SLOT_BYTES + 6, usize::MAX] {
            assert!(Arena::create(bytes).is_err());
        }
    }

    #[test]
    fn no_overwrite_until_exact_release_and_never_after_retire() {
        let mut a = Arena::create(UHD_SLOT_BYTES).unwrap();
        assert!(a.free().is_none());
        assert!(a.confirm(a.epoch + 1).is_err());
        a.confirm(a.epoch).unwrap();
        assert!(a.confirm(a.epoch).is_err());
        let mut tokens = Vec::new();
        for i in 0..SLOTS {
            assert_eq!(a.free(), Some(i));
            a.writable(i).unwrap()[0] = i as u8;
            tokens.push(a.publish(i, 42 + i as u64, &mut Vec::new()).unwrap());
            assert!(a.writable(i).is_none());
            assert!(a.release(tokens[i]).is_err(), "cannot release a partial descriptor");
            a.announced(tokens[i]).unwrap();
        }
        assert!(a.free().is_none());
        assert!(a.release(Token { sequence: 99, ..tokens[0] }).is_err());
        assert!(a.release(Token { slot: 99, ..tokens[0] }).is_err());
        assert!(a.release(Token { epoch: a.epoch + 1, ..tokens[0] }).is_err());
        assert!(a.timeout(Duration::ZERO, Instant::now()).unwrap().is_zero());
        a.release(tokens[0]).unwrap();
        assert_eq!(a.free(), Some(0));
        let new = a.publish(0, 100, &mut Vec::new()).unwrap();
        assert!(new.sequence > tokens[3].sequence);
        assert!(a.release(tokens[0]).is_err());
        a.announced(new).unwrap();
        a.retire();
        a.release(new).unwrap();
        assert!(a.free().is_none());
    }

    #[test]
    fn paired_slot_has_one_exact_lease_for_both_pictures() {
        let mut a = Arena::create_companion().unwrap();
        let mut offer = Vec::new();
        a.append_offer(&mut offer);
        assert_eq!(offer[0], COMPANION_OFFER);
        assert_eq!(u32::from_le_bytes(offer[9..13].try_into().unwrap()) as usize, COMPANION_SLOT_BYTES);
        a.confirm(a.epoch).unwrap();
        let mut held = Vec::new();
        for i in 0..SLOTS {
            assert_eq!(a.free(), Some(i));
            let dst = a.writable(i).unwrap();
            assert_eq!(dst.len(), COMPANION_SLOT_BYTES);
            dst[0] = i as u8;
            dst[UHD_SLOT_BYTES] = (i + 20) as u8;
            let mut packet = Vec::new();
            let token = a.publish_companion(i, 100 + i as u64, i % 2 == 0, &mut packet).unwrap();
            assert_eq!(packet.len(), 30);
            assert_eq!(packet[0], COMPANION_FRAME);
            assert_eq!(packet[29], u8::from(i % 2 == 0));
            assert!(a.writable_primary(i).is_none() && a.release(token).is_err());
            a.announced(token).unwrap();
            held.push(token);
        }
        assert!(a.free().is_none());
        assert_eq!((a.companion_sent, a.companion_fallback_sent), (2, 2));
        a.release(held[0]).unwrap();
        let dst = a.writable_primary(0).unwrap();
        assert_eq!(dst.len(), UHD_SLOT_BYTES);
        dst[0] = 99;
        let mut packet = Vec::new();
        let new = a.publish(0, 1000, &mut packet).unwrap();
        assert_eq!((packet[0], packet[29]), (COMPANION_FRAME, 0));
        assert!(a.release(held[0]).is_err()); // cannot recycle either half of a newer lease
        a.announced(new).unwrap();
        a.release(new).unwrap();
        let mut old = Arena::create(UHD_SLOT_BYTES).unwrap();
        old.confirm(old.epoch).unwrap();
        assert!(old.publish_companion(0, 100, true, &mut Vec::new()).is_err());
        assert!(old.free().is_some()); // failed option did not consume a slot
    }

    #[test]
    fn hardened_memfd_seal_is_compatible_but_missing_or_conflicting_seals_are_not() {
        assert_eq!(SEALS, 0x17);
        assert!(required_seals_present(0x17));
        assert!(required_seals_present(0x37)); // F_SEAL_EXEC is orthogonal to data access.
        for bit in [libc::F_SEAL_SEAL, libc::F_SEAL_SHRINK, libc::F_SEAL_GROW, 0x0010] {
            assert!(!required_seals_present(SEALS & !bit));
            assert!(!required_seals_present((SEALS | 0x20) & !bit));
        }
        assert!(!required_seals_present(-1)); // fcntl syscall failure is never a valid mask
        assert!(!required_seals_present(SEALS | libc::F_SEAL_WRITE));
        assert!(!required_seals_present(SEALS | 0x40)); // Unknown new mode: do not speculate.
    }

    #[test]
    fn descriptor_is_read_only_and_shared_with_live_writer() {
        let (host, guest) = UnixStream::pair().unwrap();
        let mut a = Arena::create(UHD_SLOT_BYTES).unwrap();
        let mut packet = Vec::new();
        a.append_offer(&mut packet);
        assert_eq!(packet.len(), 17);
        assert_eq!(a.send_tag(host.as_raw_fd()).unwrap(), 1);
        let mut tag = [0];
        let rx = xh_core::fd::recv_with_fds(guest.as_fd(), &mut tag, 1, 0).unwrap();
        assert_eq!(tag[0], OFFER);
        assert_eq!(rx.length, 1);
        assert!(!rx.truncated);
        assert_eq!(rx.fds.len(), 1);
        let fd = rx.fds[0].as_raw_fd();
        // SAFETY: rx.fds owns this live descriptor; F_GETFL requires no third argument.
        assert_eq!(unsafe { libc::fcntl(fd, libc::F_GETFL) } & libc::O_ACCMODE, libc::O_RDONLY);
        // SAFETY: the same live descriptor supports F_GET_SEALS with no third argument.
        assert!(required_seals_present(unsafe { libc::fcntl(fd, libc::F_GET_SEALS) }));
        let bytes = UHD_SLOT_BYTES * SLOTS;
        // SAFETY: bytes is the verified arena size; the test asks the kernel to reject
        // a writable mapping of a read-only fd and never dereferences this result.
        let write = unsafe { libc::mmap(std::ptr::null_mut(), bytes, libc::PROT_WRITE, libc::MAP_SHARED, fd, 0) };
        assert_eq!(write, libc::MAP_FAILED);
        // SAFETY: the fd is live and backs bytes of arena storage; mmap reports
        // failure separately and the test owns any resulting read-only mapping.
        let read = unsafe { libc::mmap(std::ptr::null_mut(), bytes, libc::PROT_READ, libc::MAP_SHARED, fd, 0) };
        assert_ne!(read, libc::MAP_FAILED);
        a.confirm(a.epoch).unwrap();
        a.writable(2).unwrap()[0] = 99;
        let token = a.publish(2, 100, &mut Vec::new()).unwrap();
        // SAFETY: the read-only mapping succeeded, slot 2 is in bounds, and no
        // writer can alter its published bytes until the corresponding lease is released.
        assert_eq!(unsafe { *read.cast::<u8>().add(UHD_SLOT_BYTES * 2) }, 99);
        let mut next = Arena::create(UHD_SLOT_BYTES).unwrap();
        next.confirm(next.epoch).unwrap();
        assert!(next.release(token).is_err());
        drop(a);
        // SAFETY: the guest mapping stays live after dropping the host mapping;
        // the new arena is a distinct inode and cannot overwrite the old slot.
        assert_eq!(unsafe { *read.cast::<u8>().add(UHD_SLOT_BYTES * 2) }, 99);
        // SAFETY: this is our entire live mapping; it has no further readers.
        unsafe { libc::munmap(read, bytes) };
    }
}
