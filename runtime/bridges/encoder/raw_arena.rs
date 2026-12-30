// SPDX-License-Identifier: MIT
//! Optional helper-local input lane. The guest never maps this memory. One
//! exact 4K NV12 frame per slot; only a correlated release permits reuse.
use crate::backend::StageTiming;
use crate::copy_pool::{CopyPool, Nv12Geometry};
use std::ffi::CString;
use std::io;
use std::os::fd::{AsFd, AsRawFd, BorrowedFd, FromRawFd, OwnedFd};
use std::ptr::NonNull;
use std::sync::atomic::{fence, Ordering};
use std::time::Instant;

pub(crate) const FRAME_BYTES: usize = 3840 * 2160 * 3 / 2;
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
pub(crate) struct Writer {
    map: Mapping,
    readonly: OwnedFd,
    next_sequence: u32,
    leases: [Option<Lease>; SLOTS],
    copies: CopyPool,
    pub sent: u64,
    pub released: u64,
    pub peak: usize,
    pub copy: StageTiming,
    pub hold: StageTiming,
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
            copies: CopyPool::new("oneios-encoder-raw"),
            sent: 0,
            released: 0,
            peak: 0,
            copy: StageTiming::default(),
            hold: StageTiming::default(),
        })
    }
    pub fn fd(&self) -> BorrowedFd<'_> {
        self.readonly.as_fd()
    }
    pub fn has_free(&self) -> bool {
        self.leases.iter().any(Option::is_none)
    }
    pub fn all_released(&self) -> bool {
        self.leases.iter().all(Option::is_none)
    }
    pub fn stage(&mut self, session: u32, frame: &[u8]) -> Result<Token, i32> {
        if session == 0 || frame.len() != FRAME_BYTES {
            return Err(libc::EINVAL);
        }
        let slot = self.leases.iter().position(Option::is_none).ok_or(libc::EAGAIN)?;
        let sequence = self.next_sequence;
        let next_sequence = sequence.checked_add(1).ok_or(libc::EOVERFLOW)?;
        let token = Token { session, slot: slot as u32, sequence };
        let start = Instant::now();
        // SAFETY: fixed free slot, unique writer, and no helper read until the
        // descriptor is sent. Prior lease ended through the exact release token.
        let out = unsafe { std::slice::from_raw_parts_mut(self.map.0.as_ptr().add(slot * FRAME_BYTES), FRAME_BYTES) };
        // All destination bands finish before publishing the lease.
        if !self.copies.copy(frame, out, Nv12Geometry::packed(3840, 2160)) {
            return Err(libc::EINVAL);
        }
        self.next_sequence = next_sequence;
        self.copy.note(start.elapsed());
        fence(Ordering::Release);
        self.leases[slot] = Some(Lease { token, since: Instant::now() });
        self.sent = self.sent.saturating_add(1);
        self.peak = self.peak.max(self.leases.iter().flatten().count());
        Ok(token)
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
