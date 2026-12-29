// SPDX-License-Identifier: MIT
//! Query-only: the Photo preview and the dedicated still are two simultaneous CPU-readable
//! outputs. Separate rows for a preview and still (or a successful video start) prove nothing
//! about the pair. A positive HAL answer is not an actual still or a frame-bound physical ID.
use super::{raw::RAW16, write_configuration_with_still_format, Parcel, StreamConfigSpec, FORMAT_YCBCR_420_888};
use crate::meta::{CamInfo, CAM_STILL_MAX_HEIGHT, CAM_STILL_MAX_WIDTH};
use crate::proto::{Role, OC_MAX_HEIGHT, OC_MAX_WIDTH};

pub(super) const ROLES: [Role; 4] = [Role::Wide, Role::Ultrawide, Role::Tele3, Role::Tele5];

#[derive(Copy, Clone, Debug, Eq, PartialEq, Hash)]
pub(super) struct Pair {
    pub preview: (i32, i32),
    pub still: (i32, i32),
    pub fps: (i32, i32),
    pub format: i32,
}

impl Pair {
    /// Mirror the existing Photo request, NOT the common guest JPEG dimensions. For example a
    /// legacy Tele3 route can supply 3648x2736 natively; don't round that to the guest's 4000x3000.
    pub fn for_route(legacy: &CamInfo, raw: bool) -> Option<Self> {
        let (w, h) = crate::photo::s26u_preview(raw, 1920, 1080);
        let preview = legacy.pick_size_within(w as i32, h as i32, OC_MAX_WIDTH as i32, OC_MAX_HEIGHT as i32)?;
        let still = legacy.pick_still_size(CAM_STILL_MAX_WIDTH as i32, CAM_STILL_MAX_HEIGHT as i32)?;
        let fps = legacy.pick_fps(crate::photo::s26u_preview_fps(raw, legacy.role as u32) as i32)?;
        if fps.0 <= 0 || fps.0 > fps.1 {
            return None;
        }
        Some(Self { preview, still, fps, format: if raw { RAW16 } else { FORMAT_YCBCR_420_888 } })
    }

    pub fn advertised(self, p: &CamInfo) -> Result<(), &'static str> {
        let (w, h) = self.preview;
        let (sw, sh) = self.still;
        if !p.modes.outputs.contains(&(FORMAT_YCBCR_420_888, w, h)) {
            return Err("parent_preview_not_advertised");
        }
        if !p.modes.outputs.contains(&(self.format, sw, sh)) {
            return Err("parent_still_not_advertised");
        }
        if !p.fps.contains(&self.fps) {
            return Err("parent_ae_range_not_advertised");
        }
        Ok(())
    }

    pub fn write(self, p: &mut impl Parcel, dataspace: i32, session_params: &[u8]) {
        write_configuration_with_still_format(
            p,
            &StreamConfigSpec {
                width: self.preview.0,
                height: self.preview.1,
                physical_camera_id: "",
                dataspace,
                session_params,
                stream_config_counter: 0,
                still: Some(self.still),
            },
            self.format,
        );
    }
}

#[derive(Debug, PartialEq, Eq)]
pub(super) enum Outcome {
    Yes(i32),
    No,
    Unknown,
}

/// Try only the producer's normal dataspaces. A binder failure, absent bool or unknown method is
/// never treated as true; absent further positive evidence it is not a negative capability either.
pub(super) fn query_spaces(mut query: impl FnMut(i32) -> Result<bool, ()>) -> Outcome {
    let mut unavailable = false;
    for ds in [super::DATASPACE_JFIF, super::DATASPACE_UNKNOWN] {
        match query(ds) {
            Ok(true) => return Outcome::Yes(ds),
            Ok(false) => (),
            Err(()) => unavailable = true,
        }
    }
    if unavailable {
        Outcome::Unknown
    } else {
        Outcome::No
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matrix_covers_every_rear_lens_but_not_front() {
        let mask = ROLES.iter().fold(0u32, |bits, role| bits | (1u32 << (*role as u32)));
        let rear = [Role::Wide, Role::Ultrawide, Role::Tele3, Role::Tele5];
        assert!(rear.iter().all(|role| mask & (1 << (*role as u32)) != 0));
        assert_eq!(mask.count_ones(), 4);
        assert_eq!(mask & (1 << (Role::Front as u32)), 0);
    }

    #[test]
    fn logical_photo_uses_native_tele3_still_not_guest_jpeg_dimensions() {
        let c = CamInfo {
            role: Role::Tele3,
            sizes: vec![(1440, 1080), (1920, 1080), (3648, 2736)],
            fps: vec![(30, 30), (60, 60)],
            ..CamInfo::default()
        };
        let y = Pair::for_route(&c, false).unwrap();
        let r = Pair::for_route(&c, true).unwrap();
        assert_eq!((y.preview, y.still, y.fps, y.format), ((1440, 1080), (3648, 2736), (30, 30), FORMAT_YCBCR_420_888));
        assert_eq!((r.preview, r.still, r.fps, r.format), ((1920, 1080), (3648, 2736), (30, 30), RAW16));
        let c = CamInfo { role: Role::Tele5, ..c };
        assert_eq!(Pair::for_route(&c, false).unwrap().fps, (60, 60));
        assert_eq!(Pair::for_route(&c, true).unwrap().fps, (30, 30));
    }

    #[test]
    fn explicit_yes_required_provider_error_is_neither_yes_nor_no() {
        assert_eq!(query_spaces(|_| Err(())), Outcome::Unknown);
        assert_eq!(query_spaces(|_| Ok(false)), Outcome::No);
        assert_eq!(
            query_spaces(|ds| if ds == super::super::DATASPACE_JFIF { Err(()) } else { Ok(false) }),
            Outcome::Unknown
        );
        assert_eq!(
            query_spaces(|ds| Ok(ds == super::super::DATASPACE_UNKNOWN)),
            Outcome::Yes(super::super::DATASPACE_UNKNOWN)
        );
    }

    #[test]
    fn dual_output_wire_uses_the_same_unbound_parent_and_requested_still_format() {
        use crate::backend_hal::{
            get_begin, get_metadata, only_fps_session_params, tests::Fake, DATASPACE_JFIF, STILL_STREAM,
        };
        use crate::meta::{find, tests::Builder, CAM_TAG_AE_TARGET_FPS_RANGE};
        let mut metadata = Builder::new();
        metadata.i32s(CAM_TAG_AE_TARGET_FPS_RANGE, &[15, 30]).bytes(0x1000, &[1]);
        let params = only_fps_session_params(&metadata.finish(), [30, 30]).unwrap();
        assert!(find(&params, 0x1000).is_err());
        for f in [RAW16, FORMAT_YCBCR_420_888] {
            let p = Pair { preview: (1440, 1080), still: (3648, 2736), fps: (30, 30), format: f };
            let mut wire = Fake::default();
            p.write(&mut wire, DATASPACE_JFIF, &params);
            let r = wire.rewind();
            let _ = get_begin(r).unwrap();
            assert_eq!(r.read_i32(), Some(2));
            for (id, w, h, fmt, ds) in [
                (0, 1440, 1080, FORMAT_YCBCR_420_888, DATASPACE_JFIF),
                (STILL_STREAM, 3648, 2736, f, if f == RAW16 { 1 } else { DATASPACE_JFIF }),
            ] {
                let end = get_begin(r).unwrap();
                assert_eq!((r.read_i32(), r.read_i32()), (Some(id), Some(0)));
                assert_eq!((r.read_i32(), r.read_i32(), r.read_i32()), (Some(w), Some(h), Some(fmt)));
                assert_eq!(r.read_i64(), Some(super::super::USAGE_CPU_READ_OFTEN));
                assert_eq!((r.read_i32(), r.read_i32()), (Some(ds), Some(0)));
                assert_eq!(r.read_nullable_string(), Some(Some(String::new())));
                assert!(r.set_position(end));
            }
            assert_eq!(r.read_i32(), Some(0));
            let metadata = get_metadata(r).unwrap();
            let fps = find(&metadata, CAM_TAG_AE_TARGET_FPS_RANGE).unwrap();
            assert_eq!((fps.i32_at(0), fps.i32_at(1)), (30, 30));
        }
    }

    #[test]
    fn no_preview_only_substitution_and_raw_not_inferred_from_yuv() {
        let mut p = CamInfo { fps: vec![(30, 30)], ..CamInfo::default() };
        let pair = Pair { preview: (1440, 1080), still: (3648, 2736), fps: (30, 30), format: FORMAT_YCBCR_420_888 };
        p.modes.outputs =
            vec![(FORMAT_YCBCR_420_888, 1440, 1080), (FORMAT_YCBCR_420_888, 4000, 3000), (RAW16, 4000, 3000)];
        assert_eq!(pair.advertised(&p), Err("parent_still_not_advertised"));
        p.modes.outputs.push((FORMAT_YCBCR_420_888, 3648, 2736));
        assert!(pair.advertised(&p).is_ok());
        assert_eq!((Pair { format: RAW16, ..pair }).advertised(&p), Err("parent_still_not_advertised"));
        assert_eq!((Pair { fps: (60, 60), ..pair }).advertised(&p), Err("parent_ae_range_not_advertised"));
    }
}
