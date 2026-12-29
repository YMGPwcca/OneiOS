// SPDX-License-Identifier: MIT
//! S26 Ultra logical Photo *query*, not a stream, a capture, or a capability flag.
//! Kept outside configure/open: there is no session, no side effect on real Photo or inventory.
use super::*;
use crate::backend_hal::logical_photo::{query_spaces, Outcome, Pair, ROLES};
use crate::meta::id_hex;

impl HalBackend {
    /// Inspect all four rear roles, both processed and RAW alternatives in one command. The
    /// front lens is not a member. Never use one role's still size or one format for another.
    pub(crate) fn query_logical_photo_matrix() -> Result<(), String> {
        if !property(c"ro.product.model").starts_with("SM-S948") {
            return Err("S26 Ultra required".into());
        }
        let mut hal = Self::default().for_inventory();
        let mut legacy = hal.list(CAM_MAX_LIST).map_err(|e| format!("inventory error {e}"))?;
        crate::meta::assign_roles(&mut legacy);
        let wide = legacy.iter().find(|c| c.role == crate::proto::Role::Wide).ok_or("no listed rear Wide")?;
        let (parent, members) = hal
            .logical_groups
            .candidate_where(wide, |_| true)
            .ok_or("no complete calibrated unbound rear quad for the listed Wide")?;
        let device = hal
            .devices
            .iter()
            .find(|(id, _)| id == &parent.id)
            .map(|(_, d)| *d as *mut AIBinder)
            .ok_or("logical parent unavailable")?;
        let r = call_with_status(device, METHOD_INTERFACE_VERSION, "getInterfaceVersion(device)", |_| {})
            .map_err(|e| format!("logical device version: {e:?}"))?;
        let version = AParcelRef(r.0 .0).read_i32().ok_or("invalid device version")?;
        if version < 3 {
            return Err(format!("device v{version} lacks the settings-aware stream-combination query"));
        }
        let r = call_with_status(device, DEVICE_GET_CHARACTERISTICS, "getCameraCharacteristics", |_| {})
            .map_err(|e| format!("parent characteristics: {e:?}"))?;
        let header = get_metadata(&mut AParcelRef(r.0 .0)).ok_or("missing parent metadata")?;
        let session_fps = parent.modes.session_keys.contains(&(CAM_TAG_AE_TARGET_FPS_RANGE as i32));
        eprintln!("query-photo-logical: no device open; no frames, chosen physical ID, calibration, or resulting file are proven");
        let mut unknown = false;
        // Different nominal lenses can have identical tuples on this same unbound parent.
        // Ask about each configuration once, and never call the answer a per-lens capture.
        let mut answers = std::collections::HashMap::new();
        for role in ROLES {
            let target =
                members.iter().find(|(_, r)| *r == role).map(|(id, _)| id_hex(id)).ok_or("group lost a member")?;
            for raw in [false, true] {
                let fmt = if raw { "raw16" } else { "yuv" };
                let prefix = format!("oneios-camera-hal-photo-query-v1 role={} parent_hex={} nominal_member_hex={} still_format={fmt} diagnostic_only=1",
                    role.name(),id_hex(&parent.id), target);
                let Some(pair) = legacy.iter().find(|c| c.role == role).and_then(|c| Pair::for_route(c, raw)) else {
                    println!("{prefix} query=not_run reason=legacy_geometry_unknown");
                    unknown = true;
                    continue;
                };
                let details = format!(
                    "preview={}x{} still={}x{} requested_ae={}-{}",
                    pair.preview.0, pair.preview.1, pair.still.0, pair.still.1, pair.fps.0, pair.fps.1
                );
                if let Err(reason) = pair.advertised(&parent) {
                    println!("{prefix} {details} query=not_run reason={reason}");
                    continue;
                }
                // Only the supported standard FPS key belongs here, under the same metadata
                // version/vendor ID as this device. Without it this query is geometry-only.
                let params = if session_fps {
                    only_fps_session_params(&header, [pair.fps.0, pair.fps.1])
                        .ok_or("invalid parent metadata envelope")?
                } else {
                    Vec::new()
                };
                let result = answers.entry(pair).or_insert_with(|| {
                    query_spaces(|ds| {
                        let reply = call_with_status(
                            device,
                            DEVICE_STREAM_COMBINATION_WITH_SETTINGS,
                            "isStreamCombinationWithSettingsSupported(photo)",
                            |p| pair.write(p, ds, &params),
                        )
                        .map_err(|e| {
                            eprintln!("query-photo-logical: {fmt} dataspace={ds:#x}: {e:?}");
                        })?;
                        AParcelRef(reply.0 .0).read_bool().ok_or(())
                    })
                });
                let details = format!("{details} fps_in_query={}", u8::from(session_fps));
                match result {
                    Outcome::Yes(ds) => println!("{prefix} {details} query=accepted dataspace={ds:#x}"),
                    Outcome::No => println!("{prefix} {details} query=rejected"),
                    Outcome::Unknown => {
                        println!("{prefix} {details} query=unknown reason=provider_query_error");
                        unknown = true;
                    }
                }
            }
        }
        if unknown {
            Err("incomplete matrix; no camera modes changed".into())
        } else {
            Ok(())
        }
    }
}
