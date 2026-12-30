// SPDX-License-Identifier: MIT
// Real guest startup bytes -> xnuhost stream_peer -> helper protocol + memfd.
// Only the camera driver is a fixture. No filesystem socket/Android SDK needed.
mod logical_integration {
    use super::*;
    use onecamera::{
        msg::{self, Kind, Msg},
        pod::Pod,
        proto::{self, FIXED_VIDEO_MAP_V1, OC_FMT_NV12, OC_FRAME_MAGIC},
        ring::{CAM_RING_VERSION, RingWriter},
    };
    use std::{
        io::{Read, Write},
        os::unix::net::UnixStream,
        path::{Path, PathBuf},
        process::Command,
    };

    const W: u32 = 3840;
    const H: u32 = 2160;
    #[derive(Clone, Copy)]
    struct Route {
        role: u32,
        milli: u32,
        physical: bool,
    }
    const WIDE: Route = Route { role: OC_ROLE_WIDE, milli: 1000, physical: true };

    struct Guest(PathBuf);
    impl Guest {
        fn compile() -> Self {
            static NEXT: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
            let id = NEXT.fetch_add(1, Ordering::Relaxed);
            let dir = std::env::temp_dir().join(format!("oneios-logical-wire-{}-{id}", std::process::id()));
            // Exclusive creation: do not follow an existing path supplied by another process.
            std::fs::create_dir(&dir).unwrap();
            let guest = Self(dir);
            assert!(
                Command::new("cc")
                    .args(["-std=c11", "-O1"])
                    .arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/camera_logical_guest_wire.c"))
                    .arg("-lm")
                    .arg("-o")
                    .arg(guest.0.join("guest"))
                    .status()
                    .unwrap()
                    .success()
            );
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

    #[test]
    fn shared_profile_default_and_same_size_photo_keep_the_requested_raw_and_full_still() {
        let guest = Guest::compile();
        // The guest format/reuse fixture selects fps=0 for both the shared
        // named FHD30 default and explicit same-size Photo. Drive the real
        // native-lens option encoder, host socket, and simulated helper.
        let wire = guest.bytes(&["open", "0", "1920", "1080", "0", "1", "1000"]);
        let joins = Arc::new(Mutex::new(Vec::new()));
        let workers = joins.clone();
        let starts = Arc::new(Mutex::new(Vec::new()));
        let log = starts.clone();
        let (mut peer, server) = paired_stream_for_model(
            Box::new(move || {
                spawn_inproc_helper_full(
                    false,
                    |_| true,
                    Arc::default(),
                    Arc::default(),
                    workers.clone(),
                    None,
                    None,
                    None,
                    None,
                    Some(log.clone()),
                )
            }),
            Some("SM-S928B"),
        );
        peer.write_all(&wire).unwrap();
        let mut hdr = [0; 16];
        peer.read_exact(&mut hdr).unwrap();
        assert_eq!([0, 4, 8, 12].map(|i| read_u32_le(&hdr, i)), [1920, 1080, 4000, 3000]);
        let mut payload = vec![0; 4000 * 3000 * 3 / 2];
        for again in [false, true] {
            if again {
                peer.write_all(&wire[1..]).unwrap();
            } // same tuple on this live socket
            peer.write_all(&[CMD_STILL]).unwrap();
            let deadline = Instant::now() + Duration::from_secs(5);
            loop {
                assert!(Instant::now() < deadline, "dedicated photo not delivered");
                let mut tag = [0];
                peer.read_exact(&mut tag).unwrap();
                match tag[0] {
                    2 => {
                        peer.read_exact(&mut [0; 5]).unwrap();
                    }
                    0 | 1 => {
                        peer.read_exact(&mut [0; 8]).unwrap();
                        let n = if tag[0] == 1 { payload.len() } else { 1920 * 1080 * 3 / 2 };
                        peer.read_exact(&mut payload[..n]).unwrap();
                        if tag[0] == 1 {
                            break;
                        }
                    }
                    t => panic!("unexpected photo tag {t}"),
                }
            }
        }
        // Helper Start validates its simultaneous still request and logs RAW.
        // Reusing the same-size profile did not open a movie-only replacement.
        assert_eq!(starts.lock().unwrap().as_slice(), &[true]);
        drop(peer);
        server.join().unwrap();
        for h in joins.lock().unwrap().drain(..) {
            h.join().unwrap();
        }
    }

    #[derive(Clone, Copy)]
    enum Capability {
        None,
        V1,
        V2(u16),
        Private(u16),
        LegacyCompanion(u16, bool), // old helper, including optionally old guest marker8
    }

    struct Session {
        peer: UnixStream,
        helper: OwnedFd,
        server: JoinHandle<()>,
        ring: RingWriter,
        seq: u64,
        fps: u32,
        w: u32,
        h: u32,
        route: Route,
        v2: bool,
    }
    impl Session {
        fn open(guest: &Guest, advertise: bool, offer: bool, fps: u32, queued_lens_zoom: bool) -> Self {
            Self::mode(
                guest,
                if advertise { Capability::V1 } else { Capability::None },
                offer,
                (W, H, fps),
                WIDE,
                queued_lens_zoom,
            )
        }
        fn mode(
            guest: &Guest,
            capability: Capability,
            offer: bool,
            (w, h, fps): (u32, u32, u32),
            route: Route,
            queued_lens_zoom: bool,
        ) -> Self {
            let (host, helper) = xh_core::fd::socket_pair(libc::SOCK_SEQPACKET | libc::SOCK_CLOEXEC).unwrap();
            let host = Mutex::new(Some(host));
            let (mut peer, server) = paired_stream_for_model(
                Box::new(move || Camera::from_socket(host.lock().unwrap().take()?, 0)),
                Some("SM-S948B"),
            );
            // An old helper used larger slots; an old LPC1 announcement must not
            // change the primary-only V2 contract to the guest.
            let ring = if matches!(capability, Capability::LegacyCompanion(..)) {
                RingWriter::create(4, (proto::PRIVATE_UHD_BYTES + 1920 * 1080 * 3 / 2) as u32).unwrap()
            } else {
                RingWriter::create(2, w * h * 3 / 2).unwrap()
            };
            let send = |m: Msg, payload: &[u8], fd| msg::send(helper.as_fd(), &m, payload, fd).unwrap();
            send(Msg { a: CAM_RING_VERSION, ..Msg::new(Kind::Hello) }, &[], Some(ring.fd()));
            let mask = msg::LOGICAL_VIDEO_REAR_ROLES;
            match capability {
                Capability::None => {}
                Capability::V1 => send(msg::logical_video_capability(u32::from(mask)).unwrap(), &[], None),
                Capability::V2(bitset) => send(msg::logical_video_capability_v2(bitset).unwrap(), &[], None),
                Capability::Private(bitset) => send(msg::private_video_capability(bitset).unwrap(), &[], None),
                Capability::LegacyCompanion(bitset, _) => {
                    send(msg::private_video_capability(bitset).unwrap(), &[], None);
                    send(
                        Msg {
                            status: u32::from_le_bytes(*b"LPC1"),
                            a: u32::from(mask),
                            seq: u64::from(msg::logical_video_mode_bit(3840, 2160, 60).unwrap()),
                            ..Msg::new(Kind::LogicalVideo)
                        },
                        &[],
                        None,
                    );
                }
            }
            let mut fixed = 0;
            let list: Vec<_> = [OC_ROLE_WIDE, OC_ROLE_FRONT, OC_ROLE_ULTRAWIDE, OC_ROLE_TELE3, OC_ROLE_TELE5]
                .into_iter()
                .map(|role| {
                    if role != route.role || route.physical {
                        fixed |= proto::fixed_video_mode_bit(role, w, h, fps).unwrap();
                    }
                    OcCamera {
                        role,
                        facing: (if role == OC_ROLE_FRONT { OC_FACING_FRONT } else { OC_FACING_BACK }) as u32,
                        equiv35_mm: match role {
                            OC_ROLE_ULTRAWIDE => 13,
                            OC_ROLE_WIDE => 24,
                            OC_ROLE_TELE3 => 72,
                            OC_ROLE_TELE5 => 120,
                            _ => 24,
                        },
                        orientation: 90,
                        max_width: w,
                        max_height: h,
                        max_fps: fps.max(60),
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
            // PRIVATE must exercise production C composition: the previously hand-built Rust
            // packet omitted the conflicting RAW flag in the real guest startup sequence.
            let mut wire = if matches!(capability, Capability::Private(_) | Capability::LegacyCompanion(..)) && offer {
                guest.bytes(&[
                    "private",
                    &w.to_string(),
                    &h.to_string(),
                    &fps.to_string(),
                    &route.role.to_string(),
                    &route.milli.to_string(),
                ])
            } else {
                guest.bytes(&[
                    "open",
                    if offer { "1" } else { "0" },
                    &w.to_string(),
                    &h.to_string(),
                    &fps.to_string(),
                    &route.role.to_string(),
                    &route.milli.to_string(),
                ])
            };
            if matches!(capability, Capability::LegacyCompanion(_, old_guest) if old_guest) {
                // Simulate the actual older guest optional marker independently
                // of the C fixture, which is updated to no longer offer it.
                assert_eq!(wire.last(), Some(&CMD_OPTIONS_READY));
                if wire[wire.len() - 2] != shared_nv12::RETIRED_COMPANION_REQUEST {
                    let terminal = wire.pop().unwrap();
                    wire.extend([shared_nv12::RETIRED_COMPANION_REQUEST, terminal]);
                }
            } else if matches!(capability, Capability::LegacyCompanion(..))
                && wire[wire.len() - 2] == shared_nv12::RETIRED_COMPANION_REQUEST
            {
                // Also exercise a new guest on this host, even when reviewing
                // the host diff before the guest cleanup is cherry-picked.
                wire.remove(wire.len() - 2);
            }
            if queued_lens_zoom {
                // CMCapture can replay a lens-relative crop immediately after startup.
                wire.extend_from_slice(&[OP_ZOOM, 4]);
                wire.extend_from_slice(&2_500u32.to_le_bytes());
            }
            peer.write_all(&wire).unwrap();
            Self { peer, helper, server, ring, seq: 0, fps, w, h, route, v2: matches!(capability, Capability::V2(_)) }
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
            assert_eq!(
                (m.a, m.b, m.c, m.d),
                (if logical { OC_ROLE_WIDE } else { self.route.role }, self.w, self.h, self.fps)
            );
            assert_eq!(
                m.status,
                if logical && self.v2 { self.route.milli } else { 0 },
                "initial framing must reach the same first logical Start"
            );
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
                    b: self.w,
                    c: self.h,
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
            self.frame_from(OC_ROLE_WIDE, member)
        }
        fn frame_from(&mut self, transport_role: u32, member: u32) {
            self.seq += 1;
            let slot = self.ring.begin();
            self.ring.picture(slot)[0] = self.seq as u8;
            if self.ring.slot_bytes() as usize > proto::PRIVATE_UHD_BYTES {
                let picture = self.ring.picture(slot);
                picture[proto::PRIVATE_UHD_BYTES - 1] = self.seq as u8;
                picture[proto::PRIVATE_UHD_BYTES..].fill(0xa5);
            }
            let frame = OcFrame {
                magic: OC_FRAME_MAGIC,
                sequence: self.seq,
                timestamp_ns: self.seq * (1_000_000_000 / u64::from(self.fps)),
                width: self.w,
                height: self.h,
                stride: self.w,
                format: OC_FMT_NV12,
                bytes: self.w * self.h * 3 / 2,
                role: transport_role,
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
            assert_eq!(
                dims.as_slice(),
                [self.w, self.h, self.w, self.h].into_iter().flat_map(u32::to_le_bytes).collect::<Vec<_>>()
            );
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
            let mut pixels = vec![0; (self.w * self.h * 3 / 2) as usize];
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

    #[test]
    fn lg_v2_selects_only_the_advertised_geometry_and_rate() {
        let guest = Guest::compile();
        let stock = [
            (1280, 720, 24),
            (1280, 720, 30),
            (1280, 720, 60),
            (1920, 1080, 24),
            (1920, 1080, 30),
            (1920, 1080, 60),
            (3840, 2160, 24),
            (3840, 2160, 30),
        ];
        let mask = stock.iter().fold(0, |acc, &(w, h, f)| acc | msg::logical_video_mode_bit(w, h, f).unwrap());
        for mode in stock {
            let mut s = Session::mode(&guest, Capability::V2(mask), true, mode, WIDE, false);
            s.start(true);
            s.state(0);
            s.frame(OC_ROLE_WIDE);
            s.header();
            assert_eq!(s.read::<3>(), [7, msg::LOGICAL_VIDEO_REAR_ROLES, OC_ROLE_WIDE as u8]);
            s.preview(Some(OC_ROLE_WIDE as u8));
            s.close();
        }

        // Deliberately advertise a native fallback for modes missing from the
        // logical session. A fixed physical rate, UHD30 or an HD60 logical
        // mode is not an authorization for UHD60; a fast table is not 120.
        for mode in [(3840, 2160, 60), (1920, 1080, 120)] {
            let mut s = Session::mode(&guest, Capability::V2(mask), true, mode, WIDE, false);
            s.start(false);
            s.state(0);
            s.frame(0);
            s.header();
            s.preview(Some(OC_ROLE_WIDE as u8));
            s.close();
        }

        // Front is an independent camera. Even an overenthusiastic old client
        // cannot put it on the rear group simply because the tuple is valid.
        let mut front = Session::mode(
            &guest,
            Capability::V2(mask),
            true,
            (1920, 1080, 60),
            Route { role: OC_ROLE_FRONT, milli: 1000, physical: true },
            false,
        );
        front.start(false);
        front.state(0);
        front.frame_from(OC_ROLE_FRONT, 0);
        front.header();
        front.preview(Some(OC_ROLE_FRONT as u8));
        front.close();
    }

    #[test]
    fn real_guest_private_options_are_atomic_and_omit_raw() {
        let guest = Guest::compile();
        for (w, h, fps) in [(1920u32, 1080u32, 30u32), (1920, 1080, 60), (3840, 2160, 30), (3840, 2160, 60)] {
            for (role, milli) in
                [(OC_ROLE_ULTRAWIDE, 600u32), (OC_ROLE_WIDE, 1000), (OC_ROLE_TELE3, 3000), (OC_ROLE_TELE5, 5000)]
            {
                let wire = guest.bytes(&[
                    "private",
                    &w.to_string(),
                    &h.to_string(),
                    &fps.to_string(),
                    &role.to_string(),
                    &milli.to_string(),
                ]);
                assert_eq!(wire.first(), Some(&MODE_BACK));
                assert_eq!(wire.last(), Some(&CMD_OPTIONS_READY));
                let mut parser = ControlStreamParser::default();
                let mut commands = Vec::new();
                for &b in &wire[1..wire.len() - 1] {
                    parser.feed(&[b], &mut commands).unwrap();
                    assert!(commands.is_empty(), "no prefix may issue a camera start");
                }
                parser.feed(&[CMD_OPTIONS_READY], &mut commands).unwrap();
                assert!(parser.shared_dynamic);
                assert!(!parser.shared_opt_in);
                assert_eq!(
                    commands,
                    [GuestCommand::NativeStart(NativeStart {
                        role: Some(role),
                        size: Some((w, h)),
                        fps: Some(fps),
                        raw: false,
                        feedback: true,
                        logical: true,
                        private: true,
                        retired_companion: false,
                        initial_group_zoom: Some(milli),
                    })]
                );
                // The C fixture reproduces the formerly shipped composition, with its RAW
                // capability still present when PRIVATE and shared transport are appended.
                let bad = guest.bytes(&[
                    "private-raw",
                    &w.to_string(),
                    &h.to_string(),
                    &fps.to_string(),
                    &role.to_string(),
                    &milli.to_string(),
                ]);
                commands.clear();
                assert!(ControlStreamParser::default().feed(&bad[1..], &mut commands).is_err());
                assert!(commands.is_empty());
            }
        }
    }

    #[test]
    fn private_start_never_falls_back_and_shared_offer_precedes_all_pixels() {
        let guest = Guest::compile();
        let cap = Capability::Private(msg::logical_video_mode_bit(W, H, 60).unwrap());
        let route = Route { role: OC_ROLE_TELE3, milli: 3000, physical: true };
        let mut s = Session::mode(&guest, cap, true, (W, H, 60), route, false);
        s.peer.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let m = s.command(Kind::Start);
        assert_eq!((m.a, m.b, m.c, m.d, m.status), (OC_ROLE_WIDE, W, H, 60, 3000));
        assert_eq!(
            m.seq,
            msg::START_FLAG_EXACT_VIDEO
                | msg::START_FLAG_FIXED_FPS
                | msg::START_FLAG_LOGICAL_VIDEO
                | msg::START_FLAG_PRIVATE_VIDEO
        );
        s.state(0);
        s.frame(0);
        assert_eq!(poll_one(s.peer.as_fd(), libc::POLLIN, 100, false).unwrap(), 0);
        s.frame(OC_ROLE_TELE3);
        s.header();
        assert_eq!(s.read::<3>(), [TAG_PRIVATE_GROUP, msg::LOGICAL_VIDEO_REAR_ROLES, OC_ROLE_TELE3 as u8]);
        let mut tag = [0];
        let rights = recv_with_fds(s.peer.as_fd(), &mut tag, 1, 0).unwrap();
        assert_eq!(tag, [shared_nv12::OFFER], "PRIVATE must never send inline first pixels");
        assert_eq!(rights.fds.len(), 1);
        let offer = s.read::<16>();
        assert_eq!(read_u32_le(&offer, 8), W * H * 3 / 2);
        let mut reply = Vec::new();
        push_ext(&mut reply, shared_nv12::READY, &0u64.to_le_bytes());
        s.peer.write_all(&reply).unwrap();
        s.command(Kind::Stop);
        msg::send(s.helper.as_fd(), &Msg::new(Kind::State), &[], None).unwrap();
        assert_eq!(s.peer.read(&mut [0; 1]).unwrap(), 0);
        s.server.join().unwrap();

        let mut reject = Session::mode(&guest, cap, true, (W, H, 60), route, false);
        reject.peer.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let m = reject.command(Kind::Start);
        assert_ne!(m.seq & msg::START_FLAG_PRIVATE_VIDEO, 0);
        reject.state(libc::ENOTSUP as u32);
        // Even though this fixture advertises a physical Tele3 4K60, there is no fallback.
        assert_eq!(reject.peer.read(&mut [0; 1]).unwrap(), 0);
        reject.server.join().unwrap();
    }

    #[test]
    fn old_companion_helper_and_guest_fall_back_to_exact_primary_v2() {
        use std::os::unix::fs::FileExt;
        let guest = Guest::compile();
        let mode = msg::logical_video_mode_bit(W, H, 60).unwrap();
        for old_guest in [false, true] {
            let mut s =
                Session::mode(&guest, Capability::LegacyCompanion(mode, old_guest), true, (W, H, 60), WIDE, false);
            s.peer.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
            let start = s.command(Kind::Start);
            assert_ne!(start.seq & msg::START_FLAG_PRIVATE_VIDEO, 0);
            assert_eq!(start.seq & 32, 0, "retired helper flag cannot be sent");
            s.state(0);
            s.frame(OC_ROLE_WIDE); // first proven image only commits header
            s.header();
            assert_eq!(s.read::<3>(), [TAG_PRIVATE_GROUP, msg::LOGICAL_VIDEO_REAR_ROLES, OC_ROLE_WIDE as u8]);
            let mut tag = [0];
            let mut rights = recv_with_fds(s.peer.as_fd(), &mut tag, 1, 0).unwrap();
            assert_eq!(tag, [shared_nv12::OFFER]);
            assert_eq!(rights.fds.len(), 1);
            let file = std::fs::File::from(rights.fds.pop().unwrap());
            let offer = s.read::<16>();
            let slot_bytes = read_u32_le(&offer, 8) as usize;
            assert_eq!(slot_bytes, proto::PRIVATE_UHD_BYTES);
            assert_eq!(file.metadata().unwrap().len() as usize, slot_bytes * shared_nv12::SLOTS);
            let mut ready = Vec::new();
            push_ext(&mut ready, shared_nv12::READY, &offer[..8]);
            s.peer.write_all(&ready).unwrap();
            let mut held = Vec::new();
            for _ in 0..shared_nv12::SLOTS {
                s.frame(OC_ROLE_WIDE);
                let mut tag = s.read::<1>();
                if tag == [2] {
                    s.read::<5>();
                    tag = s.read::<1>();
                }
                assert_eq!(tag, [shared_nv12::FRAME]);
                let body = s.read::<28>();
                assert_eq!(&body[..8], &offer[..8]);
                let slot = read_u32_le(&body, 16) as usize;
                let offset = (slot * slot_bytes) as u64;
                let mut pixel = [0];
                file.read_exact_at(&mut pixel, offset).unwrap();
                assert_eq!(pixel, [s.seq as u8]);
                file.read_exact_at(&mut pixel, offset + proto::PRIVATE_UHD_BYTES as u64 - 1).unwrap();
                assert_eq!(pixel, [s.seq as u8]);
                held.push((body, offset, s.seq as u8));
            }
            // The exact primary stays pinned across additional production.
            s.frame(OC_ROLE_WIDE);
            assert_eq!(poll_one(s.peer.as_fd(), libc::POLLIN, 100, false).unwrap(), 0);
            for (_, off, seq) in &held {
                let mut pix = [0];
                file.read_exact_at(&mut pix, *off).unwrap();
                assert_eq!(pix, [*seq]);
            }
            for (body, _, _) in held {
                let mut release = Vec::new();
                push_ext(&mut release, shared_nv12::RELEASE, &body[..20]);
                s.peer.write_all(&release).unwrap();
            }
            // A retained frame may now be sent; stop retires any outstanding
            // lease. Existing stop command remains live.
            s.close();
        }
    }

    #[test]
    fn private_drains_retained_backlog_after_release_and_keeps_controls_and_stop_live() {
        let guest = Guest::compile();
        let (w, h, fps) = (1920, 1080, 60);
        let cap = Capability::Private(msg::logical_video_mode_bit(w, h, fps).unwrap());
        let mut s = Session::mode(&guest, cap, true, (w, h, fps), WIDE, false);
        s.peer.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        assert_ne!(s.command(Kind::Start).seq & msg::START_FLAG_PRIVATE_VIDEO, 0);
        s.state(0);
        s.frame(OC_ROLE_WIDE);
        s.header();
        assert_eq!(s.read::<3>(), [TAG_PRIVATE_GROUP, msg::LOGICAL_VIDEO_REAR_ROLES, OC_ROLE_WIDE as u8]);
        let mut tag = [0];
        let mut rights = recv_with_fds(s.peer.as_fd(), &mut tag, 1, 0).unwrap();
        assert_eq!(tag, [shared_nv12::OFFER]);
        assert_eq!(rights.fds.len(), 1);
        let file = std::fs::File::from(rights.fds.pop().unwrap());
        let offer = s.read::<16>();
        let slot_bytes = read_u32_le(&offer, 8);
        assert_eq!(slot_bytes, w * h * 3 / 2);
        let mut ready = Vec::new();
        push_ext(&mut ready, shared_nv12::READY, &offer[..8]);
        s.peer.write_all(&ready).unwrap();

        let descriptor = |s: &mut Session| {
            let mut tag = s.read::<1>();
            if tag == [2] {
                s.read::<5>();
                tag = s.read::<1>();
            }
            assert_eq!(tag, [shared_nv12::FRAME], "never inline");
            let body = s.read::<28>();
            assert_eq!(&body[..8], &offer[..8]);
            body
        };
        use std::os::unix::fs::FileExt;
        let pixel = |body: &[u8]| {
            let mut byte = [0];
            file.read_exact_at(&mut byte, u64::from(read_u32_le(body, 16)) * u64::from(slot_bytes)).unwrap();
            byte[0]
        };
        let release = |s: &mut Session, body: &[u8]| {
            let mut bytes = Vec::new();
            push_ext(&mut bytes, shared_nv12::RELEASE, &body[..20]);
            s.peer.write_all(&bytes).unwrap();
        };
        // Fill each arena slot with its own pinned frame. No frame-replacement is allowed.
        let mut held = Vec::new();
        for _ in 0..shared_nv12::SLOTS {
            s.frame(OC_ROLE_WIDE);
            let body = descriptor(&mut s);
            assert_eq!(pixel(&body), s.seq as u8);
            held.push(body);
        }
        // Production ring retention is independent of the V2 slots. Fixture uses two ring
        // places; publish exactly two retained frames and send no further camera events.
        s.frame(OC_ROLE_WIDE);
        let oldest = s.seq as u8;
        s.frame(OC_ROLE_WIDE);
        let newest = s.seq as u8;
        assert_eq!(poll_one(s.peer.as_fd(), libc::POLLIN, 100, false).unwrap(), 0);
        let mut zoom = Vec::new();
        push_ext(&mut zoom, OP_GROUP_ZOOM, &3000u32.to_le_bytes());
        s.peer.write_all(&zoom).unwrap();
        assert_eq!(CameraControl::from_msg(&s.command(Kind::Control)), Some(CameraControl::ZoomRatio(3.0)));
        // Releasing two slots opens the producer/consumer backlog. Both retained frames
        // must arrive in order without a new helper Frame event or fabricated duplicate.
        release(&mut s, &held[0]);
        release(&mut s, &held[1]);
        let a = descriptor(&mut s);
        let b = descriptor(&mut s);
        assert_eq!((pixel(&a), pixel(&b)), (oldest, newest));
        // Stop must remain responsive with every arena lease held (no hidden busy loop).
        s.close();
    }

    #[test]
    fn lg_v2_nonwide_start_preserves_the_initial_view_and_original_physical_fallback() {
        let guest = Guest::compile();
        let mode = (1920, 1080, 60);
        let cap = Capability::V2(msg::logical_video_mode_bit(mode.0, mode.1, mode.2).unwrap());
        for (role, milli) in
            [(OC_ROLE_TELE3, 3000), (OC_ROLE_ULTRAWIDE, 600), (OC_ROLE_TELE5, 5000), (OC_ROLE_WIDE, 2500)]
        {
            let route = Route { role, milli, physical: true };
            let mut s = Session::mode(&guest, cap, true, mode, route, true);
            s.start(true); // Asserts exact initial framing, not just the Wide transport anchor.
            s.state(0);
            s.frame(0);
            assert_eq!(
                poll_one(s.peer.as_fd(), libc::POLLIN, 100, false).unwrap(),
                0,
                "no active sensor proof for initial {milli}"
            );
            // HAL may keep Wide at 3x in low light. This is not a Tele3 frame.
            let actual = if role == OC_ROLE_TELE3 { OC_ROLE_WIDE } else { role };
            s.frame(actual);
            s.header();
            assert_eq!(s.read::<3>(), [7, msg::LOGICAL_VIDEO_REAR_ROLES, actual as u8]);
            s.preview(Some(actual as u8));
            // Queued physical 2.5x must never stack on top of HAL logical framing.
            assert_eq!(poll_one(s.helper.as_fd(), libc::POLLIN, 100, false).unwrap(), 0);
            s.close();
        }

        let tele = Route { role: OC_ROLE_TELE3, milli: 3000, physical: true };
        let mut s = Session::mode(&guest, cap, true, mode, tele, false);
        s.start(true);
        s.state(libc::ENOTSUP as u32);
        s.start(false);
        s.state(0);
        s.frame_from(OC_ROLE_TELE3, 0);
        s.header();
        s.preview(Some(OC_ROLE_TELE3 as u8));
        s.close();

        // A v1 helper can do only UHD30 at 1x. The exact requested physical
        // route, not a silent substitution with a logical 1x stream, must win.
        let mut legacy = Session::mode(&guest, Capability::V1, true, (W, H, 30), tele, false);
        legacy.start(false);
        legacy.state(0);
        legacy.frame_from(OC_ROLE_TELE3, 0);
        legacy.header();
        legacy.preview(Some(OC_ROLE_TELE3 as u8));
        legacy.close();

        // A logical parent can expose UHD30 even when the physical Tele3 does
        // not. Its mode must not appear or be issued as a standalone mode.
        let uhd = (W, H, 30);
        let cap = Capability::V2(msg::logical_video_mode_bit(W, H, 30).unwrap());
        let group_only = Route { physical: false, ..tele };
        let mut group = Session::mode(&guest, cap, true, uhd, group_only, false);
        group.start(true);
        group.state(0);
        group.frame(OC_ROLE_TELE3);
        group.header();
        assert_eq!(group.read::<3>(), [7, msg::LOGICAL_VIDEO_REAR_ROLES, OC_ROLE_TELE3 as u8]);
        group.preview(Some(OC_ROLE_TELE3 as u8));
        group.close();

        let mut refused = Session::mode(&guest, cap, true, uhd, group_only, false);
        refused.start(true);
        refused.state(libc::ENOTSUP as u32);
        // No header, no pixels pretending to come from Tele3, no UHD physical fallback.
        assert_eq!(refused.peer.read(&mut [0; 1]).unwrap(), 0);
        refused.server.join().unwrap();
    }
}
