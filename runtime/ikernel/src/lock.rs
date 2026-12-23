// SPDX-License-Identifier: GPL-3.0-or-later

//! kernel/lock.h. A small lock for kernel tables, usable from the trap handler (guest code never
//! holds it, so a guest thread cannot be interrupted while holding it).

use core::ffi::{c_int, c_long, c_void};
use core::sync::atomic::{AtomicI32, AtomicU32, Ordering};

use crate::sys::errno;

pub fn futex_call(addr: *const c_void, op: c_int, val: c_int, ts: *const libc::timespec) -> c_long {
    // SAFETY: futex(2) only reads the word at addr and *ts.
    unsafe { libc::syscall(libc::SYS_futex, addr, op, val, ts, core::ptr::null::<c_void>(), 0) }
}

pub struct Lock {
    s_: AtomicI32,
    tracked: bool,
    owner_tid: AtomicI32,
    owner_site: AtomicU32,
}

impl Default for Lock {
    fn default() -> Self {
        Self::new()
    }
}

impl Lock {
    pub const fn new() -> Self {
        Self { s_: AtomicI32::new(0), tracked: false, owner_tid: AtomicI32::new(0), owner_site: AtomicU32::new(0) }
    }

    /// A lock whose long waits include the holding thread and acquisition site.
    /// The normal `new()` lock path does not collect owner metadata.
    pub const fn tracked() -> Self {
        Self { s_: AtomicI32::new(0), tracked: true, owner_tid: AtomicI32::new(0), owner_site: AtomicU32::new(0) }
    }

    /// Production kevent operations avoid gettid and owner stores unless explicitly requested.
    pub const fn kevent() -> Self {
        if cfg!(feature = "kevent-lock-diagnostics") {
            Self::tracked()
        } else {
            Self::new()
        }
    }

    fn acquired(&self, site: u32) {
        if self.tracked {
            // SAFETY: gettid has no precondition.
            let tid = unsafe { libc::gettid() };
            self.owner_site.store(site, Ordering::Relaxed);
            self.owner_tid.store(tid as c_int, Ordering::Release);
        }
    }

    /// Forget a lock inherited from the parent, including a lock held at fork.
    ///
    /// # Safety
    /// Call only in the forked child before another thread can access this lock.
    pub unsafe fn reset_after_fork(&self) {
        self.s_.store(0, Ordering::SeqCst);
        if self.tracked {
            self.owner_tid.store(0, Ordering::Relaxed);
            self.owner_site.store(0, Ordering::Relaxed);
        }
    }

    pub fn lock(&self) {
        self.lock_at(0);
    }

    // Keep both CAS paths, including try_lock, consistent when diagnostics are enabled.
    #[inline]
    fn try_lock_at(&self, site: u32) -> bool {
        if self.s_.compare_exchange(0, 1, Ordering::Acquire, Ordering::Relaxed).is_ok() {
            self.acquired(site);
            true
        } else {
            false
        }
    }

    /// Acquire the lock and associate this acquisition with a static source line.
    pub fn lock_at(&self, site: u32) {
        if self.try_lock_at(site) {
            return;
        }
        // Brief bounded spin for short critical sections before sleeping in futex(2).
        for _ in 0..64 {
            core::hint::spin_loop();
            if self.s_.load(Ordering::Relaxed) == 0 && self.try_lock_at(site) {
                return;
            }
        }
        // Preserve host errno across contended futex waits so callers in syscall helpers
        // and signal handlers never observe EAGAIN/EINTR from futex(2).
        let saved_errno = errno();
        let mut c = self.s_.swap(2, Ordering::Acquire);
        let mut waits = 0;
        while c != 0 {
            // Waits are bounded only for diagnosis: a lock held for seconds is a kernel bug.
            let ts = libc::timespec { tv_sec: 5, tv_nsec: 0 };
            if futex_call(self.s_.as_ptr().cast(), crate::sys::FUTEX_WAIT_PRIVATE, 2, &ts) != 0
                && errno() == libc::ETIMEDOUT
            {
                waits += 1;
                if waits == 1 {
                    // SAFETY: gettid has no precondition.
                    let tid = unsafe { libc::gettid() };
                    if self.tracked {
                        logf!(
                            "ikernel: kernel lock %p held > 5 s (waiter tid %d, owner tid %d, owner site %u)",
                            self as *const Lock as *const c_void,
                            tid as c_int,
                            self.owner_tid.load(Ordering::Acquire),
                            self.owner_site.load(Ordering::Relaxed)
                        );
                    } else {
                        logf!(
                            "ikernel: kernel lock %p held > 5 s (waiter tid %d)",
                            self as *const Lock as *const c_void,
                            tid as c_int
                        );
                    }
                }
            }
            c = self.s_.swap(2, Ordering::Acquire);
        }
        self.acquired(site);
        crate::sys::set_errno(saved_errno);
    }

    pub fn try_lock(&self) -> bool {
        self.try_lock_at(0)
    }

    pub fn unlock(&self) {
        if self.tracked {
            self.owner_tid.store(0, Ordering::Release);
            self.owner_site.store(0, Ordering::Relaxed);
        }
        if self.s_.swap(0, Ordering::Release) == 2 {
            let saved_errno = errno();
            futex_call(self.s_.as_ptr().cast(), crate::sys::FUTEX_WAKE_PRIVATE, 1, core::ptr::null());
            crate::sys::set_errno(saved_errno);
        }
    }

    /// Snapshot only. The caller needs a separate lock to block new work.
    pub fn is_locked(&self) -> bool {
        self.s_.load(Ordering::Acquire) != 0
    }
}

/// struct Hold: holds the lock for its scope.
pub struct Hold<'a> {
    pub l_: &'a Lock,
}

impl<'a> Hold<'a> {
    pub fn new(l: &'a Lock) -> Self {
        l.lock();
        Self { l_: l }
    }
}

impl Drop for Hold<'_> {
    fn drop(&mut self) {
        self.l_.unlock();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    #[test]
    fn lock_excludes_and_wakes() {
        struct Shared {
            lock: Lock,
            n: core::cell::UnsafeCell<u64>,
        }
        // SAFETY: n is only touched under lock.
        unsafe impl Sync for Shared {}
        let s = Arc::new(Shared { lock: Lock::new(), n: core::cell::UnsafeCell::new(0) });
        let threads: Vec<_> = (0..8)
            .map(|_| {
                let s = s.clone();
                std::thread::spawn(move || {
                    for _ in 0..20000 {
                        let _h = Hold::new(&s.lock);
                        // SAFETY: under the lock.
                        unsafe { *s.n.get() += 1 };
                    }
                })
            })
            .collect();
        for t in threads {
            t.join().unwrap();
        }
        // SAFETY: every thread is done.
        assert_eq!(unsafe { *s.n.get() }, 8 * 20000);
        assert_eq!(s.lock.s_.load(Ordering::Relaxed), 0);
    }

    #[test]
    fn kevent_owner_collection_matches_build_feature() {
        let lock = Lock::kevent();
        lock.lock_at(29);
        assert_eq!(lock.owner_tid.load(Ordering::Relaxed) != 0, cfg!(feature = "kevent-lock-diagnostics"));
        assert_eq!(
            lock.owner_site.load(Ordering::Relaxed),
            if cfg!(feature = "kevent-lock-diagnostics") { 29 } else { 0 }
        );
        lock.unlock();
    }

    #[test]
    fn try_lock_preserves_existing_owner_and_collects_its_own_on_success() {
        let lock = Lock::tracked();
        lock.lock_at(31);
        assert!(!lock.try_lock());
        assert_eq!(lock.owner_site.load(Ordering::Relaxed), 31);
        lock.unlock();
        assert!(lock.try_lock());
        // SAFETY: gettid has no precondition.
        assert_eq!(lock.owner_tid.load(Ordering::Acquire), unsafe { libc::gettid() });
        assert_eq!(lock.owner_site.load(Ordering::Relaxed), 0);
        lock.unlock();
    }

    #[test]
    fn hold_releases_on_drop() {
        let l = Lock::new();
        {
            let _h = Hold::new(&l);
            assert_eq!(l.s_.load(Ordering::Relaxed), 1);
        }
        assert_eq!(l.s_.load(Ordering::Relaxed), 0);
    }

    #[test]
    fn forked_child_resets_inherited_lock_without_unlocking_parent() {
        let lock = Lock::tracked();
        lock.lock_at(17);
        // SAFETY: the child only touches its inherited lock and calls async-signal-safe functions before _exit.
        let pid = unsafe { libc::fork() };
        assert!(pid >= 0);
        if pid == 0 {
            unsafe {
                libc::signal(libc::SIGALRM, libc::SIG_DFL);
                libc::alarm(3);
                lock.reset_after_fork();
                let reset = lock.owner_tid.load(Ordering::Relaxed) == 0 && lock.owner_site.load(Ordering::Relaxed) == 0;
                lock.lock_at(23);
                let site = lock.owner_site.load(Ordering::Relaxed);
                lock.unlock();
                libc::_exit(if reset && site == 23 { 0 } else { 1 });
            }
        }
        let mut status = 0;
        // SAFETY: pid is the child just forked above and status is writable.
        assert_eq!(unsafe { libc::waitpid(pid, &mut status, 0) }, pid);
        assert!(libc::WIFEXITED(status) && libc::WEXITSTATUS(status) == 0, "child status: {status}");
        assert_eq!(lock.s_.load(Ordering::Relaxed), 1);
        assert!(lock.owner_tid.load(Ordering::Acquire) > 0);
        assert_eq!(lock.owner_site.load(Ordering::Relaxed), 17);
        lock.unlock();
    }

    #[test]
    fn tracked_lock_reports_owner_and_site_during_contention() {
        use std::sync::mpsc;
        use std::time::{Duration, Instant};

        let lock = std::sync::Arc::new(Lock::tracked());
        lock.lock_at(71);
        let owner_tid = lock.owner_tid.load(Ordering::Acquire);
        let waiting = lock.clone();
        let (started_tx, started_rx) = mpsc::channel();
        let waiter = std::thread::spawn(move || {
            started_tx.send(()).unwrap();
            crate::sys::set_errno(libc::ENOTTY);
            waiting.lock_at(83);
            let preserved = errno();
            let site = waiting.owner_site.load(Ordering::Relaxed);
            waiting.unlock();
            (site, preserved, errno())
        });
        started_rx.recv().unwrap();
        let deadline = Instant::now() + Duration::from_secs(1);
        while lock.s_.load(Ordering::Relaxed) != 2 && Instant::now() < deadline {
            std::thread::yield_now();
        }
        assert_eq!(lock.s_.load(Ordering::Relaxed), 2, "waiter never contended");
        assert!(owner_tid > 0);
        assert_eq!(lock.owner_tid.load(Ordering::Acquire), owner_tid);
        assert_eq!(lock.owner_site.load(Ordering::Relaxed), 71);
        lock.unlock();
        assert_eq!(waiter.join().unwrap(), (83, libc::ENOTTY, libc::ENOTTY));
    }
}
