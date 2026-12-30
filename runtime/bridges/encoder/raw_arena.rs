// SPDX-License-Identifier: MIT
//! Optional helper-local input lane. The guest never maps this memory. One
//! exact 4K NV12 frame per slot; only a correlated release permits reuse.
use crate::backend::{StageTiming, DIRECT_RAW_CHUNK, NATIVE_UHD60_NV12_BYTES};
use crate::copy_pool::{CopyPool, Nv12Geometry};
use std::ffi::CString;
use std::io;
use std::os::fd::{AsFd, AsRawFd, BorrowedFd, FromRawFd, OwnedFd};
use std::ptr::NonNull;
use std::sync::atomic::{fence, Ordering};
use std::time::Instant;

pub(crate) const FRAME_BYTES: usize = NATIVE_UHD60_NV12_BYTES;
pub(crate) const SLOTS: usize = 4;
const BYTES: usize = FRAME_BYTES * SLOTS;
const SEALS: libc::c_int = libc::F_SEAL_SEAL | libc::F_SEAL_SHRINK | libc::F_SEAL_GROW | 0x10;
const SEAL_EXEC: libc::c_int = 0x20;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Token {
    pub session: u32,
    pub slot: u32,
    pub sequence: u32,
}
struct Mapping(NonNull<u8>);
// SAFETY: the host writer is uniquely borrowed under its state mutex; the
// helper reader is read-only and processes exactly one descriptor at a time.
unsafe impl Send for Mapping {}
impl Mapping {
    fn open(fd: BorrowedFd<'_>, write: bool) -> io::Result<Self> {
        // SAFETY: the fd has verified fixed extent; mmap returns our own mapping.
        let addr = unsafe {
            libc::mmap(
                std::ptr::null_mut(),
                BYTES,
                libc::PROT_READ | if write { libc::PROT_WRITE } else { 0 },
                libc::MAP_SHARED,
                fd.as_raw_fd(),
                0,
            )
        };
        if addr == libc::MAP_FAILED {
            return Err(io::Error::last_os_error());
        }
        if let Some(base) = NonNull::new(addr.cast()) {
            return Ok(Self(base));
        }
        // SAFETY: successful mmap gave our own mapping, even at address zero.
        unsafe { libc::munmap(addr, BYTES) };
        Err(io::Error::other("zero encoder arena mapping"))
    }
}
impl Drop for Mapping {
    fn drop(&mut self) {
        // SAFETY: exclusively owned mapping of the fixed size.
        unsafe { libc::munmap(self.0.as_ptr().cast(), BYTES) };
    }
}
fn stat(fd: BorrowedFd<'_>) -> io::Result<libc::stat> {
    // SAFETY: stat is valid at zero; fd remains borrowed.
    let mut out: libc::stat = unsafe { std::mem::zeroed() };
    // SAFETY: valid aligned output record.
    if unsafe { libc::fstat(fd.as_raw_fd(), &mut out) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(out)
}
fn readonly_valid(fd: BorrowedFd<'_>) -> bool {
    // SAFETY: live descriptor; these two fcntl commands take no extra argument.
    let (flags, seals) =
        unsafe { (libc::fcntl(fd.as_raw_fd(), libc::F_GETFL), libc::fcntl(fd.as_raw_fd(), libc::F_GET_SEALS)) };
    flags >= 0
        && flags & libc::O_ACCMODE == libc::O_RDONLY
        && seals >= 0
        && seals & SEALS == SEALS
        && seals & !(SEALS | SEAL_EXEC) == 0
        && stat(fd).is_ok_and(|s| s.st_size == BYTES as libc::off_t)
}
struct Lease {
    token: Token,
    since: Instant,
}
// Reserved bytes are not a lease: the helper has never received a descriptor.
struct PartialInput {
    session: u32,
    slot: usize,
    filled: usize,
    prefix: usize,
    reads: u64,
}
pub(crate) struct Writer {
    map: Mapping,
    readonly: OwnedFd,
    next_sequence: u32,
    leases: [Option<Lease>; SLOTS],
    partial: Option<PartialInput>,
    copies: CopyPool,
    pub sent: u64,
    pub released: u64,
    pub peak: usize,
    pub copy: StageTiming,
    pub hold: StageTiming,
    pub direct_frames: u64,
    pub direct_prefix_bytes: u64,
    pub direct_reads: u64,
    pub direct_aborted: u64,
}
impl Writer {
    pub fn create() -> io::Result<Self> {
        let fd = xh_core::fd::memfd(c"oneios-encoder-raw-arena", libc::MFD_CLOEXEC | libc::MFD_ALLOW_SEALING)?;
        // SAFETY: descriptor is owned, and the fixed extent fits off_t.
        if unsafe { libc::ftruncate(fd.as_raw_fd(), BYTES as libc::off_t) } != 0 {
            return Err(io::Error::last_os_error());
        }
        let map = Mapping::open(fd.as_fd(), true)?;
        let path = CString::new(format!("/proc/self/fd/{}", fd.as_raw_fd())).unwrap();
        // SAFETY: NUL-terminated path, a successful open returns an owned fd.
        let got = unsafe { libc::open(path.as_ptr(), libc::O_RDONLY | libc::O_CLOEXEC) };
        if got < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: successful open returned this unique descriptor.
        let readonly = unsafe { OwnedFd::from_raw_fd(got) };
        let (a, b) = (stat(fd.as_fd())?, stat(readonly.as_fd())?);
        if (a.st_dev, a.st_ino, a.st_size) != (b.st_dev, b.st_ino, BYTES as libc::off_t) {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "encoder arena identity"));
        }
        // SAFETY: live writer fd; F_ADD_SEALS takes an integer mask.
        if unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_ADD_SEALS, SEALS) } != 0 || !readonly_valid(readonly.as_fd()) {
            return Err(io::Error::new(io::ErrorKind::Unsupported, "encoder arena seals"));
        }
        Ok(Self {
            map,
            readonly,
            next_sequence: 1,
            leases: std::array::from_fn(|_| None),
            partial: None,
            copies: CopyPool::new("oneios-encoder-raw"),
            sent: 0,
            released: 0,
            peak: 0,
            copy: StageTiming::default(),
            hold: StageTiming::default(),
            direct_frames: 0,
            direct_prefix_bytes: 0,
            direct_reads: 0,
            direct_aborted: 0,
        })
    }
    pub fn fd(&self) -> BorrowedFd<'_> {
        self.readonly.as_fd()
    }
    pub fn has_free(&self) -> bool {
        self.partial.is_none() && self.leases.iter().any(Option::is_none)
    }
    pub fn all_released(&self) -> bool {
        self.partial.is_none() && self.leases.iter().all(Option::is_none)
    }
    pub fn reserve(&mut self, session: u32, frame_bytes: usize, prefix: &[u8]) -> bool {
        if session == 0
            || frame_bytes != FRAME_BYTES
            || prefix.len() > DIRECT_RAW_CHUNK
            || self.partial.is_some()
            || self.next_sequence.checked_add(1).is_none()
        {
            return false;
        }
        let Some(slot) = self.leases.iter().position(Option::is_none) else { return false };
        // SAFETY: this slot has no published lease; only the unique writer can
        // use it. The source prefix is borrowed for this synchronous copy.
        let out = unsafe { std::slice::from_raw_parts_mut(self.map.0.as_ptr().add(slot * FRAME_BYTES), prefix.len()) };
        out.copy_from_slice(prefix);
        self.partial = Some(PartialInput { session, slot, filled: prefix.len(), prefix: prefix.len(), reads: 0 });
        true
    }

    pub fn read_reserved(
        &mut self,
        session: u32,
        read: &mut dyn FnMut(&mut [u8]) -> io::Result<usize>,
    ) -> io::Result<usize> {
        let p = self
            .partial
            .as_mut()
            .filter(|p| p.session == session)
            .ok_or_else(|| io::Error::from_raw_os_error(libc::EINVAL))?;
        if p.filled >= FRAME_BYTES {
            return Err(io::Error::from_raw_os_error(libc::EINVAL));
        }
        let remaining = (FRAME_BYTES - p.filled).min(DIRECT_RAW_CHUNK);
        // SAFETY: the reserved slot has not been published to the helper and
        // the unique writer bounds every access to its unfilled suffix.
        let out = unsafe {
            std::slice::from_raw_parts_mut(self.map.0.as_ptr().add(p.slot * FRAME_BYTES + p.filled), remaining)
        };
        let n = read(out)?;
        if n > remaining {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "raw encoder read exceeded slot"));
        }
        p.filled += n;
        p.reads = p.reads.saturating_add(1);
        Ok(n)
    }

    pub fn finish_reserved(&mut self, session: u32) -> Result<Token, i32> {
        let p =
            self.partial.as_ref().filter(|p| p.session == session && p.filled == FRAME_BYTES).ok_or(libc::EINVAL)?;
        let (slot, prefix, reads) = (p.slot, p.prefix, p.reads);
        let token = self.publish(session, slot)?;
        self.partial = None;
        self.direct_frames = self.direct_frames.saturating_add(1);
        self.direct_prefix_bytes = self.direct_prefix_bytes.saturating_add(prefix as u64);
        self.direct_reads = self.direct_reads.saturating_add(reads);
        Ok(token)
    }

    pub fn abort_reserved(&mut self, session: u32) {
        if self.partial.as_ref().is_some_and(|p| p.session == session) {
            // No descriptor/sequence was published. The whole range must be
            // overwritten by a new complete input before any helper sees it.
            self.partial = None;
            self.direct_aborted = self.direct_aborted.saturating_add(1);
        }
    }

    fn publish(&mut self, session: u32, slot: usize) -> Result<Token, i32> {
        let sequence = self.next_sequence;
        self.next_sequence = sequence.checked_add(1).ok_or(libc::EOVERFLOW)?;
        let token = Token { session, slot: slot as u32, sequence };
        fence(Ordering::Release);
        self.leases[slot] = Some(Lease { token, since: Instant::now() });
        self.sent = self.sent.saturating_add(1);
        self.peak = self.peak.max(self.leases.iter().flatten().count());
        Ok(token)
    }

    pub fn stage(&mut self, session: u32, frame: &[u8]) -> Result<Token, i32> {
        if session == 0 || frame.len() != FRAME_BYTES {
            return Err(libc::EINVAL);
        }
        if self.partial.is_some() {
            return Err(libc::EBUSY);
        }
        let slot = self.leases.iter().position(Option::is_none).ok_or(libc::EAGAIN)?;
        self.next_sequence.checked_add(1).ok_or(libc::EOVERFLOW)?;
        let start = Instant::now();
        // SAFETY: fixed free slot, unique writer, and no helper read until the
        // descriptor is sent. Prior lease ended through the exact release token.
        let out = unsafe { std::slice::from_raw_parts_mut(self.map.0.as_ptr().add(slot * FRAME_BYTES), FRAME_BYTES) };
        // All destination bands finish before publishing the lease.
        if !self.copies.copy(frame, out, Nv12Geometry::packed(3840, 2160)) {
            return Err(libc::EINVAL);
        }
        self.copy.note(start.elapsed());
        self.publish(session, slot)
    }
    pub fn release(&mut self, token: Token) -> bool {
        let Some(slot) = self.leases.get_mut(token.slot as usize) else { return false };
        let Some(lease) = slot.as_ref().filter(|l| l.token == token) else { return false };
        let held = lease.since.elapsed();
        fence(Ordering::Acquire);
        *slot = None;
        self.hold.note(held);
        self.released = self.released.saturating_add(1);
        true
    }
}
pub(crate) struct Reader {
    map: Mapping,
    last: u32,
}
impl Reader {
    pub fn attach(fd: OwnedFd) -> io::Result<Self> {
        if !readonly_valid(fd.as_fd()) {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "encoder arena descriptor"));
        }
        Ok(Self { map: Mapping::open(fd.as_fd(), false)?, last: 0 })
    }
    pub fn frame(&mut self, token: Token) -> Option<&[u8]> {
        let slot = token.slot as usize;
        // There is one mutable HelperSession owner, so staging and socket
        // descriptors have the same order. Even a skipped sequence is invalid.
        if slot >= SLOTS || token.session == 0 || token.sequence != self.last.checked_add(1)? {
            return None;
        }
        self.last = token.sequence;
        fence(Ordering::Acquire);
        // SAFETY: validated read-only range; host holds lease until the helper
        // has synchronously consumed this exact slice and sends its release.
        Some(unsafe { std::slice::from_raw_parts(self.map.0.as_ptr().add(slot * FRAME_BYTES), FRAME_BYTES) })
    }
}
pub(crate) fn release_fence() {
    fence(Ordering::Release);
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn exact_lease_reuse_and_reader_rejects_stale() {
        let mut w = Writer::create().unwrap();
        let mut r = Reader::attach(w.fd().try_clone_to_owned().unwrap()).unwrap();
        let mut frame = vec![0x31; FRAME_BYTES];
        let tokens: Vec<_> = (0..SLOTS)
            .map(|i| {
                frame[0] = i as u8;
                w.stage(7, &frame).unwrap()
            })
            .collect();
        assert!(!w.has_free());
        assert_eq!(w.stage(7, &frame), Err(libc::EAGAIN));
        assert!(!w.release(Token { session: 8, ..tokens[0] }));
        assert!(!w.release(Token { sequence: 99, ..tokens[0] }));
        assert!(r.frame(tokens[1]).is_none()); // no skipped/reordered descriptor, even on another slot
        for (i, &t) in tokens.iter().enumerate() {
            let p = r.frame(t).unwrap();
            assert_eq!((p[0], p[FRAME_BYTES - 1]), (i as u8, 0x31));
            assert!(r.frame(t).is_none());
        }
        release_fence();
        assert!(w.release(tokens[0]));
        let t = w.stage(7, &frame).unwrap();
        assert_eq!(t.slot, tokens[0].slot);
        assert!(!w.release(tokens[0]));
        assert!(r.frame(t).is_some());
        assert!(w.release(t));
        assert_eq!(w.peak, SLOTS);
        for &t in &tokens[1..] {
            assert!(w.release(t));
        }
        assert!(w.all_released());
    }
    #[test]
    fn direct_partial_abort_and_exact_publication_do_not_reuse_leases_or_sequence() {
        let mut w = Writer::create().unwrap();
        let mut r = Reader::attach(w.fd().try_clone_to_owned().unwrap()).unwrap();
        let mut frame = vec![0x37; FRAME_BYTES];
        frame[18..22].copy_from_slice(b"OCDC");
        frame[FRAME_BYTES - 1] = 0xab;
        for n in [0, 1, FRAME_BYTES - 1] {
            assert!(w.reserve(11, FRAME_BYTES, &[]));
            let mut at = 0;
            while at < n {
                let got = w
                    .read_reserved(11, &mut |to| {
                        let len = to.len().min(n - at);
                        to[..len].copy_from_slice(&frame[at..at + len]);
                        Ok(len)
                    })
                    .unwrap();
                at += got;
            }
            assert!(!w.has_free() && !w.all_released());
            assert_eq!(w.finish_reserved(11), Err(libc::EINVAL));
            assert_eq!(w.stage(11, &frame), Err(libc::EBUSY));
            assert!(!w.release(Token { session: 11, slot: 0, sequence: 1 }));
            w.abort_reserved(12);
            assert!(!w.all_released());
            w.abort_reserved(11);
            assert!(w.all_released());
            assert_eq!(w.sent, 0);
            assert_eq!(w.next_sequence, 1);
        }
        assert!(!w.reserve(11, FRAME_BYTES - 1, &[]));
        assert!(!w.reserve(11, FRAME_BYTES, &frame[..DIRECT_RAW_CHUNK + 1]));
        assert!(w.reserve(11, FRAME_BYTES, &frame[..7]));
        assert_eq!(
            w.read_reserved(11, &mut |_| Err(io::Error::from_raw_os_error(libc::EAGAIN))).unwrap_err().kind(),
            io::ErrorKind::WouldBlock
        );
        assert_eq!(
            w.read_reserved(11, &mut |_| Err(io::Error::from_raw_os_error(libc::EINTR))).unwrap_err().kind(),
            io::ErrorKind::Interrupted
        );
        assert_eq!(w.read_reserved(11, &mut |to| Ok(to.len() + 1)).unwrap_err().kind(), io::ErrorKind::InvalidData);
        let mut at = 7;
        while at < frame.len() {
            at += w
                .read_reserved(11, &mut |to| {
                    assert!(to.len() <= DIRECT_RAW_CHUNK);
                    let n = to.len().min(31_007);
                    to[..n].copy_from_slice(&frame[at..at + n]);
                    Ok(n)
                })
                .unwrap();
        }
        let token = w.finish_reserved(11).unwrap();
        assert_eq!(token.sequence, 1);
        assert_eq!(r.frame(token).unwrap(), frame);
        assert!(w.release(token));
        let held: Vec<_> = (0..SLOTS).map(|_| w.stage(11, &frame).unwrap()).collect();
        assert!(!w.reserve(11, FRAME_BYTES, &[]));
        for token in held {
            assert!(r.frame(token).is_some());
            assert!(w.release(token));
        }
        assert_eq!(w.direct_frames, 1);
        assert_eq!(w.direct_prefix_bytes, 7);
        assert_eq!(w.direct_aborted, 3);
        assert!(w.all_released());
    }

    #[test]
    #[ignore = "transport benchmark; run explicitly in release mode"]
    fn raw_arena_vs_socket_uhd60_payload() {
        use std::io::{Read, Write};
        use std::os::unix::net::UnixStream;
        const WARM: usize = 8;
        const N: usize = 220;
        let summarize = |label: &str, mut v: Vec<u128>| {
            v.sort_unstable();
            println!(
                "{label} n={} median_us={} p95_us={} max_us={}",
                v.len(),
                v[v.len() / 2],
                v[(v.len() * 95).div_ceil(100) - 1],
                v[v.len() - 1]
            );
        };
        let mut data = vec![0x33; FRAME_BYTES];
        let (mut host, mut helper) = UnixStream::pair().unwrap();
        let t = std::thread::spawn(move || {
            let mut buf = vec![0; FRAME_BYTES];
            for i in 0..N + WARM {
                helper.read_exact(&mut buf).unwrap();
                assert_eq!((buf[0], buf[FRAME_BYTES - 1]), (i as u8, 0x33));
                helper.write_all(&[i as u8]).unwrap();
            }
        });
        let mut socket = Vec::new();
        for i in 0..N + WARM {
            data[0] = i as u8;
            let start = Instant::now();
            host.write_all(&data).unwrap();
            let mut ack = [0];
            host.read_exact(&mut ack).unwrap();
            assert_eq!(ack[0], i as u8);
            if i >= WARM {
                socket.push(start.elapsed().as_micros());
            }
        }
        t.join().unwrap();
        let mut w = Writer::create().unwrap();
        let mut r = Reader::attach(w.fd().try_clone_to_owned().unwrap()).unwrap();
        let (mut host, mut helper) = UnixStream::pair().unwrap();
        let t = std::thread::spawn(move || {
            for i in 0..N + WARM {
                let mut desc = [0; 8];
                helper.read_exact(&mut desc).unwrap();
                let t = Token {
                    session: 1,
                    slot: u32::from_le_bytes(desc[..4].try_into().unwrap()),
                    sequence: u32::from_le_bytes(desc[4..].try_into().unwrap()),
                };
                let p = r.frame(t).unwrap();
                assert_eq!((p[0], p[FRAME_BYTES - 1]), (i as u8, 0x33));
                release_fence();
                helper.write_all(&desc).unwrap();
            }
        });
        let mut shared = Vec::new();
        for i in 0..N + WARM {
            data[0] = i as u8;
            let start = Instant::now();
            let token = w.stage(1, &data).unwrap();
            let mut desc = [0; 8];
            desc[..4].copy_from_slice(&token.slot.to_le_bytes());
            desc[4..].copy_from_slice(&token.sequence.to_le_bytes());
            host.write_all(&desc).unwrap();
            let mut ack = [0; 8];
            host.read_exact(&mut ack).unwrap();
            assert_eq!(ack, desc);
            assert!(w.release(token));
            if i >= WARM {
                shared.push(start.elapsed().as_micros());
            }
        }
        t.join().unwrap();
        summarize("raw socket + ack", socket);
        summarize("sealed arena + exact release", shared);
    }

    #[test]
    fn unsealed_descriptor_rejected() {
        let fd = xh_core::fd::memfd(c"bad-encoder-arena", libc::MFD_CLOEXEC).unwrap();
        assert!(Reader::attach(fd).is_err());
    }
}
