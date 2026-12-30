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

// Only the exact live UHD60 route enables these stop-time phase summaries.
// Observed callback/completion times use the same CLOCK_MONOTONIC domain as
// xnuhost's log prefix (runtime/core/src/log.rs), NOT the sensor's timebase.
// Power/count/ownership policy is independent of this optional telemetry.
#[cfg(any(target_os = "android", test))]
mod phase {
    use super::{bucket, Duration, SHUTTER_BUCKETS_US};
    use std::collections::VecDeque;

    const WINDOW_NS: u64 = 2_000_000_000;
    // At most 122 lines per STOP (header, two records per retained 2 s bin, end).
    const MAX_WINDOWS: usize = 60;

    #[derive(Clone, Copy)]
    pub(in crate::backend_hal) enum Stage {
        Submit,
        Readback,
        Sink,
    }

    #[derive(Default)]
    struct Durations {
        calls: u64,
        total_ns: u64,
        max_ns: u64,
    }

    impl Durations {
        fn record(&mut self, elapsed: Duration) {
            let ns = elapsed.as_nanos().min(u64::MAX as u128) as u64;
            self.calls = self.calls.saturating_add(1);
            self.total_ns = self.total_ns.saturating_add(ns);
            self.max_ns = self.max_ns.max(ns);
        }

        fn summary(&self) -> [u64; 3] {
            [self.calls, self.total_ns / 1_000, self.max_ns / 1_000]
        }
    }

    #[derive(Default)]
    struct Window {
        index: u64,
        first_observed_ns: u64,
        last_observed_ns: u64,
        shutter_seen: u64,
        first_sensor_ns: u64,
        last_sensor_ns: u64,
        intervals: Durations,
        histogram: [u64; 9],
        missing: u64,
        reorder: u64,
        nonmonotonic: u64,
        zero: u64,
        stages: [Durations; 3],
    }

    // Called under the existing Stream mutex using the clock at observation,
    // so no second lock or per-event allocation and no reordering across
    // worker completion/callback observations. Intervals and whole operation
    // wall times are assigned to the bin of the *later* observation, not
    // divided between bins. This is correlation, not exact resource occupancy.
    pub(in crate::backend_hal) struct PhaseTelemetry {
        session_mono_ns: u64,
        windows: VecDeque<Window>,
        dropped_windows: u64,
        invalid_observation_times: u64,
        last_observed_ns: u64,
        last_shutter: Option<(u32, u64)>,
    }

    impl PhaseTelemetry {
        pub(in crate::backend_hal) fn new(session_mono_ns: u64) -> Option<Self> {
            if session_mono_ns == 0 {
                return None;
            }
            let mut windows = VecDeque::new();
            // Telemetry must not fail camera startup or allocate at frame cadence.
            windows.try_reserve_exact(MAX_WINDOWS).ok()?;
            Some(Self {
                session_mono_ns,
                windows,
                dropped_windows: 0,
                invalid_observation_times: 0,
                last_observed_ns: 0,
                last_shutter: None,
            })
        }

        fn window(&mut self, observed_ns: u64) -> Option<&mut Window> {
            if observed_ns < self.session_mono_ns || observed_ns < self.last_observed_ns {
                self.invalid_observation_times = self.invalid_observation_times.saturating_add(1);
                return None;
            }
            self.last_observed_ns = observed_ns;
            let index = observed_ns / WINDOW_NS;
            if self.windows.back().is_none_or(|w| w.index != index) {
                if self.windows.len() == MAX_WINDOWS {
                    self.windows.pop_front();
                    self.dropped_windows = self.dropped_windows.saturating_add(1);
                }
                // No manufactured empty bins across long stalls or a partial window.
                self.windows.push_back(Window { index, first_observed_ns: observed_ns, ..Window::default() });
            }
            let window = self.windows.back_mut().unwrap();
            window.last_observed_ns = observed_ns;
            Some(window)
        }

        pub(in crate::backend_hal) fn shutter(&mut self, observed_ns: u64, frame: u32, stamp: u64) {
            let last = self.last_shutter;
            let Some(window) = self.window(observed_ns) else { return };
            window.shutter_seen = window.shutter_seen.saturating_add(1);
            if last.is_some_and(|(previous, _)| frame <= previous) {
                window.reorder = window.reorder.saturating_add(1);
                return;
            }
            if stamp == 0 {
                window.zero = window.zero.saturating_add(1);
            } else {
                if window.first_sensor_ns == 0 {
                    window.first_sensor_ns = stamp;
                }
                window.last_sensor_ns = stamp;
            }
            if let Some((previous, previous_stamp)) = last {
                if frame - previous != 1 {
                    window.missing = window.missing.saturating_add(u64::from(frame - previous - 1));
                } else if stamp != 0 && previous_stamp != 0 {
                    if stamp <= previous_stamp {
                        window.nonmonotonic = window.nonmonotonic.saturating_add(1);
                    } else {
                        let elapsed = stamp - previous_stamp;
                        window.intervals.record(Duration::from_nanos(elapsed));
                        let bin = bucket(elapsed, &SHUTTER_BUCKETS_US);
                        window.histogram[bin] = window.histogram[bin].saturating_add(1);
                    }
                }
            }
            self.last_shutter = Some((frame, stamp));
        }

        pub(in crate::backend_hal) fn stage(&mut self, observed_ns: u64, stage: Stage, elapsed: Duration) {
            if let Some(window) = self.window(observed_ns) {
                window.stages[stage as usize].record(elapsed);
            }
        }

        fn emit(&self, dropped_sessions: u64, mut write: impl FnMut(&str) -> bool) -> bool {
            let id = self.session_mono_ns;
            if !write(&format!(
                "hal: PRIVATE phase session_mono_ns={id} windows={} dropped_windows={} dropped_sessions={} invalid_observation_times={} width_ms={} sh_bounds_us={:?}",
                self.windows.len(), self.dropped_windows, dropped_sessions, self.invalid_observation_times, WINDOW_NS / 1_000_000, SHUTTER_BUCKETS_US
            )) {
                return false;
            }
            for window in &self.windows {
                let start_ms = window.index * (WINDOW_NS / 1_000_000);
                let end_ms = start_ms + (WINDOW_NS / 1_000_000);
                // Actual observation limits expose partial first/last bins.
                // Keep the two bounded records separate for the 399-byte helper log.
                if !write(&format!(
                    "hal: PRIVATE phase session_mono_ns={id} mono_ms=[{start_ms},{end_ms}) observed_ms=[{},{}] sh_seen={} sensor_ns=[{},{}] sh_us(count,total,max)={:?} missing={} reorder={} nonmonotonic={} zero={} hist={:?}",
                    window.first_observed_ns / 1_000_000,
                    window.last_observed_ns / 1_000_000,
                    window.shutter_seen, window.first_sensor_ns, window.last_sensor_ns,
                    window.intervals.summary(), window.missing, window.reorder, window.nonmonotonic, window.zero, window.histogram
                )) {
                    return false;
                }
                if !write(&format!(
                    "hal: PRIVATE phase session_mono_ns={id} mono_start_ms={start_ms} stage_us(count,total,max) submit={:?} readback={:?} sink={:?}",
                    window.stages[Stage::Submit as usize].summary(),
                    window.stages[Stage::Readback as usize].summary(),
                    window.stages[Stage::Sink as usize].summary()
                )) {
                    return false;
                }
            }
            write(&format!("hal: PRIVATE phase end session_mono_ns={id} windows={}", self.windows.len()))
        }
    }

    #[cfg(target_os = "android")]
    mod deferred {
        use super::PhaseTelemetry;
        use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
        use std::sync::Mutex;

        static PENDING: Mutex<Option<PhaseTelemetry>> = Mutex::new(None);
        static EMITTING: AtomicBool = AtomicBool::new(false);
        static DROPPED: AtomicU64 = AtomicU64::new(0);

        // The current snapshot is not emitted under STOP's HAL deadline.
        // A single nonblocking stash survives until the helper's State reply.
        // A busy previous writer/replaced snapshot loses diagnostics only.
        pub(in crate::backend_hal) fn queue(phase: PhaseTelemetry) {
            if let Ok(mut pending) = PENDING.try_lock() {
                if pending.replace(phase).is_some() {
                    DROPPED.fetch_add(1, Ordering::Relaxed);
                }
            } else {
                DROPPED.fetch_add(1, Ordering::Relaxed);
            }
        }

        struct Permit;
        impl Drop for Permit {
            fn drop(&mut self) {
                EMITTING.store(false, Ordering::Release);
            }
        }

        // Called *after* the MSG_DONTWAIT State reply; failed replies discard
        // their snapshot rather than attaching it to a later command. The worker
        // owns only diagnostic values, no Stream/HAL/codec or stderr lock.
        // If an output pipe/filesystem wedges, at most one writer and one
        // pending snapshot exist; STOP/START never wait for that writer.
        pub(crate) fn flush_after_state(sent: bool) {
            let Some(phase) = PENDING.try_lock().ok().and_then(|mut p| p.take()) else { return };
            if !sent || EMITTING.compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire).is_err() {
                DROPPED.fetch_add(1, Ordering::Relaxed);
                return;
            }
            let permit = Permit; // also dropped if thread creation fails
            let worker = std::thread::Builder::new().name("private-phase-log".into()).spawn(move || {
                let _permit = permit;
                let dropped = DROPPED.swap(0, Ordering::Relaxed);
                if !phase.emit(dropped, |line| {
                    let line = format!("oneios-camera: {}\n", crate::util::truncate(line, 399));
                    let mut ready = libc::pollfd { fd: libc::STDERR_FILENO, events: libc::POLLOUT, revents: 0 };
                    // SAFETY: one valid pollfd, immediate poll, then a single bounded
                    // write on inherited stderr. The helper ignores SIGPIPE. A write
                    // can still race fd readiness (or block on a filesystem), which
                    // is why only this detached worker may perform it. No fd flags
                    // or std::io::stderr lock change, and no retry on backpressure.
                    unsafe {
                        libc::poll(&mut ready, 1, 0) > 0
                            && ready.revents == libc::POLLOUT
                            && libc::write(libc::STDERR_FILENO, line.as_ptr().cast(), line.len()) == line.len() as isize
                    }
                }) {
                    DROPPED.fetch_add(dropped.saturating_add(1), Ordering::Relaxed);
                }
            });
            if worker.is_err() {
                DROPPED.fetch_add(1, Ordering::Relaxed);
            }
            // Detach: no logging operation may become a camera-control dependency.
        }
    }

    #[cfg(target_os = "android")]
    pub(crate) use deferred::flush_after_state;
    #[cfg(target_os = "android")]
    impl PhaseTelemetry {
        pub(in crate::backend_hal) fn queue_after_state(self) {
            deferred::queue(self);
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;
        #[test]
        fn partial_windows_and_cross_boundary_interval_use_later_host_observation() {
            let mut t = PhaseTelemetry::new(1).unwrap();
            t.stage(WINDOW_NS - 50, Stage::Submit, Duration::from_micros(123));
            t.shutter(WINDOW_NS - 1, 9, 4_000_000_000);
            t.shutter(WINDOW_NS, 10, 4_016_666_667);
            t.stage(WINDOW_NS + 7, Stage::Readback, Duration::from_micros(500));
            t.stage(WINDOW_NS + 8, Stage::Sink, Duration::from_micros(250));
            assert_eq!(t.windows.len(), 2);
            let first = &t.windows[0];
            let next = &t.windows[1];
            assert_eq!(
                (first.index, first.first_observed_ns, first.last_observed_ns),
                (0, WINDOW_NS - 50, WINDOW_NS - 1)
            );
            assert_eq!((next.index, next.first_observed_ns, next.last_observed_ns), (1, WINDOW_NS, WINDOW_NS + 8));
            assert_eq!(first.stages[Stage::Submit as usize].summary(), [1, 123, 123]);
            assert_eq!(first.intervals.summary(), [0, 0, 0]);
            assert_eq!(next.intervals.summary(), [1, 16_666, 16_666]);
            assert_eq!(next.histogram[2], 1);
            assert_eq!(next.stages[Stage::Readback as usize].summary(), [1, 500, 500]);
            assert_eq!(next.stages[Stage::Sink as usize].summary(), [1, 250, 250]);
            assert_eq!((next.first_sensor_ns, next.last_sensor_ns), (4_016_666_667, 4_016_666_667));
        }

        #[test]
        fn no_fabricated_shutter_interval_on_reorder_missing_zero_or_nonmonotonic() {
            let mut t = PhaseTelemetry::new(1).unwrap();
            for (i, (frame, stamp)) in [
                (5, 1_000_000_000),
                (6, 1_016_666_667),
                (6, 1_017_000_000),
                (8, 1_066_666_667),
                (7, 1_033_333_334),
                (9, 1_100_000_000),
                (10, 1_100_000_000),
                (11, 0),
                (12, 1_120_000_000),
                (13, 1_240_000_000),
            ]
            .into_iter()
            .enumerate()
            {
                t.shutter(i as u64 + 1, frame, stamp);
            }
            let w = &t.windows[0];
            assert_eq!((w.shutter_seen, w.reorder, w.missing, w.nonmonotonic, w.zero), (10, 2, 1, 1, 1));
            assert_eq!(w.histogram, [0, 0, 1, 0, 0, 1, 0, 0, 1]);
            assert_eq!(w.intervals.summary(), [3, 170_000, 120_000]);
        }

        #[test]
        fn phase_output_is_bounded_and_stops_at_first_failed_write() {
            let mut t = PhaseTelemetry::new(1).unwrap();
            for i in 0..MAX_WINDOWS {
                let host = 94_000_000_000_000 + i as u64 * WINDOW_NS;
                t.shutter(host, i as u32, host + 1);
                t.stage(host + 1, Stage::Submit, Duration::from_micros(20_000));
            }
            let mut lines = Vec::new();
            assert!(t.emit(3, |s| {
                lines.push(s.to_owned());
                true
            }));
            assert_eq!(lines.len(), 2 * MAX_WINDOWS + 2);
            assert!(lines[0].contains("dropped_sessions=3"));
            assert!(lines.iter().all(|line| line.contains("session_mono_ns=1")));
            assert!(lines.last().unwrap().contains("phase end"));
            assert!(lines.iter().all(|line| line.len() <= 399));
            let mut tries = 0;
            assert!(!t.emit(0, |_| {
                tries += 1;
                tries < 3
            }));
            assert_eq!(tries, 3);
        }

        #[test]
        fn bounded_history_retains_recent_nonempty_bins_and_rejects_clock_regression() {
            let mut t = PhaseTelemetry::new(1).unwrap();
            assert!(t.windows.capacity() >= MAX_WINDOWS);
            let capacity = t.windows.capacity();
            for i in 0..MAX_WINDOWS + 5 {
                t.stage(i as u64 * WINDOW_NS + 8, Stage::Submit, Duration::from_micros(1));
            }
            assert_eq!(t.windows.len(), MAX_WINDOWS);
            assert_eq!(t.windows.capacity(), capacity);
            assert_eq!(t.dropped_windows, 5);
            assert_eq!(t.windows[0].index, 5);
            let last = t.last_observed_ns;
            t.stage(last - 1, Stage::Submit, Duration::from_micros(15));
            t.shutter(0, 0, 99);
            assert_eq!(t.invalid_observation_times, 2);
            assert_eq!(t.windows.back().unwrap().stages[Stage::Submit as usize].summary(), [1, 1, 1]);
            t.stage(last + 10 * WINDOW_NS, Stage::Submit, Duration::from_nanos(u64::MAX));
            assert_eq!(t.windows.len(), MAX_WINDOWS);
            assert_eq!(t.dropped_windows, 6);
            assert_eq!(t.windows.back().unwrap().index, MAX_WINDOWS as u64 + 14);
            assert_eq!(
                t.windows.back().unwrap().stages[Stage::Submit as usize].summary(),
                [1, u64::MAX / 1_000, u64::MAX / 1_000]
            );
        }
    }
}
#[cfg(target_os = "android")]
pub(crate) use phase::flush_after_state as flush_private_phase_after_state;
#[cfg(target_os = "android")]
pub(super) use phase::{PhaseTelemetry, Stage as PhaseStage};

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
