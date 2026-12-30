// SPDX-License-Identifier: MIT
//! Bounded, observational telemetry for one split PRIVATE session. No timings
//! participate in admission, fence validation, metadata or shutter decisions.
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::time::{Duration, Instant};

// Inclusive upper bounds in microseconds; final bucket is above last bound.
// Fixed buckets avoid unbounded samples on a long-running Camera.app session.
pub(super) const TIMING_BUCKETS_US: [u64; 8] = [50, 100, 250, 500, 1_000, 2_000, 5_000, 10_000];
#[cfg(any(target_os = "android", test))]
pub(super) const SHUTTER_BUCKETS_US: [u64; 8] = [8_500, 16_000, 17_000, 20_000, 25_000, 34_000, 50_000, 100_000];

fn bucket<const N: usize>(elapsed_ns: u64, bounds_us: &[u64; N]) -> usize {
    bounds_us.iter().position(|&bound| elapsed_ns <= bound * 1_000).unwrap_or(N)
}

#[derive(Default)]
pub(super) struct Timing {
    calls: AtomicU64,
    total_ns: AtomicU64,
    max_ns: AtomicU64,
    buckets: [AtomicU64; 9],
}
impl Timing {
    pub(super) fn guard(&self) -> Timer<'_> {
        Timer(self, Instant::now())
    }
    pub(super) fn record(&self, elapsed: Duration) {
        let ns = elapsed.as_nanos().min(u64::MAX as u128) as u64;
        self.calls.fetch_add(1, Relaxed);
        self.total_ns.fetch_add(ns, Relaxed);
        self.max_ns.fetch_max(ns, Relaxed);
        self.buckets[bucket(ns, &TIMING_BUCKETS_US)].fetch_add(1, Relaxed);
    }
    #[cfg(any(target_os = "android", test))]
    pub(super) fn summary(&self) -> [u64; 3] {
        // Read after the provider's successful FLUSH/CLOSE. These counters are
        // diagnostic only: even a concurrent snapshot never grants ownership.
        let calls = self.calls.load(Relaxed);
        [calls, self.total_ns.load(Relaxed).checked_div(calls).unwrap_or(0) / 1_000, self.max_ns.load(Relaxed) / 1_000]
    }
    #[cfg(any(target_os = "android", test))]
    pub(super) fn histogram(&self) -> [u64; 9] {
        self.buckets.each_ref().map(|count| count.load(Relaxed))
    }
}
pub(super) struct Timer<'a>(&'a Timing, Instant);
impl Drop for Timer<'_> {
    fn drop(&mut self) {
        self.0.record(self.1.elapsed());
    }
}

#[derive(Default)]
pub(super) struct FenceTiming {
    pub wait: Timing,
    failed: AtomicU64,
}
impl FenceTiming {
    pub(super) fn record(&self, elapsed: Duration, ready: bool) {
        self.wait.record(elapsed);
        if !ready {
            self.failed.fetch_add(1, Relaxed);
        }
    }
    #[cfg(any(target_os = "android", test))]
    pub(super) fn failures(&self) -> u64 {
        self.failed.load(Relaxed)
    }
}

#[derive(Default)]
pub(super) struct CallbackTelemetry {
    pub result_fence: FenceTiming,
    pub unused_fence: FenceTiming,
    pub result_parse: Timing,
    pub result_meta: Timing,
    #[cfg(any(target_os = "android", test))]
    pub fmq_read: Timing,
    pub result_dispatch: Timing,
    pub unused_parse: Timing,
    pub unused_dispatch: Timing,
}
impl CallbackTelemetry {
    #[cfg(target_os = "android")]
    pub(super) fn log(&self) {
        // The helper truncates log lines at 399 bytes. Keep phase lists
        // short, even when a long session's counters become large.
        crate::cam_log!(
            "hal: PRIVATE callback us[count,avg,max] result_parse={:?} result_meta={:?} result_dispatch={:?}",
            self.result_parse.summary(),
            self.result_meta.summary(),
            self.result_dispatch.summary()
        );
        crate::cam_log!(
            "hal: PRIVATE callback us[count,avg,max] fmq_read={:?} unused_parse={:?} unused_dispatch={:?}",
            self.fmq_read.summary(),
            self.unused_parse.summary(),
            self.unused_dispatch.summary()
        );
        for (label, timing) in [
            ("result_parse", &self.result_parse),
            ("result_meta", &self.result_meta),
            ("fmq_read", &self.fmq_read),
            ("result_dispatch", &self.result_dispatch),
        ] {
            crate::cam_log!(
                "hal: PRIVATE callback {label} histogram={:?} bounds_us={TIMING_BUCKETS_US:?}",
                timing.histogram()
            );
        }
        // Parse includes synchronous fence waits; the counts below are actual
        // nonempty validly parsed release FDs, not number of buffers/callbacks.
        for (label, timing) in [("result", &self.result_fence), ("unused", &self.unused_fence)] {
            crate::cam_log!(
                "hal: PRIVATE fence {label}_nonempty_calls_avg_max_us={:?} failed={}",
                timing.wait.summary(),
                timing.failures()
            );
            crate::cam_log!(
                "hal: PRIVATE fence {label} histogram={:?} bounds_us={TIMING_BUCKETS_US:?}",
                timing.wait.histogram()
            );
        }
    }
}

/// Sensor-time distribution independent of result arrival, GPU, sink and movie
/// encoder. Use only strictly positive intervals between consecutive observed
/// frame numbers; report gaps/reorder separately instead of normalizing them.
#[cfg(any(target_os = "android", test))]
#[derive(Default)]
pub(super) struct ShutterTelemetry {
    last: Option<(u32, u64)>,
    pub seen: u64,
    pub out_of_order: u64,
    pub skipped: u64,
    pub nonmonotonic: u64,
    pub count: u64,
    total_ns: u64,
    max_ns: u64,
    pub histogram: [u64; 9],
}
#[cfg(any(target_os = "android", test))]
impl ShutterTelemetry {
    pub(super) fn observe(&mut self, frame: u32, stamp: u64) {
        self.seen = self.seen.saturating_add(1);
        if let Some((prior_frame, prior_stamp)) = self.last {
            if frame <= prior_frame {
                self.out_of_order = self.out_of_order.saturating_add(1);
                return;
            }
            if frame - prior_frame != 1 {
                self.skipped = self.skipped.saturating_add(u64::from(frame - prior_frame - 1));
            } else if stamp <= prior_stamp {
                self.nonmonotonic = self.nonmonotonic.saturating_add(1);
            } else {
                let elapsed = stamp - prior_stamp;
                self.count = self.count.saturating_add(1);
                self.total_ns = self.total_ns.saturating_add(elapsed);
                self.max_ns = self.max_ns.max(elapsed);
                let bin = bucket(elapsed, &SHUTTER_BUCKETS_US);
                self.histogram[bin] = self.histogram[bin].saturating_add(1);
            }
        }
        self.last = Some((frame, stamp));
    }
    pub(super) fn summary(&self) -> [u64; 3] {
        [self.count, self.total_ns.checked_div(self.count).unwrap_or(0) / 1_000, self.max_ns / 1_000]
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn fence_buckets_report_actual_waits_and_failure_with_bounded_storage() {
        let f = FenceTiming::default();
        for (ns, ready) in [(0, true), (50_000, true), (50_001, false), (10_001_000, true)] {
            f.record(Duration::from_nanos(ns), ready);
        }
        assert_eq!(f.wait.summary(), [4, 2525, 10001]);
        assert_eq!(f.wait.histogram(), [2, 1, 0, 0, 0, 0, 0, 0, 1]);
        assert_eq!(f.failures(), 1);
        let m = CallbackTelemetry::default();
        // All phases are independently measured; no samples manufactured from
        // a mere callback without a real nonempty fence or FMQ read.
        drop(m.result_parse.guard());
        drop(m.result_meta.guard());
        drop(m.result_dispatch.guard());
        drop(m.fmq_read.guard());
        drop(m.unused_parse.guard());
        drop(m.unused_dispatch.guard());
        assert_eq!(m.result_parse.summary()[0], 1);
        assert_eq!(m.result_meta.summary()[0], 1);
        assert_eq!(m.result_dispatch.summary()[0], 1);
        assert_eq!(m.fmq_read.summary()[0], 1);
        assert_eq!(m.unused_parse.summary()[0], 1);
        assert_eq!(m.unused_dispatch.summary()[0], 1);
        assert_eq!(m.result_fence.wait.summary()[0], 0);
        assert_eq!(m.unused_fence.wait.summary()[0], 0);
    }

    #[test]
    fn shutter_gaps_do_not_fabricate_samples_for_reorder_missing_or_bad_stamp() {
        let mut s = ShutterTelemetry::default();
        s.observe(5, 1_000_000_000);
        s.observe(6, 1_016_666_667);
        s.observe(6, 1_017_000_000); // duplicate
        s.observe(8, 1_066_666_667); // missing 7, gap not a sample
        s.observe(7, 1_033_333_334); // late
        s.observe(9, 1_100_000_000);
        s.observe(10, 1_100_000_000); // repeated PTS
        s.observe(11, 1_220_000_000);
        assert_eq!(s.seen, 8);
        assert_eq!(s.out_of_order, 2);
        assert_eq!(s.skipped, 1);
        assert_eq!(s.nonmonotonic, 1);
        assert_eq!(s.summary(), [3, 56_666, 120_000]);
        assert_eq!(s.histogram, [0, 0, 1, 0, 0, 1, 0, 0, 1]);
    }
}
