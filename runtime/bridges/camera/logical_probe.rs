// SPDX-License-Identifier: MIT
//! Explicit diagnostics only. Each row is one NORMAL, unbound YUV session on a calibrated
//! S26 Ultra rear group. Rows are candidates, not device capabilities, and never enter inventory.
use crate::proto::{Role, FIXED_VIDEO_SIZES};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Case {
    pub role: Role,
    pub width: i32,
    pub height: i32,
    pub fps: i32,
}
impl Case {
    pub const LEGACY: Self = Self { role: Role::Tele3, width: 3840, height: 2160, fps: 60 };
    pub fn new(role: Role, width: i32, height: i32, fps: i32) -> Option<Self> {
        let c = Self { role, width, height, fps };
        (matches!(role, Role::Wide | Role::Ultrawide | Role::Tele3 | Role::Tele5)
            && FIXED_VIDEO_SIZES.contains(&(width as u32, height as u32))
            && (matches!(fps, 24 | 30 | 60) || (fps == 120 && matches!(role, Role::Wide | Role::Ultrawide))))
        .then_some(c)
    }
    #[cfg(any(target_os = "android", test))]
    pub fn zoom(self) -> f32 {
        match self.role {
            Role::Wide => 1.,
            Role::Ultrawide => 0.6,
            Role::Tele3 => 3.,
            Role::Tele5 => 5.,
            _ => unreachable!("validated rear probe case"),
        }
    }
}

#[cfg(any(target_os = "android", test))]
pub(crate) fn cases(all_modes: bool) -> impl Iterator<Item = Case> {
    [24, 30, 60, 120]
        .into_iter()
        .flat_map(|fps| {
            FIXED_VIDEO_SIZES.into_iter().flat_map(move |(w, h)| {
                [Role::Wide, Role::Ultrawide, Role::Tele3, Role::Tele5]
                    .into_iter()
                    .filter_map(move |role| Case::new(role, w as i32, h as i32, fps))
            })
        })
        .filter(move |c| all_modes || matches!((c.width, c.height, c.fps), (3840, 2160, 60) | (1920, 1080, 120)))
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn all_roles_except_unsupported_high_rate_combinations() {
        let all: Vec<_> = cases(true).collect();
        let disputed: Vec<_> = cases(false).collect();
        assert_eq!(disputed.len(), 6);
        assert_eq!(disputed.iter().filter(|c| (c.width, c.height, c.fps) == (3840, 2160, 60)).count(), 4);
        assert_eq!(disputed.iter().filter(|c| (c.width, c.height, c.fps) == (1920, 1080, 120)).count(), 2);
        assert_eq!(all.len(), 42);
        assert!(all.contains(&Case::LEGACY));
        assert!(all.iter().enumerate().all(|(i, c)| !all[..i].contains(c)));
        for r in [Role::Front, Role::Tele5, Role::Tele3] {
            assert!(Case::new(r, 1920, 1080, 120).is_none());
        }
        assert!(Case::new(Role::Wide, 1920, 1080, 25).is_none());
        assert!(Case::new(Role::Wide, 1900, 1080, 30).is_none());
        assert_eq!(Case::new(Role::Ultrawide, 1920, 1080, 120).unwrap().zoom(), 0.6);
    }
}
