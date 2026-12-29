// SPDX-License-Identifier: MIT
//! Direct Android camera HAL: explicit dual-output diagnostic only, not guest inventory.
//! The unbound logical rear group is resolved from this provider's calibrated physical edges.
//! The standalone front never borrows one of those edges. No camera app identity or vendor op mode.
use super::*;
use crate::proto::Role;
use private_video::{Allocation, SplitMode, PREVIEW_STREAM, RECORD_STREAM};
use split_tracker::Tracker;
use std::time::Instant;

pub(super) struct Target {
    id: String,
    pub(super) member: Option<String>,
    pub(super) zoom: Option<f32>,
}
pub(super) struct Split {
    tracker: Tracker,
    managed: [bool; 2],
    dataspace: i32,
    pub(super) failed: bool,
}
impl HalBackend {
    /// Standalone explicit probe: no cameraserver takeover, ordinary services or sensor stand-ins.
    pub(crate) fn for_private_video_probe(mut self, role: Role, width: i32, height: i32, fps: i32) -> Option<Self> {
        let mode = SplitMode::new(width, height, fps)?;
        if !property(c"ro.product.model").starts_with("SM-S948")
            || self.ready
            || !matches!(role, Role::Wide | Role::Ultrawide | Role::Tele3 | Role::Tele5 | Role::Front)
        {
            return None;
        }
        self.private_probe = Some((role, mode));
        self.probe_only = true;
        self.fixed_video = true;
        Some(self)
    }
    /// A capture sample is not a successful diagnostic until both workers and the HAL have closed.
    /// Kept separate from Backend::stop() so legacy production stop keeps its existing semantics.
    pub(crate) fn stop_private_video_probe(&mut self) -> Result<(), String> {
        if self.private_probe.is_none() {
            return Err("not a PRIVATE diagnostic".into());
        }
        self.stop();
        self.private_stop.unwrap_or(Err("PRIVATE capture did not reach audited stop")).map_err(String::from)
    }
    /// Meaningful as observed identity only after verify_private_video succeeds for the returned frames.
    pub(crate) fn private_video_member(&self) -> Option<&str> {
        self.private_target.as_ref()?.member.as_deref()
    }
    pub(crate) fn private_video_target(&mut self, cameras: &[CamInfo]) -> Option<CamInfo> {
        let (role, mode) = self.private_probe?;
        self.private_target = None;
        let mut list = cameras.to_vec();
        crate::meta::assign_roles(&mut list);
        let (camera, member, zoom) = if role == Role::Front {
            let front = list.iter().find(|c| {
                c.role == Role::Front && c.natural_role() == Role::Front && c.parent.is_empty() && mode.advertised(c)
            })?;
            let member = match probe::route(front, false, &self.probe_members)? {
                probe::Route::Direct => None,
                probe::Route::Logical(id) => Some(id),
                probe::Route::Bound => return None,
            };
            (front.clone(), member, None)
        } else {
            let wide = list.iter().find(|c| c.role == Role::Wide)?;
            let (parent, members) = self.logical_groups.candidate_where(wide, |parent| mode.advertised(parent))?;
            let member = members.iter().find(|(_, r)| *r == role)?.0.clone();
            let zoom = match role {
                Role::Ultrawide => 0.6,
                Role::Wide => 1.,
                Role::Tele3 => 3.,
                Role::Tele5 => 5.,
                _ => return None,
            };
            (parent, Some(member), Some(zoom))
        };
        cam_log!("hal: PRIVATE probe role={role:?} opened_device={:?} expected_active_physical={member:?} zoom_request={zoom:?}",camera.id);
        self.private_target = Some(Target { id: camera.id.clone(), member, zoom });
        Some(camera)
    }
    pub(super) fn valid_private_start(&self, camera: &CamInfo, w: i32, h: i32, fps: [i32; 2]) -> bool {
        self.private_probe.is_some_and(|(_, mode)| mode.record_size() == (w, h) && fps == [mode.fps(); 2])
            && self.private_target.as_ref().is_some_and(|t| t.id == camera.id)
            && camera.parent.is_empty()
            && self.probe_only
            && self.fixed_video
            && self.pending_group.is_none()
            && self.logical_probe_case.is_none()
            && self.still_wanted.is_none()
            && !self.raw_wanted
    }
    pub(super) fn configure_private(
        &mut self,
        session: *mut AIBinder,
        device: *mut AIBinder,
        camera: &CamInfo,
        session_version: i32,
    ) -> Result<(), OpenErr> {
        let mode = self.private_probe.ok_or_else(|| OpenErr::step("PRIVATE mode missing"))?.1;
        let version = call(device, METHOD_INTERFACE_VERSION, "PRIVATE device version", |_| {})
            .and_then(|r| AParcelRef(r.0 .0).read_i32())
            .unwrap_or(0);
        if version < 3 {
            return Err(OpenErr::step("PRIVATE requires settings-aware query"));
        }
        self.stream_config_counter =
            self.stream_config_counter.checked_add(1).ok_or_else(|| OpenErr::step("configuration counter overflow"))?;
        let cfg = mode
            .config(camera, &stream().base_settings, self.stream_config_counter, private_video::GPU_SAMPLED_IMAGE)
            .map_err(OpenErr::step)?;
        let supported = call(
            device,
            DEVICE_STREAM_COMBINATION_WITH_SETTINGS,
            "PRIVATE isStreamCombinationWithSettingsSupported",
            |p| cfg.write(p),
        )
        .and_then(|r| AParcelRef(r.0 .0).read_bool());
        if supported != Some(true) {
            return Err(OpenErr::step("PRIVATE exact split combination not accepted"));
        }
        let v2 = self.session_configurable.iter().any(|id| id == &camera.id);
        if v2 && session_version < 3 {
            return Err(OpenErr::step("PRIVATE HAL declares SESSION_CONFIGURABLE without configureStreamsV2"));
        }
        let method = if v2 { SESSION_CONFIGURE_STREAMS_V2 } else { SESSION_CONFIGURE_STREAMS };
        let reply = call(session, method, "PRIVATE configureStreams", |p| cfg.write(p))
            .ok_or_else(|| OpenErr::step("PRIVATE configureStreams"))?;
        self.streams_configured = true; // even if the reply fails validation, flush & close this configured session
        let ret = private_video::read_reply(&mut AParcelRef(reply.0 .0), v2)
            .ok_or_else(|| OpenErr::step("malformed PRIVATE configure reply"))?;
        let [preview, record] =
            cfg.allocations(&ret).ok_or_else(|| OpenErr::step("unsupported PRIVATE allocation/usage"))?;
        let managed = [
            resolve_hal_buffers(ret.preview.hal_buffers, camera.hal_buffers),
            resolve_hal_buffers(ret.record.hal_buffers, camera.hal_buffers),
        ];
        let tracker = Tracker::new(preview.pool_len, record.pool_len, mode.fps())
            .ok_or_else(|| OpenErr::step("PRIVATE buffer pool limits"))?;
        alloc_pool(preview, record)?;
        let mut st = stream();
        st.split = Some(Split { tracker, managed, dataspace: ret.record_dataspace, failed: false });
        cam_log!("hal: PRIVATE config device={:?} size={:?} fps={} preview(id=0 format={:#x} usage={:#x} ds={:#x} buffers={}) record(id=2 format={:#x} usage={:#x} ds={:#x} buffers={}) managed={managed:?} exact_query=true unbound=true",camera.id,mode.record_size(),mode.fps(),preview.format,preview.usage,ret.preview_dataspace,preview.pool_len,record.format,record.usage,ret.record_dataspace,record.pool_len);
        Ok(())
    }
    /// Reject both accidental lens substitution and successful capture of pixels from only one lane.
    pub(crate) fn verify_private_video(stamps: &[u64], deadline: Instant) -> Result<(u64, u64), String> {
        Self::verify_probe(stamps, deadline)?;
        let until = deadline.min(Instant::now() + Duration::from_millis(150));
        let mut st = stream();
        loop {
            let split = st.split.as_ref().filter(|s| st.running && !s.failed).ok_or("PRIVATE session failed")?;
            match split.tracker.evidence(stamps)? {
                Some(counts) => return Ok(counts),
                None if Instant::now() < until => {
                    st = WAKE
                        .wait_timeout(st, until.saturating_duration_since(Instant::now()))
                        .unwrap_or_else(PoisonError::into_inner)
                        .0
                }
                None => return Err("missing PRIVATE readback or preview for the same sample window".into()),
            }
        }
    }
}

/// No fallback allocation and no CPU-read usage injected into opaque recording buffers.
fn alloc_pool(preview: Allocation, record: Allocation) -> Result<(), OpenErr> {
    struct Pool(Vec<Buffer>);
    impl Drop for Pool {
        fn drop(&mut self) {
            for b in self.0.drain(..) {
                // SAFETY: unsent allocations owned only by this scope.
                unsafe {
                    AHardwareBuffer_release(b.buffer);
                }
            }
        }
    }
    let mut pool = Pool(Vec::with_capacity(preview.pool_len + record.pool_len));
    for (spec, id) in [(preview, PREVIEW_STREAM), (record, RECORD_STREAM)] {
        let desc = HardwareBufferDesc {
            width: spec.width,
            height: spec.height,
            layers: 1,
            format: spec.format,
            usage: spec.usage,
            stride: 0,
            rfu0: 0,
            rfu1: 0,
        };
        for _ in 0..spec.pool_len {
            let mut buffer = null_mut();
            // SAFETY: initialized input and valid output, ownership transfers to Pool immediately.
            if unsafe { AHardwareBuffer_allocate(&desc, &mut buffer) } != 0 || buffer.is_null() {
                return Err(OpenErr::step("PRIVATE exact gralloc allocation"));
            }
            pool.0.push(Buffer { buffer, state: BufferState { stream: id, ..Default::default() } });
            let mut actual = std::mem::MaybeUninit::<HardwareBufferDesc>::uninit();
            // SAFETY: live buffer, describes all fields.
            let actual = unsafe {
                AHardwareBuffer_describe(buffer, actual.as_mut_ptr());
                actual.assume_init()
            };
            if actual.width != spec.width
                || actual.height != spec.height
                || actual.layers != 1
                || actual.format != spec.format
                || actual.usage & spec.usage != spec.usage
                || actual.usage & (1 << 14) != 0
                || (id == RECORD_STREAM && actual.usage & 0xff != 0)
                || handle_of(buffer).is_none()
            {
                return Err(OpenErr::step("PRIVATE gralloc contract mismatch"));
            }
        }
    }
    stream().buffers = std::mem::take(&mut pool.0);
    Ok(())
}

pub(super) fn fail(mut st: MutexGuard<'_, Stream>, why: &'static str, err: i32) {
    if st.split.as_ref().is_none_or(|s| s.failed) {
        return;
    }
    st.split.as_mut().unwrap().failed = true;
    st.submitting = false;
    WAKE.notify_all();
    cam_log!("hal: PRIVATE probe aborted: {why} ({err}); slots held until flush/close");
    stream_error(st, err.saturating_abs().max(1));
}

/// The HAL may request buffers itself on one, both, or neither stream. Apply the same bounded ownership
/// ledger used by application-supplied buffers. Never loan a CPU/GPU-owned slot.
pub(super) fn allow_loan(st: &Stream, req: &[(i32, i32)]) -> bool {
    let Some(s) = st.split.as_ref() else { return true };
    !s.failed
        && !req.is_empty()
        && req.iter().all(|&(stream, n)| {
            n > 0
                && match stream {
                    PREVIEW_STREAM => s.managed[0],
                    RECORD_STREAM => s.managed[1],
                    _ => false,
                }
        })
}
/// Validate before serializing any buffer handle: an inconsistent ledger must not return
/// a successful binder transaction containing a handle currently sampled by GL.
pub(super) fn valid_pool(st: &Stream, handles: &[Option<NativeHandle>]) -> bool {
    let Some(s) = st.split.as_ref() else {
        return true;
    };
    st.buffers.len() == handles.len()
        && st
            .buffers
            .iter()
            .zip(handles)
            .enumerate()
            .all(|(i, (b, h))| s.tracker.idle(i) != b.state.held && (b.state.sent || h.is_some()))
}
pub(super) fn managed_loans(st: &mut Stream, new: &[BufferState]) -> bool {
    let Some(s) = st.split.as_mut() else { return true };
    st.buffers
        .iter()
        .zip(new)
        .enumerate()
        .all(|(i, (old, new))| old.state.held || !new.held || s.tracker.loan(i, new.stream, None))
}

/// CPU consumer is ONLY the negotiated flexible YUV preview stream; private AHBs can never reach this call.
fn sample_preview(buffer: *mut AHardwareBuffer) -> bool {
    let mut planes = std::mem::MaybeUninit::<HardwareBufferPlanes>::zeroed();
    // SAFETY: release fence signalled; tracker grants exclusive CPU read until successful unlock.
    if unsafe {
        AHardwareBuffer_lockPlanes(
            buffer,
            AHARDWAREBUFFER_USAGE_CPU_READ_OFTEN,
            -1,
            std::ptr::null(),
            planes.as_mut_ptr(),
        )
    } != 0
    {
        return false;
    }
    // SAFETY: lock populated three planes or the plane count test rejects them.
    let planes = unsafe { planes.assume_init() };
    let ok = planes.count == 3
        && planes.planes[..3].iter().all(|p| !p.data.is_null() && p.row_stride > 0 && p.pixel_stride > 0);
    if ok {
        for p in &planes.planes[..3] {
            // SAFETY: each returned nonempty YUV plane at this nonzero geometry contains at least its first sample.
            std::hint::black_box(unsafe { *p.data });
        }
    }
    // SAFETY: synchronous unlock (NULL = no fence returned to caller); only this CPU holds the lock.
    let unlocked = unsafe { AHardwareBuffer_unlock(buffer, null_mut()) } == 0;
    ok && unlocked
}

pub(super) fn returned(mut st: MutexGuard<'static, Stream>, r: Returned) {
    if !st.running || st.split.as_ref().is_none_or(|s| s.failed) {
        return;
    }
    let Some(i) = usize::try_from(r.id).ok().and_then(|n| n.checked_sub(1)).filter(|&n| n < st.buffers.len()) else {
        return fail(st, "invalid buffer ID", libc::EPROTO);
    };
    if !r.fence_ready || !st.buffers[i].state.held || st.buffers[i].state.stream != r.stream {
        return fail(st, "unsignalled release fence or invalid stream lease", libc::EPROTO);
    }
    if !r.result {
        if !st.split.as_mut().unwrap().tracker.unused(i, r.stream) {
            return fail(st, "invalid unused buffer return", libc::EPROTO);
        }
        st.buffers[i].state.held = false;
        WAKE.notify_all();
        return;
    }
    if !r.picture || !st.split.as_mut().unwrap().tracker.returned(r.frame, r.stream, i) {
        return fail(st, "failed, duplicate or unissued output", libc::EPROTO);
    }
    let buffer = st.buffers[i].buffer;
    if r.stream == PREVIEW_STREAM {
        st.copying += 1;
        drop(st);
        let ok = sample_preview(buffer);
        st = stream();
        st.copying -= 1;
        WAKE.notify_all();
        if !ok || !st.split.as_mut().is_some_and(|s| s.tracker.read(r.frame, r.stream, i, 0)) {
            return fail(st, "independent YUV preview read failed", libc::EIO);
        }
        st.buffers[i].state.held = false;
    } else {
        let job = CopyJob {
            frame: r.frame,
            buffer: buffer as usize,
            index: i,
            width: st.width,
            height: st.height,
            sink: st.sink.clone(),
            time: 0,
            still: None,
            feedback: 0,
            raw: None,
        };
        if st.video_join.submit(r.frame, job, Instant::now()).is_err() {
            return fail(st, "bounded PRIVATE PTS queue full", libc::ENOBUFS);
        }
    }
    WAKE.notify_all();
}

pub(super) fn publish() {
    let (w, h, ds) = {
        let st = stream();
        (st.width, st.height, st.split.as_ref().unwrap().dataspace)
    };
    // Only this dedicated worker creates, uses and drops the EGL context.
    let mut reader = match private_gpu::PrivateReader::new(w as u32, h as u32, ds) {
        Ok(reader) => reader,
        Err(err) => return fail(stream(), "unable to create PRIVATE GPU reader for negotiated dataspace", err),
    };
    // One bounded CPU staging buffer, never a map of the PRIVATE camera buffer.
    let len = w * h * 3 / 2;
    let mut bytes = Vec::new();
    if bytes.try_reserve_exact(len).is_err() {
        return fail(stream(), "PRIVATE readback scratch allocation failed", libc::ENOMEM);
    }
    bytes.resize(len, 0u8);
    let mut st = stream();
    while st.running && st.split.as_ref().is_some_and(|s| !s.failed) {
        match st.video_join.poll_with_evidence(Instant::now(), |_| true) {
            shutter_join::Poll::Ready(job, stamp) => {
                st.copying += 1;
                drop(st);
                // SAFETY: returned, ready fence signalled and tracker holds the AHB until GPU readback
                // finishes. No CPU lock/map of PRIVATE. On GPU error don't recycle anything.
                let ok = unsafe { reader.read_nv12(job.buffer as *mut AHardwareBuffer, &mut bytes) };
                st = stream();
                st.copying -= 1;
                WAKE.notify_all();
                if let Err(err) = ok {
                    return fail(st, "failed to import/read negotiated PRIVATE AHB", err);
                }
                if !st.running {
                    return;
                }
                if !st
                    .split
                    .as_mut()
                    .is_some_and(|s| !s.failed && s.tracker.read(job.frame, RECORD_STREAM, job.index, stamp))
                {
                    return fail(st, "record returned without its matching lease or PTS", libc::EPROTO);
                }
                st.buffers[job.index].state.held = false;
                WAKE.notify_all();
                drop(st);
                if let Some(sink) = job.sink {
                    let (y, uv) = bytes.split_at(w * h);
                    let img = Yuv {
                        y,
                        cb: &uv[..uv.len() - 1],
                        cr: &uv[1..],
                        y_stride: w,
                        c_stride: w,
                        c_step: 2,
                        width: w,
                        height: h,
                    };
                    sink.frame(&img, stamp);
                }
                st = stream();
            }
            shutter_join::Poll::Expired(_) => {
                return fail(st, "PRIVATE result missing matching sensor SHUTTER", libc::ETIMEDOUT)
            }
            shutter_join::Poll::Wait(Some(t)) => {
                st = WAKE.wait_timeout(st, t).unwrap_or_else(PoisonError::into_inner).0
            }
            shutter_join::Poll::Wait(None) => st = WAKE.wait(st).unwrap_or_else(PoisonError::into_inner),
        }
    }
}
struct Loan {
    idx: usize,
    handle: Option<NativeHandle>,
}
fn request(loan: &Option<Loan>) -> RequestBuffer<'_> {
    match loan {
        None => RequestBuffer::HalAsks,
        Some(l) => RequestBuffer::Ours { id: l.idx as i64 + 1, handle: l.handle.as_ref() },
    }
}
pub(super) fn submit_split() {
    let mut st = stream();
    while st.submitting {
        let frame = st.next_frame;
        let s = st.split.as_ref().unwrap();
        if s.failed {
            return;
        }
        let preview = s.tracker.wants_preview(frame);
        let managed = s.managed;
        let streams = [PREVIEW_STREAM, RECORD_STREAM];
        let wanted = [preview, true];
        let pos = streams.map(|stream| st.buffers.iter().position(|b| b.state.stream == stream && !b.state.held));
        if !s.tracker.room(frame) || (0..2).any(|i| wanted[i] && !managed[i] && pos[i].is_none()) {
            // Diagnostic caller has an independent process wall deadline including firmware hangs.
            st = WAKE.wait(st).unwrap_or_else(PoisonError::into_inner);
            continue;
        }
        let Some(next) = frame.checked_add(1) else { return fail(st, "request sequence exhausted", libc::EOVERFLOW) };
        let mut loans = [None, None];
        if !st.split.as_mut().unwrap().tracker.issue(frame) {
            return fail(st, "invalid issued frame", libc::EPROTO);
        }
        for i in 0..2 {
            if !wanted[i] || managed[i] {
                continue;
            }
            let idx = pos[i].unwrap();
            let handle = if st.buffers[idx].state.sent {
                None
            } else {
                let Some(handle) = handle_of(st.buffers[idx].buffer) else {
                    return fail(st, "missing gralloc handle", libc::EIO);
                };
                Some(handle)
            };
            if !st.split.as_mut().unwrap().tracker.loan(idx, streams[i], Some(frame)) {
                return fail(st, "double-issued buffer", libc::EPROTO);
            }
            st.buffers[idx].state.held = true;
            st.buffers[idx].state.sent = true; // reply may race callbacks; abort entire session if submission is ambiguous
            loans[i] = Some(Loan { idx, handle });
        }
        st.next_frame = next;
        let settings = std::mem::take(&mut st.settings);
        let session = st.session;
        drop(st);
        let reply = call(session, SESSION_PROCESS_REQUEST, "PRIVATE capture request", |p| {
            private_video::write_request(p, frame, &settings, preview.then(|| request(&loans[0])), request(&loans[1]))
        });
        st = stream();
        if !reply.is_some_and(|r| accepted_single_request(&mut AParcelRef(r.0 .0))) {
            return fail(st, "HAL did not accept exactly one PRIVATE request", libc::EIO);
        }
    }
}
