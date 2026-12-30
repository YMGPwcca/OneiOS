// SPDX-License-Identifier: MIT
//! Bounded persistent row-copy workers for native UHD60 NV12 input. No
//! worker outlives the synchronous borrow of its source/destination frame.
use std::ops::Range;
use std::sync::mpsc::{sync_channel, Receiver, SyncSender};
use std::thread::JoinHandle;

#[derive(Clone, Copy)]
pub(crate) struct Nv12Geometry {
    pub width: usize,
    pub height: usize,
    pub coded_width: usize,
    pub coded_height: usize,
    pub stride: usize,
    pub slice_height: usize,
}
impl Nv12Geometry {
    pub fn packed(width: usize, height: usize) -> Self {
        Self { width, height, coded_width: width, coded_height: height, stride: width, slice_height: height }
    }

    fn checked_bytes(self) -> Option<(usize, usize, usize)> {
        let Self { width: w, height: h, coded_width: cw, coded_height: ch, stride, slice_height } = self;
        if w == 0 || h == 0 || (w | h | cw | ch) & 1 != 0 || cw < w || ch < h || stride < cw || slice_height < ch {
            return None;
        }
        let src = w.checked_mul(h.checked_add(h / 2)?)?;
        let dst = stride.checked_mul(slice_height.checked_add(ch / 2)?)?;
        Some((src, dst, ch.checked_add(ch / 2)?))
    }

    fn is_packed(self) -> bool {
        self.width == self.coded_width
            && self.height == self.coded_height
            && self.width == self.stride
            && self.height == self.slice_height
    }
}

#[derive(Clone, Copy)]
struct Frame {
    src: *const u8,
    dst: *mut u8,
    geom: Nv12Geometry,
    rows: usize,
}

#[derive(Clone, Copy)]
struct Job {
    frame: Frame,
    first: usize,
    end: usize,
}
// SAFETY: jobs only access the immutable source and mutually disjoint
// destination row bands. CopyPool::copy waits for every accepted job, including
// during unwinding, so neither frame borrow can end while a job still uses it.
unsafe impl Send for Job {}

impl Frame {
    fn job(self, parts: usize, idx: usize) -> Job {
        let base = self.rows / parts;
        let extra = self.rows % parts;
        let first = idx * base + idx.min(extra);
        Job { frame: self, first, end: first + base + usize::from(idx < extra) }
    }
}
impl Job {
    fn run(self) {
        let Frame { src, dst, geom: g, rows: _ } = self.frame;
        let Range { start, end } = self.first..self.end;
        let (w, h, cw, ch) = (g.width, g.height, g.coded_width, g.coded_height);
        // SAFETY: copy() checked src/dst extents and even nonzero dimensions,
        // stride/slice cover the coded frame. job() confines every write to its
        // exclusive row band. Padding and the inter-plane gap are not written.
        unsafe {
            if g.is_packed() {
                let bytes = (end - start) * w;
                std::ptr::copy_nonoverlapping(src.add(start * w), dst.add(start * w), bytes);
                return;
            }
            for r in start..end {
                if r < ch {
                    let s = src.add(r.min(h - 1) * w);
                    let d = dst.add(r * g.stride);
                    std::ptr::copy_nonoverlapping(s, d, w);
                    if cw > w {
                        std::ptr::write_bytes(d.add(w), *s.add(w - 1), cw - w);
                    }
                } else {
                    let r = r - ch;
                    let s = src.add(w * h + r.min(h / 2 - 1) * w);
                    let d = dst.add(g.stride * (g.slice_height + r));
                    std::ptr::copy_nonoverlapping(s, d, w);
                    for x in (w..cw).step_by(2) {
                        *d.add(x) = *s.add(w - 2);
                        *d.add(x + 1) = *s.add(w - 1);
                    }
                }
            }
        }
    }
}

struct Worker {
    send: Option<SyncSender<Job>>,
    done: Receiver<()>,
    handle: Option<JoinHandle<()>>,
}
impl Worker {
    fn start(name: String) -> std::io::Result<Self> {
        let (tx, rx) = sync_channel::<Job>(1);
        let (done_tx, done) = sync_channel(1);
        let handle = std::thread::Builder::new().name(name).spawn(move || {
            while let Ok(job) = rx.recv() {
                job.run();
                if done_tx.send(()).is_err() {
                    break;
                }
            }
        })?;
        Ok(Self { send: Some(tx), done, handle: Some(handle) })
    }
}
impl Drop for Worker {
    fn drop(&mut self) {
        drop(self.send.take());
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

// Runs even during unwinding: an accepted job must finish before its raw
// pointers are invalidated. A disconnected worker cannot still use the job;
// redo its exclusively assigned rows locally instead of exposing partial data.
struct Batch<'a> {
    workers: &'a [Worker],
    frame: Frame,
    parts: usize,
    pending: u8,
}
impl Drop for Batch<'_> {
    fn drop(&mut self) {
        for (i, worker) in self.workers.iter().take(self.parts - 1).enumerate() {
            if self.pending & (1 << i) != 0 && worker.done.recv().is_err() {
                self.frame.job(self.parts, i + 1).run();
            }
        }
    }
}

pub(crate) struct CopyPool {
    workers: Vec<Worker>,
}
impl CopyPool {
    pub fn new(name: &str) -> Self {
        let cpus = std::thread::available_parallelism().map_or(1, std::num::NonZeroUsize::get);
        Self::with_workers(name, cpus.saturating_sub(1).min(1))
    }

    fn with_workers(name: &str, count: usize) -> Self {
        let workers = (0..count.min(3)).map_while(|i| Worker::start(format!("{name}-{i}")).ok()).collect();
        Self { workers }
    }

    pub fn copy(&mut self, src: &[u8], dst: &mut [u8], geom: Nv12Geometry) -> bool {
        let Some((src_bytes, dst_bytes, rows)) = geom.checked_bytes() else { return false };
        if src.len() < src_bytes || dst.len() < dst_bytes {
            return false;
        }
        let frame = Frame { src: src.as_ptr(), dst: dst.as_mut_ptr(), geom, rows };
        let parts = (self.workers.len() + 1).min(rows);
        let mut batch = Batch { workers: &self.workers, frame, parts, pending: 0 };
        for (i, worker) in self.workers.iter().take(parts - 1).enumerate() {
            let job = frame.job(parts, i + 1);
            if worker.send.as_ref().is_some_and(|tx| tx.send(job).is_ok()) {
                batch.pending |= 1 << i;
            } else {
                job.run();
            }
        }
        frame.job(parts, 0).run();
        drop(batch);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::backend_ndk::Layout;

    #[test]
    fn copies_odd_row_bands_and_padded_planes_identically() {
        for (w, h, cw, ch, stride, slice) in [
            (2, 2, 4, 4, 8, 6),
            (10, 6, 10, 6, 10, 6),
            (10, 6, 12, 8, 16, 10),
            (3840, 2160, 3840, 2160, 3840, 2160),
            (3840, 2160, 3840, 2176, 4096, 2192),
            (3840, 2160, 3904, 2176, 4096, 2192),
        ] {
            let geom =
                Nv12Geometry { width: w, height: h, coded_width: cw, coded_height: ch, stride, slice_height: slice };
            let (src_size, dst_size, _) = geom.checked_bytes().unwrap();
            let layout =
                Layout::new(1, 1, w as u32, h as u32, cw as u32, ch as u32).with_rows(stride as i32, slice as i32);
            let mut pool = CopyPool::with_workers("test-copy", 3);
            let mut src: Vec<_> = (0..src_size + 7).map(|i| (i.wrapping_mul(37) % 251) as u8).collect();
            let mut expected = vec![0x64; dst_size + 17];
            let mut actual = expected.clone();
            for i in 0..3 {
                src[i] ^= 0xff;
                assert!(layout.place(&src, &mut expected));
                assert!(pool.copy(&src, &mut actual, geom));
                assert_eq!(actual, expected);
            }
            assert!(!pool.copy(&src[..src_size - 1], &mut actual, geom));
            assert!(!pool.copy(&src, &mut actual[..dst_size - 1], geom));
            assert!(!pool.copy(&src, &mut actual, Nv12Geometry { stride: cw - 1, ..geom }));
            assert_eq!(actual, expected);
        }
    }

    #[test]
    fn accepted_job_on_disconnected_worker_is_completed_locally() {
        let (tx, rx) = sync_channel::<Job>(1);
        let (done_tx, done) = sync_channel(1);
        let handle = std::thread::spawn(move || {
            // Accept a job but exit before executing it. Batch must redo the
            // missing disjoint band and continue when no worker is available.
            let _job = rx.recv().unwrap();
            drop(done_tx);
        });
        let mut pool = CopyPool { workers: vec![Worker { send: Some(tx), done, handle: Some(handle) }] };
        let geom = Nv12Geometry::packed(16, 8);
        let (n, _, _) = geom.checked_bytes().unwrap();
        let src: Vec<u8> = (0..n as u8).collect();
        let mut dst = vec![0; n];
        for _ in 0..2 {
            assert!(pool.copy(&src, &mut dst, geom));
            assert_eq!(src, dst);
            dst.fill(0);
        }
    }

    #[test]
    #[ignore = "explicit release-mode throughput benchmark"]
    fn uhd60_serial_vs_persistent_copy() {
        use std::hint::black_box;
        use std::time::Instant;
        const N: usize = 220;
        fn summary(mut times: Vec<u128>) -> (u128, u128, u128) {
            times.sort_unstable();
            (times[N / 2], times[N * 95 / 100], times[N - 1])
        }
        for (label, cw, ch, stride, slice) in [("packed", 3840, 2160, 3840, 2160), ("padded", 3840, 2176, 4096, 2192)] {
            let geom = Nv12Geometry {
                width: 3840,
                height: 2160,
                coded_width: cw,
                coded_height: ch,
                stride,
                slice_height: slice,
            };
            let (src_size, dst_size, _) = geom.checked_bytes().unwrap();
            let l = Layout::new(1, 1, 3840, 2160, cw as u32, ch as u32).with_rows(stride as i32, slice as i32);
            let src = (0..src_size).map(|i| (i % 251) as u8).collect::<Vec<_>>();
            let mut serial = (0..4).map(|_| vec![0x64; dst_size]).collect::<Vec<_>>();
            let mut parallel = serial.clone();
            for workers in 1..=3 {
                let mut pool = CopyPool::with_workers("bench-copy", workers);
                let mut a = Vec::with_capacity(N);
                let mut b = Vec::with_capacity(N);
                for i in 0..N + 16 {
                    let slot = i % serial.len();
                    let do_serial = |dst: &mut [u8]| {
                        let start = Instant::now();
                        assert!(l.place(black_box(&src), black_box(dst)));
                        start.elapsed().as_micros()
                    };
                    let mut do_parallel = |dst: &mut [u8]| {
                        let start = Instant::now();
                        assert!(pool.copy(black_box(&src), black_box(dst), geom));
                        start.elapsed().as_micros()
                    };
                    let (x, y) = if i & 1 == 0 {
                        (do_serial(&mut serial[slot]), do_parallel(&mut parallel[slot]))
                    } else {
                        let y = do_parallel(&mut parallel[slot]);
                        (do_serial(&mut serial[slot]), y)
                    };
                    if i >= 16 {
                        a.push(x);
                        b.push(y);
                    }
                }
                assert_eq!(serial, parallel);
                eprintln!(
                    "{label} n={N} workers={workers} serial_median_p95_max_us={:?} parallel_median_p95_max_us={:?}",
                    summary(a),
                    summary(b)
                );
            }
        }
    }
}
