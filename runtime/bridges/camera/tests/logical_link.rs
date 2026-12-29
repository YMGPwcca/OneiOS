// SPDX-License-Identifier: MIT
//! Exercise the real helper/host socket contract without an Android camera.
use onecamera::link::Camera;
use onecamera::msg::{self, Kind, Msg};
use onecamera::pod::Pod;
use onecamera::proto::{OcCamera, FIXED_VIDEO_MAP_V1, OC_ROLE_WIDE};
use std::os::fd::{AsFd, AsRawFd, OwnedFd};
use std::time::Duration;

fn fake_helper(capability: Option<Msg>, list_roles: u8, map_version: u32) -> (Camera, OwnedFd) {
    let (host, helper) = xh_core::fd::socket_pair(libc::SOCK_SEQPACKET | libc::SOCK_CLOEXEC).unwrap();
    let camera = Camera::from_socket(host, 0).unwrap();
    if let Some(cap) = capability {
        msg::send(helper.as_fd(), &cap, &[], None).unwrap();
    }
    let roles: Vec<_> = (1..=6)
        .filter(|&role| list_roles & (1u8 << role) != 0)
        .map(|role| OcCamera { role, ..OcCamera::default() })
        .collect();
    let payload: Vec<u8> = roles.iter().flat_map(|c| c.as_bytes().iter().copied()).collect();
    msg::send(
        helper.as_fd(),
        &Msg { a: roles.len() as u32, c: map_version, ..Msg::new(Kind::Cameras) },
        &payload,
        None,
    )
    .unwrap();
    assert_eq!(camera.list(8, Duration::from_secs(3)).len(), roles.len());
    (camera, helper)
}

#[test]
fn group_start_requires_negotiated_exact_mode_and_uses_distinct_start_flag() {
    let roles = msg::LOGICAL_VIDEO_REAR_ROLES;
    let cap = msg::logical_video_capability(u32::from(roles)).unwrap();
    let (camera, helper) = fake_helper(Some(cap), roles, FIXED_VIDEO_MAP_V1);
    assert_eq!(camera.logical_video_roles(3840, 2160, 30), roles);
    assert_eq!(camera.logical_video_roles(3840, 2160, 60), 0);
    assert_eq!(camera.start_logical_video(3840, 2160, 60), Err(libc::ENOTSUP));
    assert_eq!(camera.start_logical_video(3840, 2160, 30), Ok(()));
    let mut wire = [0u8; std::mem::size_of::<Msg>()];
    let (got, fd) = msg::recv(helper.as_fd(), &mut wire).unwrap();
    assert_eq!(got, wire.len());
    assert!(fd.is_none());
    let message = Msg::read_from(&wire);
    assert_eq!(message.kind, Kind::Start as u32);
    assert_eq!((message.a, message.b, message.c, message.d), (OC_ROLE_WIDE, 3840, 2160, 30));
    assert_eq!(message.status, 0);
    assert_eq!(message.seq, msg::START_FLAG_LOGICAL_VIDEO | msg::START_FLAG_EXACT_VIDEO | msg::START_FLAG_FIXED_FPS);
}

#[test]
fn legacy_or_inconsistent_helper_never_receives_group_start() {
    let roles = msg::LOGICAL_VIDEO_REAR_ROLES;
    let cap = msg::logical_video_capability(u32::from(roles)).unwrap();
    for (advertisement, listed, version) in [
        (None, roles, FIXED_VIDEO_MAP_V1),
        (Some(Msg { status: 0, ..cap }), roles, FIXED_VIDEO_MAP_V1),
        (Some(Msg { c: 60, ..cap }), roles, FIXED_VIDEO_MAP_V1),
        (Some(Msg { d: 0x02, ..cap }), roles, FIXED_VIDEO_MAP_V1),
        (Some(cap), roles & !(1 << 4), FIXED_VIDEO_MAP_V1),
        (Some(cap), roles, 0),
    ] {
        let (camera, helper) = fake_helper(advertisement, listed, version);
        assert_eq!(camera.logical_video_roles(3840, 2160, 30), 0);
        assert_eq!(camera.start_logical_video(3840, 2160, 30), Err(libc::ENOTSUP));
        let mut byte = 0u8;
        // SAFETY: read into a single live byte on our nonblocking socket.
        let result = unsafe { libc::recv(helper.as_raw_fd(), (&mut byte as *mut u8).cast(), 1, libc::MSG_DONTWAIT) };
        assert_eq!(result, -1);
        assert_eq!(std::io::Error::last_os_error().raw_os_error(), Some(libc::EAGAIN));
    }
}

#[test]
fn test_backend_has_no_invented_logical_group() {
    let camera = Camera::helper(env!("CARGO_BIN_EXE_oneios-camera"), Some("test")).unwrap();
    assert!(!camera.list(8, Duration::from_secs(3)).is_empty());
    assert_eq!(camera.logical_video_roles(3840, 2160, 30), 0);
    assert_eq!(camera.start_logical_video(3840, 2160, 30), Err(libc::ENOTSUP));
}
