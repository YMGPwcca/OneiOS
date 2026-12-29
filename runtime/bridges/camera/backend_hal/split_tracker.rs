// SPDX-License-Identifier: MIT
//! Two outputs may arrive in either order and in different CaptureResults. Bind both to the issued frame,
//! keep every buffer unavailable until its own consumer is done, and audit only the requested sample window.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Owner {
    Idle,
    Hal(Option<u32>),
    Reading(u32),
}
#[derive(Clone, Copy, Default)]
struct Evidence {
    frame: Option<u32>,
    pts: u64,
    preview: bool,
}
struct Pending {
    frame: u32,
    mask: u8,
}
pub(super) struct Tracker {
    preview_count: usize,
    slots: Vec<Owner>,
    frames: Vec<Pending>,
    recent: [Evidence; 256],
}
impl Tracker {
    pub fn new(preview: usize, record: usize, fps: i32) -> Option<Self> {
        (matches!(fps, 30 | 60) && (1..=8).contains(&preview) && (1..=8).contains(&record)).then(|| Self {
            preview_count: preview,
            slots: vec![Owner::Idle; preview + record],
            frames: Vec::with_capacity(preview + record),
            recent: [Evidence::default(); 256],
        })
    }
    /// Unreturned targets plus unfinished consumers must fit the actual pool on each lane.
    /// Submit the unchanged pair of outputs on every request, and retain buffers until their
    /// CPU/GPU reader has finished. HAL prefetch loans do not themselves represent extra captures.
    pub fn room(&self) -> bool {
        let (preview, record) = self.slots.split_at(self.preview_count);
        let room = |bit: u8, slots: &[Owner]| {
            self.frames.iter().filter(|p| p.mask & bit != 0).count()
                + slots.iter().filter(|o| matches!(o, Owner::Reading(_))).count()
                < slots.len()
        };
        room(2, record) && room(1, preview)
    }
    pub fn issue(&mut self, frame: u32) -> bool {
        if !self.room() || self.frames.iter().any(|p| p.frame == frame) {
            return false;
        }
        self.frames.push(Pending { frame, mask: 3 });
        self.recent[frame as usize % 256] = Evidence { frame: Some(frame), ..Default::default() };
        true
    }
    fn tag(&self, index: usize) -> Option<i32> {
        (index < self.slots.len()).then_some(if index < self.preview_count { 0 } else { 2 })
    }
    pub fn idle(&self, index: usize) -> bool {
        self.slots.get(index) == Some(&Owner::Idle)
    }
    pub fn reading(&self, index: usize) -> bool {
        matches!(self.slots.get(index), Some(Owner::Reading(_)))
    }
    pub fn loan(&mut self, index: usize, stream: i32, frame: Option<u32>) -> bool {
        if self.tag(index) != Some(stream) || self.slots[index] != Owner::Idle {
            return false;
        }
        self.slots[index] = Owner::Hal(frame);
        true
    }
    pub fn unused(&mut self, index: usize, stream: i32) -> bool {
        if self.tag(index) != Some(stream) || self.slots[index] != Owner::Hal(None) {
            return false;
        }
        self.slots[index] = Owner::Idle;
        true
    }
    pub fn returned(&mut self, frame: u32, stream: i32, index: usize) -> bool {
        if self.tag(index) != Some(stream) || !matches!(self.slots[index],Owner::Hal(f) if f.is_none()||f==Some(frame))
        {
            return false;
        }
        let Some(p) = self.frames.iter().position(|p| p.frame == frame) else { return false };
        let bit = if stream == 0 { 1 } else { 2 };
        if self.frames[p].mask & bit == 0 {
            return false;
        }
        self.frames[p].mask &= !bit;
        if self.frames[p].mask == 0 {
            self.frames.swap_remove(p);
        }
        self.slots[index] = Owner::Reading(frame);
        true
    }
    pub fn read(&mut self, frame: u32, stream: i32, index: usize, time: u64) -> bool {
        if self.tag(index) != Some(stream) || self.slots[index] != Owner::Reading(frame) {
            return false;
        }
        let slot = &mut self.recent[frame as usize % 256];
        if slot.frame != Some(frame) || (stream == 2 && time == 0) {
            return false;
        }
        if stream == 0 {
            slot.preview = true;
        } else {
            slot.pts = time;
        }
        self.slots[index] = Owner::Idle;
        true
    }
    pub fn evidence(&self, times: &[u64]) -> Result<Option<(u64, u64)>, &'static str> {
        if !(60..=120).contains(&times.len()) || times.contains(&0) {
            return Err("invalid record PTS range");
        }
        let mut candidates = self.recent.iter().filter(|e| e.pts == times[0]);
        let Some(first) = candidates.next().and_then(|e| e.frame) else { return Ok(None) };
        if candidates.next().is_some() {
            return Err("ambiguous first PRIVATE record PTS");
        }
        let mut previews = 0;
        for (i, &t) in times.iter().enumerate() {
            let frame = first.checked_add(i as u32).ok_or("wrapped PRIVATE frame")?;
            let e = self.recent[frame as usize % 256];
            if e.frame != Some(frame) || e.pts != t {
                return Err("PRIVATE readback not correlated to consecutive capture frames");
            }
            if !e.preview {
                return Ok(None);
            }
            previews += 1;
        }
        Ok(Some((previews, times.len() as u64)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn no_reuse_or_double_release_with_independent_callbacks() {
        let mut t = Tracker::new(1, 1, 60).unwrap();
        assert!(t.issue(0));
        assert!(t.loan(0, 0, None));
        assert!(t.loan(1, 2, Some(0)));
        assert!(!t.returned(1, 2, 1));
        assert!(t.returned(0, 2, 1));
        assert!(!t.room());
        assert!(!t.unused(1, 2));
        assert!(!t.idle(1));
        assert!(!t.loan(1, 2, None));
        assert!(!t.returned(0, 2, 1));
        assert!(t.returned(0, 0, 0));
        assert!(!t.room());
        assert!(!t.read(0, 2, 0, 42));
        assert!(t.read(0, 2, 1, 42));
        assert!(t.read(0, 0, 0, 0));
        assert!(t.idle(1));
        assert!(!t.idle(100));
        assert!(t.issue(1));
        assert!(t.loan(1, 2, None));
        assert!(t.unused(1, 2));
    }
    #[test]
    fn preview_returns_must_match_the_record_window_even_after_out_of_order_results() {
        for fps in [30, 60] {
            let mut t = Tracker::new(2, 2, fps).unwrap();
            let mut stamps = Vec::new();
            for f in 7..=126 {
                let pts = f as u64 * 123;
                stamps.push(pts);
                assert!(t.issue(f));
                assert!(t.loan(2, 2, None));
                assert!(t.loan(0, 0, Some(f)));
                assert!(t.returned(f, 0, 0));
                if f < 126 {
                    assert!(t.read(f, 0, 0, 0));
                }
                assert!(t.returned(f, 2, 2));
                assert!(t.read(f, 2, 2, pts));
            }
            assert_eq!(t.evidence(&stamps), Ok(None));
            assert!(t.read(126, 0, 0, 0));
            assert_eq!(t.evidence(&stamps), Ok(Some((120, 120))));
            stamps.swap(17, 18);
            assert!(t.evidence(&stamps).is_err());
        }
    }
    #[test]
    fn every_repeating_request_targets_both_and_larger_pool_still_bounded() {
        let mut t = Tracker::new(8, 6, 60).unwrap();
        for frame in 0..6u32 {
            assert!(t.issue(frame));
            assert!(t.loan(frame as usize, 0, None));
            assert!(t.loan(8 + frame as usize, 2, None));
            assert!(t.returned(frame, 0, frame as usize));
            assert!(t.read(frame, 0, frame as usize, 0));
            assert!(t.returned(frame, 2, 8 + frame as usize));
        }
        assert!(!t.room());
        assert!(t.reading(11));
        assert!(t.read(3, 2, 11, 100));
        assert!(!t.reading(11));
        assert!(t.issue(6));
        assert!(!t.issue(7));
    }
    #[test]
    fn reject_unissued_duplicate_return_and_over_cap() {
        for args in [(0, 1, 30), (1, 9, 60), (1, 0, 60), (2, 2, 24)] {
            assert!(Tracker::new(args.0, args.1, args.2).is_none());
        }
        let mut t = Tracker::new(1, 1, 60).unwrap();
        assert!(t.loan(0, 0, None));
        assert!(!t.returned(1, 0, 0));
        assert!(t.issue(1));
        assert!(!t.issue(1));
        assert!(t.returned(1, 0, 0)); // odd frames also carry preview
        assert!(!t.returned(1, 0, 0));
        assert!(!t.unused(0, 0));
        assert!(t.read(1, 0, 0, 0));
        assert!(t.loan(0, 0, None));
        assert!(t.unused(0, 0));
        assert!(!t.unused(0, 0));
        assert!(!t.loan(0, 2, Some(1)));
    }
}
