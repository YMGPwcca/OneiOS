// SPDX-License-Identifier: MIT
// Real guest startup bytes -> xnuhost stream_peer -> helper protocol + memfd.
// Only the camera driver is a fixture. No filesystem socket/Android SDK needed.
mod logical_integration {
    use super::*;
    use onecamera::{
        msg::{self, Kind, Msg},
        pod::Pod,
        proto::{self, FIXED_VIDEO_MAP_V1, OC_FMT_NV12, OC_FRAME_MAGIC},
        ring::{RingWriter, CAM_RING_VERSION},
    };
    use std::{
        io::{Read, Write},
        os::unix::net::UnixStream,
        path::{Path, PathBuf},
        process::Command,
    };

    const W: u32 = 3840;
    const H: u32 = 2160;
    const PIXELS: usize = (W * H * 3 / 2) as usize;
    struct Guest(PathBuf);
    impl Guest {
        fn compile() -> Self {
            let dir = std::env::temp_dir().join(format!("oneios-logical-wire-{}", std::process::id()));
            // Exclusive creation: do not follow an existing path supplied by another process.
            std::fs::create_dir(&dir).unwrap();
            let guest = Self(dir);
            assert!(Command::new("cc")
                .args(["-std=c11", "-O1"])
                .arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/camera_logical_guest_wire.c"))
                .arg("-lm")
                .arg("-o")
                .arg(guest.0.join("guest"))
                .status()
                .unwrap()
                .success());
            guest
        }
        fn bytes(&self, args: &[&str]) -> Vec<u8> {
            let output = Command::new(self.0.join("guest")).args(args).output().unwrap();
            assert!(output.status.success());
            output.stdout
        }
    }
    impl Drop for Guest {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(self.0.join("guest"));
            let _ = std::fs::remove_dir(&self.0);
        }
    }

    struct Session {
        peer: UnixStream,
        helper: OwnedFd,
        server: JoinHandle<()>,
        ring: RingWriter,
        seq: u64,
        fps: u32,
    }
    impl Session {
        fn open(guest: &Guest, advertise: bool, offer: bool, fps: u32, queued_lens_zoom: bool) -> Self {
            let (host, helper) = xh_core::fd::socket_pair(libc::SOCK_SEQPACKET | libc::SOCK_CLOEXEC).unwrap();
            let host = Mutex::new(Some(host));
            let (mut peer, server) = paired_stream_for_model(
                Box::new(move || Camera::from_socket(host.lock().unwrap().take()?, 0)),
                Some("SM-S948B"),
            );
            let ring = RingWriter::create(2, PIXELS as u32).unwrap();
            let send = |m: Msg, payload: &[u8], fd| msg::send(helper.as_fd(), &m, payload, fd).unwrap();
            send(Msg { a: CAM_RING_VERSION, ..Msg::new(Kind::Hello) }, &[], Some(ring.fd()));
            let mask = msg::LOGICAL_VIDEO_REAR_ROLES;
            if advertise {
                send(msg::logical_video_capability(u32::from(mask)).unwrap(), &[], None);
            }
            let mut fixed = 0;
            let list: Vec<_> = [OC_ROLE_WIDE, OC_ROLE_ULTRAWIDE, OC_ROLE_TELE3, OC_ROLE_TELE5]
                .into_iter()
                .map(|role| {
                    fixed |= proto::fixed_video_mode_bit(role, W, H, fps).unwrap();
                    OcCamera {
                        role,
                        facing: OC_FACING_BACK as u32,
                        orientation: 90,
                        max_width: W,
                        max_height: H,
                        max_fps: 60,
                        ..OcCamera::default()
                    }
                })
                .collect();
            let payload: Vec<_> = list.iter().flat_map(|c| c.as_bytes().iter().copied()).collect();
            send(
                Msg { a: list.len() as u32, c: FIXED_VIDEO_MAP_V1, seq: fixed, ..Msg::new(Kind::Cameras) },
                &payload,
                None,
            );
            let mut wire = guest.bytes(&["open", if offer { "1" } else { "0" }, &fps.to_string()]);
            if queued_lens_zoom {
                // CMCapture can replay a lens-relative crop immediately after startup.
                wire.extend_from_slice(&[OP_ZOOM, 4]);
                wire.extend_from_slice(&2_500u32.to_le_bytes());
            }
            peer.write_all(&wire).unwrap();
            Self { peer, helper, server, ring, seq: 0, fps }
        }
        fn command(&self, kind: Kind) -> Msg {
            assert_ne!(poll_one(self.helper.as_fd(), libc::POLLIN, 4_000, false).unwrap() & libc::POLLIN, 0);
            let mut out = Msg::default();
            let (n, fd) = msg::recv(self.helper.as_fd(), out.as_bytes_mut()).unwrap();
            assert_eq!(n, std::mem::size_of::<Msg>());
            assert!(fd.is_none());
            assert_eq!(Kind::from_wire(out.kind), Some(kind), "unexpected helper command: {out:?}");
            out
        }
        fn start(&self, logical: bool) {
            let m = self.command(Kind::Start);
            assert_eq!((m.a, m.b, m.c, m.d), (OC_ROLE_WIDE, W, H, self.fps));
            assert_eq!(
                m.seq,
                msg::START_FLAG_EXACT_VIDEO
                    | msg::START_FLAG_FIXED_FPS
                    | if logical { msg::START_FLAG_LOGICAL_VIDEO } else { 0 }
            );
        }
        fn state(&self, err: u32) {
            msg::send(
                self.helper.as_fd(),
                &Msg {
                    status: err,
                    a: u32::from(err == 0),
                    b: W,
                    c: H,
                    d: self.fps,
                    seq: self.seq << 32,
                    ..Msg::new(Kind::State)
                },
                &[],
                None,
            )
            .unwrap();
        }
        fn frame(&mut self, member: u32) {
            self.seq += 1;
            let slot = self.ring.begin();
            self.ring.picture(slot)[0] = self.seq as u8;
            let frame = OcFrame {
                magic: OC_FRAME_MAGIC,
                sequence: self.seq,
                timestamp_ns: self.seq * 33_333_333,
                width: W,
                height: H,
                stride: W,
                format: OC_FMT_NV12,
                bytes: PIXELS as u32,
                role: OC_ROLE_WIDE,
                orientation: 90,
                fps: self.fps,
                reserved: [0, member << 12],
                ..OcFrame::default()
            };
            self.ring.commit(slot, &frame);
            msg::send(self.helper.as_fd(), &Msg { seq: self.seq, ..Msg::new(Kind::Frame) }, &[], None).unwrap();
        }
        fn header(&mut self) {
            let mut dims = [0; 16];
            self.peer.read_exact(&mut dims).unwrap();
            assert_eq!(dims.as_slice(), [W, H, W, H].into_iter().flat_map(u32::to_le_bytes).collect::<Vec<_>>());
        }
        fn read<const N: usize>(&mut self) -> [u8; N] {
            let mut buf = [0; N];
            self.peer.read_exact(&mut buf).unwrap();
            buf
        }
        fn preview(&mut self, feedback: Option<u8>) {
            if let Some(role) = feedback {
                assert_eq!(self.read::<2>(), [2, role], "feedback must follow actual frame, not request");
                self.read::<4>();
            }
            assert_eq!(self.read::<1>(), [0]);
            self.read::<8>();
            let mut pixels = vec![0; PIXELS];
            self.peer.read_exact(&mut pixels).unwrap();
            assert_eq!(pixels[0], self.seq as u8);
        }
        fn close(self) {
            self.peer.shutdown(std::net::Shutdown::Both).unwrap();
            self.command(Kind::Stop);
            msg::send(self.helper.as_fd(), &Msg::new(Kind::State), &[], None).unwrap();
            self.server.join().unwrap();
        }
    }

    #[test]
    fn guest_and_host_negotiate_zoom_without_fake_physical_lens_or_restart() {
        let guest = Guest::compile();
        // A legacy/partial ACK never enables the new guest control.
        for mask in ["0", "2", "58"] {
            assert!(guest.bytes(&["zoom", mask, "0", "3"]).is_empty());
        }
        let mut s = Session::open(&guest, true, true, 30, true);
        s.start(true);
        s.state(0);
        s.frame(0);
        // Unknown physical metadata must not commit tag 7 (or any image).
        assert_eq!(poll_one(s.peer.as_fd(), libc::POLLIN, 100, false).unwrap(), 0);
        s.frame(OC_ROLE_WIDE);
        s.header();
        let ack = s.read::<3>();
        assert_eq!(ack, [7, msg::LOGICAL_VIDEO_REAR_ROLES, OC_ROLE_WIDE as u8]);
        s.preview(Some(OC_ROLE_WIDE as u8));
        let mask = ack[1].to_string();
        let actual = ack[2].to_string();
        for zoom in [2, 3] {
            s.peer.write_all(&guest.bytes(&["zoom", &mask, &actual, &zoom.to_string()])).unwrap();
            let m = s.command(Kind::Control);
            assert_eq!(CameraControl::from_msg(&m), Some(CameraControl::ZoomRatio(zoom as f32)));
            // Deliver a Wide frame even after zoom=3. No switch is reported until
            // matching capture metadata really says Tele3. No Start/Stop on zoom.
            s.frame(OC_ROLE_WIDE);
            s.preview(None);
        }
        s.frame(OC_ROLE_TELE3);
        s.preview(Some(OC_ROLE_TELE3 as u8));
        // Zoom out directly; retain the last measured Tele3 until a new frame
        // actually comes from the ultrawide. There is still no restart.
        s.peer.write_all(&guest.bytes(&["zoom", &mask, &actual, ".6"])).unwrap();
        assert_eq!(CameraControl::from_msg(&s.command(Kind::Control)), Some(CameraControl::ZoomRatio(0.6)));
        s.frame(OC_ROLE_TELE3);
        s.preview(None);
        s.frame(OC_ROLE_ULTRAWIDE);
        s.preview(Some(OC_ROLE_ULTRAWIDE as u8));
        s.frame(0);
        s.preview(Some(0));
        s.close();

        for (advertise, offer, fps) in [(false, true, 30), (true, false, 30), (true, true, 60)] {
            let mut legacy = Session::open(&guest, advertise, offer, fps, false);
            legacy.start(false);
            legacy.state(0);
            legacy.frame(0);
            legacy.header();
            legacy.preview(Some(OC_ROLE_WIDE as u8)); // Not a tag 7 ACK.
            legacy.close();
        }
        let mut refused = Session::open(&guest, true, true, 30, false);
        refused.start(true);
        refused.state(libc::ENOTSUP as u32);
        refused.start(false);
        refused.state(0);
        refused.frame(0);
        refused.header();
        refused.preview(Some(OC_ROLE_WIDE as u8));
        refused.close();
    }
}
