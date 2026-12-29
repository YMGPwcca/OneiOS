// SPDX-License-Identifier: MIT
//! Keep the S26 Ultra Photo helper requests shared by xnuhost and camctl's opt-in HAL query.
//! These describe a request, not a guarantee of any physical lens, capture rate or JPEG size.

/// Match the 4:3 processed still and preview on the HAL side. A 16:9 preview beside a 4:3
/// processed still can crop or black out the telephoto still. RAW has a separate existing path.
pub fn s26u_preview(raw: bool, width: u32, height: u32) -> (u32, u32) {
    if !raw && (width, height) == (1920, 1080) {
        (1440, 1080)
    } else {
        (width, height)
    }
}

pub fn s26u_preview_fps(raw: bool, role: u32) -> u32 {
    if !raw && role == crate::proto::OC_ROLE_TELE5 {
        60
    } else {
        30
    }
}
