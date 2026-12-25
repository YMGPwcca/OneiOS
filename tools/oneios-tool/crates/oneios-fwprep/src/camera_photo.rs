// SPDX-License-Identifier: GPL-3.0-or-later
//! The iKernel provider delivers a processed 8-bit bi-planar still to Fig.
//! Android's optional calibrated Bayer frame is a *source* for that still, not
//! an Apple sensor RAW output, ProRAW stream, or app-visible DNG.

use plist::{Dictionary, Value};

const RAW_OUTPUT_FLAGS: &[&str] =
    &["RAWCaptureSupported", "ProRAWSupported", "AppleProRAWSupported", "sensorRawStillImageOutputEnabled"];

pub(super) fn describe_processed_still(settings: &mut Dictionary) {
    // Set these at common/device roots, even if firmware omitted a value or
    // had inherited it from an Apple deviceInfoBase. Do not invent format
    // fourccs or replace the optical/AF properties supplied by the HAL.
    for &key in RAW_OUTPUT_FLAGS {
        settings.insert(key.into(), Value::Boolean(false));
    }
    clear_inherited_raw_output(settings);
}

fn clear_inherited_raw_output(settings: &mut Dictionary) {
    for (key, value) in settings.iter_mut() {
        if RAW_OUTPUT_FLAGS.contains(&key.as_str()) {
            *value = Value::Boolean(false);
        } else if !key.starts_with("iDroid") {
            clear_child_overrides(value);
        }
    }
}

fn clear_child_overrides(value: &mut Value) {
    match value {
        Value::Dictionary(dict) => clear_inherited_raw_output(dict),
        Value::Array(entries) => entries.iter_mut().for_each(clear_child_overrides),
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
            for &key in RAW_OUTPUT_FLAGS {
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
                    assert_eq!(overrides.len(), 3);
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
