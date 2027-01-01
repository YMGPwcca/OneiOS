// SPDX-License-Identifier: GPL-3.0-or-later
//! The iKernel provider delivers a processed 8-bit bi-planar still to Fig.
//! Android's optional calibrated Bayer frame is a *source* for that still, not
//! an Apple sensor RAW output, ProRAW stream, or app-visible DNG.

use crate::plistx::{dict, int, s};
use plist::{Dictionary, Value};

pub(super) const HIRES_KEY: &str = "iDroidQualifiedPhotoStillSizes";
pub(super) const DEFAULT_HIRES_KEY: &str = "iDroidDefaultPhotoStillSize";
pub(super) const REAR_NAMES: [&str; 4] =
    ["Back Camera", "Back Ultra Wide Camera", "Back Telephoto Camera", "Back Triple Camera"];
pub(super) const HIRES_SIZES: [(i64, i64); 2] = [(5712, 4284), (8160, 6120)];
const STANDARD: &str = "4000x3000";
// Stable AV row identifier; dimensions of the capture format are its actual sensor,
// not the identifier or the independent still-output dimensions.
const DEFAULT_24: &str = "5712x4284";
const FIG_24: &str = "Photo24";
const PHOTO_PRESET: &str = "AVCaptureSessionPresetPhoto";

fn dimensions(w: i64, h: i64) -> Value {
    dict([("Width", int(w)), ("Height", int(h))])
}

pub(super) fn default_hires_size() -> Value {
    dimensions(5712, 4284)
}

pub(super) fn hires_sizes(mask: u8) -> Value {
    Value::Array(
        HIRES_SIZES
            .iter()
            .enumerate()
            .filter(|(i, _)| mask & (1 << i) != 0)
            .map(|(_, &(w, h))| dimensions(w, h))
            .collect(),
    )
}

pub(super) fn local_mask(name: &str, root: u8) -> u8 {
    if name == REAR_NAMES[0] {
        root
    } else if REAR_NAMES[1..].contains(&name) {
        root & 1
    } else {
        0
    }
}

fn native_sizes(mask: u8) -> Value {
    if mask & 1 != 0 {
        // The Photo24 graph only admits qualified high-resolution stills.
        // 12MP requires the distinct, real ordinary graph after failure.
        return hires_sizes(mask);
    }
    let mut sizes = vec![dimensions(4000, 3000)];
    if mask & 2 != 0 {
        sizes.push(dimensions(8160, 6120));
    }
    Value::Array(sizes)
}

// 24MP is a true processed StillImage default for the full qualified logical
// graph, not the sensor/preview geometry. 12MP remains an enumerated AV/Fig
// fallback format, but never the target of a qualified logical Photo preset. 50MP remains
// an explicit exact size on Wide only; never enable Apple Quadra/RAW/ZSL.
pub(super) fn describe_hires(device: &mut Dictionary, mask: u8) {
    if mask == 0 {
        return;
    }
    device.insert(HIRES_KEY.into(), hires_sizes(mask));
    let triple = device.get("uniqueName").and_then(Value::as_string) == Some(REAR_NAMES[3]);
    if mask & 1 != 0 && triple {
        device.insert(DEFAULT_HIRES_KEY.into(), default_hires_size());
    }
    let Some(ms) = device.get_mut("MultiStream").and_then(Value::as_dictionary_mut) else { return };
    let Some(formats) = ms.get_mut("AVCaptureDeviceFormats").and_then(Value::as_dictionary_mut) else { return };
    let Some(photo) = formats.get_mut(STANDARD).and_then(Value::as_dictionary_mut) else { return };
    if mask & 1 == 0 {
        photo.insert("HighResStillImageDimensions".into(), native_sizes(mask));
        return;
    }
    // Match the native AV video format to the actual bounded Fig sensor. The
    // independent exact processed StillImage is advertised only in the still
    // dimensions list and Photo24 backing, never as a fictitious video format.
    let mut exact = photo.clone();
    exact.insert("CaptureStreamFormat".into(), s(FIG_24));
    exact.insert("HighResStillImageDimensions".into(), native_sizes(mask));
    formats.insert(DEFAULT_24.into(), Value::Dictionary(exact));
    if let Some(fig) = ms.get_mut("FigCaptureStreamFormats").and_then(Value::as_dictionary_mut) {
        if let Some(mut row) = fig.get(STANDARD).and_then(Value::as_dictionary).cloned() {
            row.insert(DEFAULT_HIRES_KEY.into(), default_hires_size());
            fig.insert(FIG_24.into(), Value::Dictionary(row));
        }
    }
    // The physical backing row has no selectable standalone highres preset.
    // Only the full logical virtual group owns the native default24 preset.
    if triple {
        if let Some(presets) = ms.get_mut("AVCaptureSessionPresets").and_then(Value::as_dictionary_mut) {
            for (name, preset) in presets.iter_mut() {
                if name.contains("Photo") {
                    *preset = dict([("DeviceFormat", s(DEFAULT_24))]);
                }
            }
        }
    }
}

// Reject stale declarations/AV rows even when the installed runtime stamp
// happens to match. Every constructor row must agree with the exact group mask.
pub(super) fn hires_device_current(device: &Dictionary, local: u8) -> bool {
    let marker = device.get(HIRES_KEY);
    let default = device.get(DEFAULT_HIRES_KEY);
    let default24 = local & 1 != 0 && device.get("uniqueName").and_then(Value::as_string) == Some(REAR_NAMES[3]);
    if (local != 0 && marker != Some(&hires_sizes(local)))
        || (local == 0 && marker.is_some())
        || (default24 && default != Some(&default_hires_size()))
        || (!default24 && default.is_some())
    {
        return false;
    }
    let ms = device.get("MultiStream").and_then(Value::as_dictionary);
    let formats = ms.and_then(|m| m.get("AVCaptureDeviceFormats")).and_then(Value::as_dictionary);
    let default_format = if local & 1 != 0 { DEFAULT_24 } else { STANDARD };
    if local != 0 {
        let Some(formats) = formats else { return false };
        let Some(row) = formats.get(default_format).and_then(Value::as_dictionary) else { return false };
        if row.get("Width") != Some(&int(4000))
            || row.get("Height") != Some(&int(3000))
            || row.get("CaptureStreamFormat") != Some(&s(if local & 1 != 0 { FIG_24 } else { STANDARD }))
            || row.get("HighResStillImageDimensions") != Some(&native_sizes(local))
        {
            return false;
        }
        let preset = ms
            .and_then(|m| m.get("AVCaptureSessionPresets"))
            .and_then(Value::as_dictionary)
            .and_then(|p| p.get(PHOTO_PRESET))
            .and_then(Value::as_dictionary);
        if preset.and_then(|p| p.get("DeviceFormat")) != Some(&s(if default24 { DEFAULT_24 } else { STANDARD })) {
            return false;
        }
        let standard = formats.get(STANDARD).and_then(Value::as_dictionary);
        if !standard.is_some_and(|r| {
            r.get("Width") == Some(&int(4000))
                && r.get("Height") == Some(&int(3000))
                && r.get("CaptureStreamFormat") == Some(&s(STANDARD))
                && (local & 1 == 0 || r.get("HighResStillImageDimensions") == Some(&native_sizes(0)))
        }) {
            return false;
        }
        let fig = ms
            .and_then(|m| m.get("FigCaptureStreamFormats"))
            .and_then(Value::as_dictionary)
            .and_then(|f| f.get(STANDARD))
            .and_then(Value::as_dictionary);
        if !fig.is_some_and(|r| r.get("SensorWidth") == Some(&int(4000)) && r.get("SensorHeight") == Some(&int(3000))) {
            return false;
        }
        if local & 1 != 0 {
            let qualified = ms
                .and_then(|m| m.get("FigCaptureStreamFormats"))
                .and_then(Value::as_dictionary)
                .and_then(|f| f.get(FIG_24))
                .and_then(Value::as_dictionary);
            if !qualified.is_some_and(|r| {
                r.get("SensorWidth") == Some(&int(4000))
                    && r.get("SensorHeight") == Some(&int(3000))
                    && r.get("MaxFrameRate") == Some(&int(30))
                    && r.get(DEFAULT_HIRES_KEY) == Some(&default_hires_size())
            }) {
                return false;
            }
        }
    }
    if let Some(presets) = ms.and_then(|m| m.get("AVCaptureSessionPresets")).and_then(Value::as_dictionary) {
        if presets.iter().any(|(name, row)| {
            let high = row.as_dictionary().and_then(|r| r.get("DeviceFormat")) == Some(&s(DEFAULT_24));
            high != (name.contains("Photo") && default24)
        }) {
            return false;
        }
    }

    if local & 1 == 0
        && ms
            .and_then(|m| m.get("FigCaptureStreamFormats"))
            .and_then(Value::as_dictionary)
            .is_some_and(|f| f.contains_key(FIG_24))
    {
        return false;
    }
    if let Some(formats) = formats {
        for (name, format) in formats {
            if local != 0 && name == default_format {
                continue;
            }
            let Some(row) = format.as_dictionary() else { continue };
            if name == DEFAULT_24 || row.get("CaptureStreamFormat") == Some(&s(FIG_24)) {
                return false;
            }
            if let Some(sizes) = row.get("HighResStillImageDimensions") {
                if !sizes.as_array().is_some_and(|rows| {
                    rows.iter().all(|r| {
                        r.as_dictionary().is_some_and(|r| {
                            r.get("Width").and_then(Value::as_signed_integer).is_some_and(|w| (1..=4096).contains(&w))
                                && r.get("Height")
                                    .and_then(Value::as_signed_integer)
                                    .is_some_and(|h| (1..=3072).contains(&h))
                        })
                    })
                }) {
                    return false;
                }
            }
        }
    }
    true
}

const RAW_OUTPUT_FLAGS: &[&str] =
    &["RAWCaptureSupported", "ProRAWSupported", "AppleProRAWSupported", "sensorRawStillImageOutputEnabled"];

// These are Apple capture-mode flags, not the Android Bayer sensor's optical
// metadata. Qualified high-resolution processed output still does not implement these Apple modes.
const QUADRA_OUTPUT_FLAGS: &[&str] =
    &["QuadraSupported", "QuadraHighResolutionStillImageCaptureEnabled", "UltraHighResolutionZeroShutterLagSupported"];

/// The bounded canonical sensor/ordinary still, not a native/marketing resolution.
/// The independent qualified high-resolution still never changes that geometry.
pub(super) fn fits_processed_still(lens: &super::CameraLens) -> bool {
    (1..=4096).contains(&lens.width)
        && (1..=3072).contains(&lens.height)
        && match &lens.telephoto {
            super::TelephotoRoute::Shared { five } => fits_processed_still(five),
            _ => true,
        }
}

pub(super) fn describe_processed_still(settings: &mut Dictionary, bounded_s26: bool) {
    // Set these at common/device roots, even if firmware omitted a value or
    // inherited it from an Apple deviceInfoBase. Fig's passive RAW-pool keys
    // are a separate compatibility contract; do not strip those here.
    fn clear_flags(settings: &mut Dictionary, flags: &[&str]) {
        for &key in flags {
            settings.insert(key.into(), Value::Boolean(false));
        }
        clear_inherited_flags(settings, flags);
    }
    clear_flags(settings, RAW_OUTPUT_FLAGS);
    if bounded_s26 {
        clear_flags(settings, QUADRA_OUTPUT_FLAGS);
    }
}

pub(super) fn processed_flags_clear(settings: &Dictionary) -> bool {
    fn inspect(value: &Value) -> bool {
        match value {
            Value::Array(values) => values.iter().all(inspect),
            Value::Dictionary(dict) => dict.iter().all(|(key, value)| {
                if RAW_OUTPUT_FLAGS.contains(&key.as_str()) || QUADRA_OUTPUT_FLAGS.contains(&key.as_str()) {
                    value.as_boolean() == Some(false)
                } else {
                    key.starts_with("iDroid") || inspect(value)
                }
            }),
            _ => true,
        }
    }
    RAW_OUTPUT_FLAGS
        .iter()
        .chain(QUADRA_OUTPUT_FLAGS)
        .all(|key| settings.get(*key).and_then(Value::as_boolean) == Some(false))
        && settings.iter().all(|(key, value)| key.starts_with("iDroid") || inspect(value))
}

fn clear_inherited_flags(settings: &mut Dictionary, flags: &[&str]) {
    for (key, value) in settings.iter_mut() {
        if flags.contains(&key.as_str()) {
            *value = Value::Boolean(false);
        } else if !key.starts_with("iDroid") {
            clear_child_overrides(value, flags);
        }
    }
}

fn clear_child_overrides(value: &mut Value, flags: &[&str]) {
    match value {
        Value::Dictionary(dict) => clear_inherited_flags(dict, flags),
        Value::Array(entries) => entries.iter_mut().for_each(|entry| clear_child_overrides(entry, flags)),
        _ => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::camera::{configure_camera_profile_with_input, CameraLens, CameraMicrophone};
    use crate::plistx::{b, dict, int, marshal_binary, s, unmarshal};
    use std::collections::HashMap;

    #[test]
    fn quadra_policy_is_scoped_to_verified_processed_geometry_including_shared_tele() {
        let bounded = CameraLens { width: 4096, height: 3072, ..Default::default() };
        let large = CameraLens { width: 8000, height: 6000, ..Default::default() };
        assert!(fits_processed_still(&bounded));
        assert!(!fits_processed_still(&CameraLens::default()));
        assert!(!fits_processed_still(&large));
        assert!(!fits_processed_still(&CameraLens {
            telephoto: super::super::TelephotoRoute::Shared { five: Box::new(large) },
            ..bounded
        }));
        let mut other = Dictionary::new();
        describe_processed_still(&mut other, false);
        assert!(QUADRA_OUTPUT_FLAGS.iter().all(|key| !other.contains_key(*key)));
    }

    #[test]
    fn processed_still_contract_is_explicit_for_every_port_without_overwriting_optics_or_audio() {
        let fixture = dict([
            ("AVCaptureDeviceCommonSettings", dict([("HasFlash", b(true))])),
            (
                "AVCaptureDevices",
                Value::Array(vec![
                    dict([("uniqueName", s("Back Camera"))]),
                    dict([("uniqueName", s("Back Ultra Wide Camera"))]),
                    dict([
                        ("uniqueName", s("Back Dual Wide Camera")),
                        (
                            "InheritedOverrides",
                            Value::Array(vec![Value::Array(vec![dict([
                                ("RAWCaptureSupported", b(true)),
                                ("AppleProRAWSupported", b(true)),
                                ("QuadraHighResolutionStillImageCaptureEnabled", b(true)),
                                ("CalibratedValue", int(17)),
                            ])])]),
                        ),
                    ]),
                    dict([("uniqueName", s("Microphone")), ("audioSource", s("mic"))]),
                ]),
            ),
        ]);
        let lens = CameraLens { width: 1440, height: 1080, focal_length: Some(6.3), ..Default::default() };
        let lenses = HashMap::from([("Back Camera".into(), lens.clone()), ("Back Ultra Wide Camera".into(), lens)]);
        let transform = |source: &[u8]| {
            configure_camera_profile_with_input(source, &lenses, "SM-S948B", CameraMicrophone::IDroidPcm).unwrap()
        };
        let bytes = transform(&marshal_binary(&fixture).unwrap());
        let tree = unmarshal(&bytes).unwrap();
        let root = tree.as_dictionary().unwrap();
        let common = root["AVCaptureDeviceCommonSettings"].as_dictionary().unwrap();
        let assert_processed = |d: &Dictionary| {
            for &key in RAW_OUTPUT_FLAGS.iter().chain(QUADRA_OUTPUT_FLAGS) {
                assert_eq!(d.get(key).and_then(Value::as_boolean), Some(false), "{key}");
            }
        };
        assert_processed(common);
        assert_eq!(common["HasFlash"].as_boolean(), Some(true));
        let devices = root["AVCaptureDevices"].as_array().unwrap();
        assert_eq!(devices.len(), 4);
        for device in devices {
            let d = device.as_dictionary().unwrap();
            match d["uniqueName"].as_string().unwrap() {
                "Microphone" => {
                    assert_eq!(d.len(), 2);
                    assert_eq!(d["audioSource"].as_string(), Some("mic"));
                }
                "Back Dual Wide Camera" => {
                    assert_processed(d);
                    let nested = &d["InheritedOverrides"].as_array().unwrap()[0].as_array().unwrap()[0];
                    let overrides = nested.as_dictionary().unwrap();
                    assert_eq!(overrides.len(), 4);
                    assert_eq!(overrides["QuadraHighResolutionStillImageCaptureEnabled"].as_boolean(), Some(false));
                    assert_eq!(overrides["RAWCaptureSupported"].as_boolean(), Some(false));
                    assert_eq!(overrides["AppleProRAWSupported"].as_boolean(), Some(false));
                    assert_eq!(overrides["CalibratedValue"].as_signed_integer(), Some(17));
                }
                _ => {
                    assert_processed(d);
                    let optics = d["iDroidLensProperties"].as_dictionary().unwrap();
                    assert_eq!(optics["FocalLength"].as_real(), Some(6.3));
                    assert!(!optics.contains_key("RAWCaptureSupported"));
                }
            }
        }
        assert_eq!(bytes, transform(&bytes));
    }
}
