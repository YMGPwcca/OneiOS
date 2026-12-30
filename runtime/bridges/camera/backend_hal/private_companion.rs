// SPDX-License-Identifier: MIT
//! Optional, bounded CPU YUV preview evidence. Never waits for a record or uses
//! stale metadata. The camera HAL's ordinary release witness remains authoritative.
use super::{TAG_CONTROL_ZOOM_RATIO, TAG_SCALER_CROP_REGION};
use crate::meta::{find_unique, MetaError, CAM_META_BYTE, CAM_META_FLOAT, CAM_META_INT32};
use crate::proto::{PRIVATE_FHD_COMPANION_BYTES, PRIVATE_UHD_BYTES};

const STABILIZATION: u32 = 0x0001_0011; // ACAMERA_CONTROL_VIDEO_STABILIZATION_MODE
const META_SLOTS: usize = 64;
const STAGING_SLOTS: usize = 3;
pub(super) const WIDTH: usize = 1920;
pub(super) const HEIGHT: usize = 1080;

#[derive(Clone, Copy, Default)]
struct Evidence {
    frame: Option<u32>,
    stab: Option<u8>,
    crop: Option<[i32; 4]>,
    zoom: Option<u32>,
    invalid: bool,
    partials: u32,
}

struct ProofBook {
    rows: [Evidence; META_SLOTS],
    active: [i32; 4],
    zoom: (f32, f32),
    partial_count: u8,
}
impl ProofBook {
    fn new(active: [i32; 4], zoom: (f32, f32), partial_count: u8) -> Self {
        Self { rows: [Evidence::default(); META_SLOTS], active, zoom, partial_count }
    }

    fn observe(&mut self, frame: u32, partial: Option<u32>, metadata: &[u8]) {
        let row = &mut self.rows[frame as usize % META_SLOTS];
        if row.frame.is_some_and(|f| f != frame && frame.wrapping_sub(f) > i32::MAX as u32) {
            return;
        }
        if row.frame != Some(frame) {
            *row = Evidence { frame: Some(frame), ..Evidence::default() };
        }
        if row.invalid {
            return;
        }
        let Some(partial) = partial.filter(|n| (1..=u32::from(self.partial_count)).contains(n)) else {
            row.invalid = true;
            return;
        };
        let bit = 1u32 << (partial - 1);
        if row.partials & bit != 0 {
            row.invalid = true;
            return;
        }
        row.partials |= bit;
        let stab = match find_unique(metadata, STABILIZATION) {
            Err(MetaError::NotFound) => None,
            Ok(v) if v.ty == CAM_META_BYTE && v.count == 1 && matches!(v.data[0], 0 | 2) => Some(v.data[0]),
            _ => {
                row.invalid = true;
                None
            }
        };
        let crop = match find_unique(metadata, TAG_SCALER_CROP_REGION) {
            Err(MetaError::NotFound) => None,
            Ok(v) if v.ty == CAM_META_INT32 && v.count == 4 => {
                let r = std::array::from_fn(|i| v.i32_at(i));
                if crop_in(r, self.active) {
                    Some(r)
                } else {
                    row.invalid = true;
                    None
                }
            }
            _ => {
                row.invalid = true;
                None
            }
        };
        let zoom = match find_unique(metadata, TAG_CONTROL_ZOOM_RATIO) {
            Err(MetaError::NotFound) => None,
            Ok(v) if v.ty == CAM_META_FLOAT && v.count == 1 => {
                let z = v.f32_at(0);
                if z.is_finite() && z > 0.0 && z >= self.zoom.0 && z <= self.zoom.1 {
                    Some(z.to_bits())
                } else {
                    row.invalid = true;
                    None
                }
            }
            _ => {
                row.invalid = true;
                None
            }
        };
        row.invalid |= !merge(&mut row.stab, stab) || !merge(&mut row.crop, crop) || !merge(&mut row.zoom, zoom);
    }

    fn complete_mask(&self) -> u32 {
        u32::MAX >> (32 - self.partial_count)
    }
    fn definitely_invalid(&self, frame: u32) -> bool {
        let row = self.rows[frame as usize % META_SLOTS];
        row.frame == Some(frame) && (row.invalid || (row.partials == self.complete_mask() && !self.valid(frame)))
    }
    fn valid(&self, frame: u32) -> bool {
        let row = self.rows[frame as usize % META_SLOTS];
        let all = self.complete_mask();
        row.frame == Some(frame)
            && !row.invalid
            && row.partials == all
            && row.stab.is_some()
            && row.crop.is_some()
            && row.zoom.is_some()
    }
}

fn merge<T: Copy + Eq>(old: &mut Option<T>, new: Option<T>) -> bool {
    match (*old, new) {
        (_, None) => true,
        (None, Some(v)) => {
            *old = Some(v);
            true
        }
        (Some(x), Some(y)) => x == y,
    }
}
// Both raw NDK tags use [left, top, width, height], not Java Rect's
// right/bottom. The active array is independently verified from characteristics.
fn crop_in(c: [i32; 4], a: [i32; 4]) -> bool {
    c[2] > 0
        && c[3] > 0
        && a[2] > 0
        && a[3] > 0
        && c[0] >= a[0]
        && c[1] >= a[1]
        && i64::from(c[0]) + i64::from(c[2]) <= i64::from(a[0]) + i64::from(a[2])
        && i64::from(c[1]) + i64::from(c[3]) <= i64::from(a[1]) + i64::from(a[3])
}

/// Sparse, conservative framing sanity check: matching 2x2 luma sampling
/// positions must exhibit positive high correlation and comparable intensity.
/// This neither promises identical vendor tuning nor accepts a flat scene as
/// visual evidence. Metadata and exact frame identity are separate requirements.
pub(super) fn framing_sane(primary: &[u8], preview: &[u8]) -> bool {
    if primary.len() != PRIVATE_UHD_BYTES || preview.len() != PRIVATE_FHD_COMPANION_BYTES {
        return false;
    }
    let (mut sa, mut sb, mut aa, mut bb, mut ab, mut diff) = (0i64, 0i64, 0i64, 0i64, 0i64, 0i64);
    let (mut uv_diff, mut uv_swapped) = (0i64, 0i64);
    const NX: usize = 24;
    const NY: usize = 14;
    const N: i64 = (NX * NY) as i64;
    for iy in 1..=NY {
        let y = iy * HEIGHT / (NY + 1);
        for ix in 1..=NX {
            let x = ix * WIDTH / (NX + 1);
            let at = y * 2 * WIDTH * 2 + x * 2;
            let a = (i64::from(primary[at])
                + i64::from(primary[at + 1])
                + i64::from(primary[at + WIDTH * 2])
                + i64::from(primary[at + WIDTH * 2 + 1])
                + 2)
                / 4;
            let b = i64::from(preview[y * WIDTH + x]);
            sa += a;
            sb += b;
            aa += a * a;
            bb += b * b;
            ab += a * b;
            diff += (a - b).abs();
            // Compare corresponding chroma samples in packed NV12 at the
            // same sparse locations; 2x2 primary chroma maps to one FHD pair.
            let (cx, cy) = (x / 2, y / 2);
            let puv = WIDTH * HEIGHT * 4 + cy * 2 * WIDTH * 2 + cx * 4;
            let suv = WIDTH * HEIGHT + cy * WIDTH + cx * 2;
            let chroma = |j| {
                (i64::from(primary[puv + j])
                    + i64::from(primary[puv + j + 2])
                    + i64::from(primary[puv + j + WIDTH * 2])
                    + i64::from(primary[puv + j + WIDTH * 2 + 2])
                    + 2)
                    / 4
            };
            let (u, v) = (chroma(0), chroma(1));
            let (su, sv) = (i64::from(preview[suv]), i64::from(preview[suv + 1]));
            uv_diff += (u - su).abs() + (v - sv).abs();
            uv_swapped += (u - sv).abs() + (v - su).abs();
        }
    }
    let (va, vb, cov) = (N * aa - sa * sa, N * bb - sb * sb, N * ab - sa * sb);
    if va < N * N * 64
        || vb < N * N * 64
        || cov <= 0
        || diff > N * 24
        || uv_diff > N * 36
        || uv_diff > uv_swapped + N * 8
    {
        return false;
    }
    // r >= 0.95, with integer arithmetic and no sqrt.
    i128::from(cov) * i128::from(cov) * 400 >= i128::from(va) * i128::from(vb) * 361
}

/// Exact YUV420 sample spans. The Android format guarantees three planes;
/// only the validated visible samples are read, not padding beyond the last.
pub(super) fn plane_spans(y_stride: usize, c_stride: usize, c_step: usize) -> Option<(usize, usize)> {
    if !(WIDTH..=WIDTH + 4096).contains(&y_stride)
        || !matches!(c_step, 1 | 2)
        || !(WIDTH / 2 * c_step..=WIDTH * 2 + 4096).contains(&c_stride)
    {
        return None;
    }
    let y = y_stride.checked_mul(HEIGHT - 1)?.checked_add(WIDTH)?;
    let c = c_stride.checked_mul(HEIGHT / 2 - 1)?.checked_add((WIDTH / 2 - 1) * c_step + 1)?;
    Some((y, c))
}

pub(super) fn pack_preview(
    y: &[u8],
    cb: &[u8],
    cr: &[u8],
    y_stride: usize,
    c_stride: usize,
    c_step: usize,
    out: &mut [u8],
) -> bool {
    let Some((ys, cs)) = plane_spans(y_stride, c_stride, c_step) else { return false };
    if y.len() < ys || cb.len() < cs || cr.len() < cs || out.len() != PRIVATE_FHD_COMPANION_BYTES {
        return false;
    }
    let (luma, uv) = out.split_at_mut(WIDTH * HEIGHT);
    if y_stride == WIDTH {
        luma.copy_from_slice(&y[..luma.len()]);
    } else {
        for row in 0..HEIGHT {
            luma[row * WIDTH..(row + 1) * WIDTH].copy_from_slice(&y[row * y_stride..row * y_stride + WIDTH]);
        }
    }
    let interleaved = c_step == 2 && std::ptr::eq(cr.as_ptr(), cb.as_ptr().wrapping_add(1));
    if interleaved && c_stride == WIDTH {
        // Final Cr lies one byte beyond Cb slice and is sourced independently.
        let n = uv.len();
        uv[..n - 1].copy_from_slice(&cb[..n - 1]);
        uv[n - 1] = cr[n - 2];
    } else {
        for row in 0..HEIGHT / 2 {
            let at = row * c_stride;
            let dst = &mut uv[row * WIDTH..(row + 1) * WIDTH];
            if interleaved && row + 1 < HEIGHT / 2 {
                dst.copy_from_slice(&cb[at..at + WIDTH]);
            } else {
                for (x, d) in dst.as_chunks_mut::<2>().0.iter_mut().enumerate() {
                    d[0] = cb[at + x * c_step];
                    d[1] = cr[at + x * c_step];
                }
            }
        }
    }
    true
}

/// Separate physical preview gralloc lease; packed staging lives only in helper
/// memory. Only one queued job, one CPU reader, and at most three packed buffers.
pub(super) struct Job {
    pub frame: u32,
    pub index: usize,
    pub buffer: usize,
    pub bytes: Vec<u8>,
}

pub(super) struct Staging {
    free: Vec<Vec<u8>>,
    ready: Vec<(u32, Vec<u8>)>,
    pub pending: Option<Job>,
    proof: ProofBook,
    latest_primary: Option<u32>,
    pub packed: u64,
    pub used: u64,
    pub missed: u64,
    pub ineligible: u64,
    pub bad_framing: u64,
    pub busy: u64,
    pub attempts: u64,
    pub disabled: bool,
    pub skipped: u64,
}
impl Staging {
    pub(super) fn new(active: [i32; 4], range: Option<(f32, f32)>, partial_count: u8) -> Option<Self> {
        let range = range.filter(|(lo, hi)| lo.is_finite() && hi.is_finite() && *lo > 0. && *hi >= *lo)?;
        if !crop_in(active, active) || !(1..=32).contains(&partial_count) {
            return None;
        }
        let mut free = Vec::new();
        let mut ready = Vec::new();
        free.try_reserve_exact(STAGING_SLOTS).ok()?;
        ready.try_reserve_exact(STAGING_SLOTS).ok()?;
        for _ in 0..STAGING_SLOTS {
            let mut bytes = Vec::new();
            bytes.try_reserve_exact(PRIVATE_FHD_COMPANION_BYTES).ok()?;
            bytes.resize(PRIVATE_FHD_COMPANION_BYTES, 0);
            free.push(bytes);
        }
        Some(Self {
            free,
            ready,
            pending: None,
            proof: ProofBook::new(active, range, partial_count),
            latest_primary: None,
            packed: 0,
            used: 0,
            missed: 0,
            ineligible: 0,
            bad_framing: 0,
            busy: 0,
            attempts: 0,
            disabled: false,
            skipped: 0,
        })
    }

    pub(super) fn observe(&mut self, frame: u32, partial: Option<u32>, metadata: &[u8]) {
        self.proof.observe(frame, partial, metadata);
    }

    pub(super) fn processing_allowed(&mut self, frame: u32) -> bool {
        if self.disabled
            || self.proof.definitely_invalid(frame)
            || self.latest_primary.is_some_and(|last| frame <= last)
        {
            self.skipped += 1;
            false
        } else {
            true
        }
    }

    pub(super) fn enqueue(&mut self, frame: u32, index: usize, buffer: usize) -> bool {
        if !self.processing_allowed(frame) {
            return false;
        }
        if self.pending.is_some() || self.latest_primary.is_some_and(|last| frame <= last) {
            self.busy += 1;
            return false;
        }
        let bytes = self.free.pop().or_else(|| {
            let i = self.ready.iter().enumerate().min_by_key(|(_, r)| r.0)?.0;
            Some(self.ready.swap_remove(i).1)
        });
        let Some(bytes) = bytes else {
            self.busy += 1;
            return false;
        };
        self.pending = Some(Job { frame, index, buffer, bytes });
        true
    }
    pub(super) fn finish(&mut self, job: Job, valid: bool) {
        if valid {
            self.packed += 1;
            if !self.disabled && self.latest_primary.is_none_or(|last| job.frame > last) {
                self.ready.push((job.frame, job.bytes));
                return;
            }
        }
        self.free.push(job.bytes);
    }
    /// Claim only this frame. A missing/stale/unknown source cannot delay or
    /// replace the primary. Old packed frames are immediately recycled.
    fn maybe_disable(&mut self) {
        if self.attempts >= 60 && self.used == 0 {
            self.disabled = true;
            // Only already-unlocked packed data. Pending/active gralloc loans
            // stay owned by the preview worker until normal exact release.
            while let Some((_, bytes)) = self.ready.pop() {
                self.free.push(bytes);
            }
        }
    }
    pub(super) fn take(&mut self, frame: u32, role_known: bool) -> Option<Vec<u8>> {
        if self.disabled {
            return None;
        }
        self.attempts += 1;
        if self.latest_primary.is_some_and(|last| frame <= last) {
            self.missed += 1;
            self.maybe_disable();
            return None;
        }
        self.latest_primary = Some(frame);
        let pos = self.ready.iter().position(|(f, _)| *f == frame);
        let got = pos.map(|i| self.ready.swap_remove(i).1);
        let mut i = 0;
        while i < self.ready.len() {
            if self.ready[i].0 <= frame {
                self.free.push(self.ready.swap_remove(i).1);
            } else {
                i += 1;
            }
        }
        let Some(bytes) = got else {
            self.missed += 1;
            self.maybe_disable();
            return None;
        };
        if !role_known || !self.proof.valid(frame) {
            self.ineligible += 1;
            self.free.push(bytes);
            self.maybe_disable();
            return None;
        }
        Some(bytes)
    }
    pub(super) fn recycle(&mut self, bytes: Vec<u8>, used: bool) {
        if used {
            self.used += 1;
        } else {
            self.bad_framing += 1;
        }
        self.free.push(bytes);
        self.maybe_disable();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::meta::tests::Builder;
    fn meta(mode: u8, zoom: f32, crop: [i32; 4]) -> Vec<u8> {
        Builder::new()
            .bytes(STABILIZATION, &[mode])
            .f32s(TAG_CONTROL_ZOOM_RATIO, &[zoom])
            .i32s(TAG_SCALER_CROP_REGION, &crop)
            .finish()
    }
    #[test]
    fn evidence_exact_frame_typed_and_conflict_denied() {
        let mut p = ProofBook::new([0, 0, 4080, 3060], (0.6, 5.0), 1);
        p.observe(3, Some(1), &meta(0, 1., [0, 0, 4080, 3060]));
        assert!(p.valid(3));
        assert!(!p.valid(4));
        p.observe(3, Some(1), &meta(1, 1., [0, 0, 4080, 3060]));
        assert!(!p.valid(3));
        p.observe(4, Some(1), &meta(2, 3., [8, 8, 4000, 3000]));
        assert!(p.valid(4));
        p.observe(5, Some(1), &meta(0, 1., [0, 0, 4081, 3060]));
        assert!(!p.valid(5));
        p.observe(6, Some(1), &meta(0, f32::NAN, [0, 0, 4080, 3060]));
        assert!(!p.valid(6));
        p.observe(7, Some(1), &Builder::new().bytes(STABILIZATION, &[0]).finish());
        assert!(!p.valid(7));
        p.observe(70, Some(1), &meta(0, 2., [0, 0, 4080, 3060]));
        p.observe(6, Some(1), &meta(0, 1., [0, 0, 4080, 3060]));
        assert!(p.valid(70));
        assert!(!p.valid(6));
    }
    #[test]
    fn qualification_waits_for_all_actual_partial_results() {
        let mut p = ProofBook::new([10, 20, 4080, 3060], (0.6, 5.), 2);
        p.observe(1, Some(1), &meta(0, 1., [10, 20, 4080, 3060]));
        assert!(!p.valid(1));
        let irrelevant = Builder::new().bytes(0x10000, &[0]).finish();
        p.observe(1, Some(2), &irrelevant);
        assert!(p.valid(1));
        p.observe(2, Some(1), &meta(0, 1., [10, 20, 4080, 3060]));
        p.observe(2, Some(2), &meta(0, 2., [10, 20, 4080, 3060]));
        assert!(!p.valid(2));
        p.observe(3, None, &meta(0, 1., [10, 20, 4080, 3060]));
        assert!(!p.valid(3));
    }
    #[test]
    fn bounded_owned_buffers_and_late_companions_do_not_replace_primary() {
        let mut s = Staging::new([0, 0, 4080, 3060], Some((0.6, 5.)), 1).unwrap();
        assert!(s.enqueue(1, 0, 1));
        assert!(!s.enqueue(2, 1, 2));
        let job = s.pending.take().unwrap();
        assert_eq!((job.frame, job.index, job.buffer), (1, 0, 1));
        assert!(s.take(1, true).is_none());
        s.finish(job, true); // late: immediately recycled
        assert!(s.enqueue(2, 1, 2));
        let job = s.pending.take().unwrap();
        s.observe(2, Some(1), &meta(0, 1., [0, 0, 4080, 3060]));
        s.finish(job, true);
        let data = s.take(2, true).unwrap();
        assert_eq!(data.len(), PRIVATE_FHD_COMPANION_BYTES);
        s.recycle(data, true);
        assert_eq!(s.free.len(), STAGING_SLOTS);
        assert_eq!((s.used, s.missed, s.busy), (1, 1, 1));
        assert!(s.enqueue(3, 1, 2));
        let job = s.pending.take().unwrap();
        s.finish(job, true);
        assert!(s.take(3, false).is_none());
        assert_eq!(s.free.len(), STAGING_SLOTS);
    }
    #[test]
    fn optional_circuit_breaker_never_discards_unreleased_preview_loan() {
        let mut s = Staging::new([0, 0, 4080, 3060], Some((0.6, 5.)), 1).unwrap();
        s.observe(1, Some(1), &meta(1, 1., [0, 0, 4080, 3060]));
        assert!(!s.enqueue(1, 0, 1)); // provider's known ON EIS => no packing
        assert_eq!(s.skipped, 1);
        assert!(s.enqueue(100, 3, 11));
        for n in 1..=60 {
            assert!(s.take(n, true).is_none());
        }
        assert!(s.disabled);
        assert_eq!(s.attempts, 60);
        assert!(!s.enqueue(101, 4, 12));
        let job = s.pending.take().unwrap(); // still own exact outstanding loan
        assert_eq!((job.frame, job.index, job.buffer), (100, 3, 11));
        assert!(!s.processing_allowed(job.frame)); // worker returns without a lock
        s.finish(job, false);
        assert_eq!(s.free.len(), STAGING_SLOTS);
    }

    #[test]
    fn exact_visible_yuv_packing_padded_planar_and_tight_nv12() {
        let (ys, cs) = plane_spans(WIDTH + 16, WIDTH / 2 + 12, 1).unwrap();
        let y = vec![23; ys];
        let u = vec![67; cs];
        let v = vec![91; cs];
        let mut out = vec![0; PRIVATE_FHD_COMPANION_BYTES];
        assert!(pack_preview(&y, &u, &v, WIDTH + 16, WIDTH / 2 + 12, 1, &mut out));
        assert!(out[..WIDTH * HEIGHT].iter().all(|&x| x == 23));
        assert!(out[WIDTH * HEIGHT..].as_chunks::<2>().0.iter().all(|x| *x == [67, 91]));
        let tight = vec![23; WIDTH * HEIGHT];
        let chroma: Vec<u8> = (0..WIDTH * HEIGHT / 2).map(|i| if i % 2 == 0 { 67 } else { 91 }).collect();
        assert!(pack_preview(&tight, &chroma[..chroma.len() - 1], &chroma[1..], WIDTH, WIDTH, 2, &mut out));
        assert_eq!(&out[WIDTH * HEIGHT..], &chroma);
        assert!(!pack_preview(&tight, &chroma[..5], &chroma[1..], WIDTH, WIDTH, 2, &mut out));
    }
    #[test]
    fn sparse_correlation_rejects_flat_and_reversed_picture() {
        let mut primary = vec![0; PRIVATE_UHD_BYTES];
        let mut preview = vec![0; PRIVATE_FHD_COMPANION_BYTES];
        assert!(!framing_sane(&primary, &preview));
        for y in 0..HEIGHT {
            for x in 0..WIDTH {
                let v = ((x / 17 + y / 23) % 200 + 10) as u8;
                preview[y * WIDTH + x] = v;
                let at = (2 * y) * 2 * WIDTH + 2 * x;
                primary[at..at + 2].fill(v);
                primary[at + 2 * WIDTH..at + 2 * WIDTH + 2].fill(v);
            }
        }
        for p in primary[WIDTH * HEIGHT * 4..].as_chunks_mut::<2>().0 {
            p.copy_from_slice(&[64, 192]);
        }
        for p in preview[WIDTH * HEIGHT..].as_chunks_mut::<2>().0 {
            p.copy_from_slice(&[64, 192]);
        }
        assert!(framing_sane(&primary, &preview));
        for p in preview[WIDTH * HEIGHT..].as_chunks_mut::<2>().0 {
            p.swap(0, 1);
        }
        assert!(!framing_sane(&primary, &preview));
        for p in preview[WIDTH * HEIGHT..].as_chunks_mut::<2>().0 {
            p.swap(0, 1);
        }
        for v in &mut preview[..WIDTH * HEIGHT] {
            *v = 255 - *v;
        }
        assert!(!framing_sane(&primary, &preview));
    }
}
