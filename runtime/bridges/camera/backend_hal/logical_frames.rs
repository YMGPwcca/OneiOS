// SPDX-License-Identifier: MIT
//! Per-frame evidence for unbound logical capture. Neither the last observed member nor a
//! physical child's metadata identifies which sensor supplied a *different* logical frame.
use crate::meta::{find, MetaError, CAM_META_BYTE};
use crate::proto::Role;

const SLOTS: usize = 64;

#[derive(Clone, Copy)]
enum Evidence {
    Seen(Role),
    Invalid,
}

pub(super) struct FrameRoles {
    members: Vec<(String, Role)>,
    records: [Option<(u32, Evidence)>; SLOTS],
}

impl FrameRoles {
    pub(super) fn new(members: Vec<(String, Role)>) -> Self {
        Self { members, records: [None; SLOTS] }
    }

    pub(super) fn observe(&mut self, number: u32, physical: Option<&str>, metadata: &[u8]) {
        if physical.is_some() {
            return;
        }
        let role = match find(metadata, super::TAG_LOGICAL_MULTI_CAMERA_ACTIVE_PHYSICAL_ID) {
            Err(MetaError::NotFound) => return, // A different partial result can carry the ID.
            Ok(e) if e.ty == CAM_META_BYTE && (2..=128).contains(&e.count) => {
                std::ffi::CStr::from_bytes_with_nul(e.data)
                    .ok()
                    .and_then(|c| c.to_str().ok())
                    .and_then(|id| self.members.iter().find(|(member, _)| member == id))
                    .map(|(_, role)| *role)
            }
            _ => None,
        };
        let slot = &mut self.records[number as usize % SLOTS];
        match *slot {
            // The shorter live window must not be displaced by an old, very late partial.
            Some((f, _)) if f != number && number.wrapping_sub(f) > i32::MAX as u32 => return,
            Some((f, Evidence::Seen(old))) if f == number && Some(old) == role => return,
            Some((f, _)) if f == number => *slot = Some((number, Evidence::Invalid)),
            _ => *slot = Some((number, role.map_or(Evidence::Invalid, Evidence::Seen))),
        }
    }

    pub(super) fn reported(&self, number: u32) -> bool {
        self.records[number as usize % SLOTS].is_some_and(|(f, _)| f == number)
    }
    pub(super) fn role(&self, number: u32) -> Option<Role> {
        match self.records[number as usize % SLOTS] {
            Some((f, Evidence::Seen(role))) if f == number => Some(role),
            _ => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::backend_hal::TAG_LOGICAL_MULTI_CAMERA_ACTIVE_PHYSICAL_ID as ID;
    use crate::meta::tests::Builder;

    #[test]
    fn actual_member_is_frame_and_parent_scoped_not_the_requested_lens() {
        let mut f = FrameRoles::new(vec![("optic-wide".into(), Role::Wide), ("optic-tele".into(), Role::Tele3)]);
        let id = |s: &[u8]| Builder::new().bytes(ID, s).finish();
        f.observe(3, Some("optic-tele"), &id(b"optic-tele\0"));
        f.observe(3, None, &Builder::new().bytes(ID - 1, b"optic-tele\0").finish()); // SYNC_TYPE != ID
        assert!(!f.reported(3));
        f.observe(4, None, &id(b"optic-tele\0"));
        f.observe(3, None, &id(b"optic-wide\0"));
        assert_eq!(f.role(3), Some(Role::Wide));
        assert_eq!(f.role(4), Some(Role::Tele3));
        f.observe(4, None, &id(b"optic-wide\0")); // conflicting partial
        assert!(f.reported(4));
        assert_eq!(f.role(4), None);
        f.observe(4, None, &id(b"optic-tele\0"));
        assert_eq!(f.role(4), None);
        assert_eq!(f.role(5), None);
        for invalid in [b"optic-wide".as_slice(), b"alien\0", b"x\0y\0"] {
            f.observe(5, None, &id(invalid));
            assert!(f.reported(5));
            assert_eq!(f.role(5), None);
        }
        f.observe(3 + SLOTS as u32, None, &id(b"optic-tele\0"));
        f.observe(3, None, &id(b"optic-wide\0"));
        assert_eq!(f.role(3 + SLOTS as u32), Some(Role::Tele3));
        assert_eq!(f.role(3), None);
    }
}
