// SPDX-License-Identifier: MIT
//! Explicit Android Camera2 control, not an alternate iOS recording path.
use std::ffi::CString;

#[derive(Debug, PartialEq, Eq)]
struct Config {
    id: Option<CString>,
    width: i32,
    height: i32,
    rate: i32,
    zoom_milli: i32,
    expected: Option<CString>,
}

fn label(value: &str) -> Option<CString> {
    if value.is_empty() || value.len() >= 128 || value.bytes().any(|b| !b.is_ascii_graphic()) {
        return None;
    }
    CString::new(value).ok()
}

fn parse(args: &[String]) -> Option<Config> {
    if !(3..=5).contains(&args.len()) {
        return None;
    }
    let (width, height) = match args[1].as_str() {
        "1080p" => (1920, 1080),
        "2160p" => (3840, 2160),
        _ => return None,
    };
    let rate = match args[2].as_str() {
        "30" => 30,
        "60" => 60,
        _ => return None,
    };
    let zoom_milli = match args.get(3) {
        None => 0, // leave the stock request's zoom untouched
        Some(s) => s.parse::<i32>().ok().filter(|v| (1..=100000).contains(v))?,
    };
    let expected = match args.get(4) {
        Some(s) => Some(label(s)?),
        None => None,
    };
    Some(Config { id: Some(label(&args[0])?), width, height, rate, zoom_milli, expected })
}

pub(super) fn dispatch() -> Option<i32> {
    let mut args = std::env::args().skip(1);
    match args.next().as_deref() {
        Some("camera-inventory") => {
            if args.next().is_some() {
                eprintln!("usage: encctl camera-inventory");
                return Some(2);
            }
            return Some(run(&Config { id: None, width: 1920, height: 1080, rate: 30, zoom_milli: 0, expected: None }));
        }
        Some("camera-surface") => {}
        _ => return None,
    }
    let Some(cfg) = parse(&args.collect::<Vec<_>>()) else {
        eprintln!("usage: encctl camera-surface auto|CAMERA_ID 1080p|2160p 30|60 [ZOOM_MILLI [EXPECTED_PHYSICAL_ID]]");
        return Some(2);
    };
    Some(run(&cfg))
}

#[cfg(all(target_os = "android", target_arch = "aarch64"))]
fn run(cfg: &Config) -> i32 {
    use std::ffi::c_char;
    unsafe extern "C" {
        fn oneios_stock_surface_probe(
            id: *const c_char,
            w: i32,
            h: i32,
            fps: i32,
            zoom: i32,
            member: *const c_char,
        ) -> i32;
    }
    // SAFETY: cstrings remain valid through the blocking one-shot; its callbacks
    // copy any retained ID. Dimensions, rates, lengths and zoom are validated.
    unsafe {
        oneios_stock_surface_probe(
            cfg.id.as_ref().map_or(std::ptr::null(), |s| s.as_ptr()),
            cfg.width,
            cfg.height,
            cfg.rate,
            cfg.zoom_milli,
            cfg.expected.as_ref().map_or(std::ptr::null(), |s| s.as_ptr()),
        )
    }
}

#[cfg(not(all(target_os = "android", target_arch = "aarch64")))]
fn run(_: &Config) -> i32 {
    eprintln!(
        "camera-surface requires authorized ARM64 Android cameraserver and hardware MediaCodec; no host substitute"
    );
    1
}

#[cfg(test)]
mod tests {
    use super::*;
    fn p(s: &str) -> Option<Config> {
        parse(&s.split_whitespace().map(str::to_owned).collect::<Vec<_>>())
    }
    #[test]
    fn exact_normal_modes_only() {
        for size in ["1080p", "2160p"] {
            for fps in ["30", "60"] {
                assert!(p(&format!("id {size} {fps}")).is_some());
            }
            for fps in ["24", "25", "100", "120"] {
                assert!(p(&format!("id {size} {fps}")).is_none());
            }
        }
        assert!(p("rear 720p 60").is_none());
        let auto = p("auto 2160p 60 1000").unwrap();
        assert_eq!(auto.id.unwrap().to_bytes(), b"auto");
    }
    #[cfg(all(unix, not(target_os = "android")))]
    #[test]
    fn native_cadence_refuses_wrong_and_incomplete_output() {
        use std::process::Command;
        use std::{env, fs, path::Path};
        let dir = env::temp_dir().join(format!("oneios-encctl-surface-test-{}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        let exe = dir.join("sample-check");
        let compiled = Command::new(env::var_os("CC").unwrap_or_else(|| "cc".into()))
            .args(["-std=c11", "-Wall", "-Wextra", "-Werror", "-o"])
            .arg(&exe)
            .arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/surface_cadence.c"))
            .arg("-lm")
            .status()
            .expect("host compiler for the cadence fixture");
        let passed = compiled.success() && Command::new(&exe).status().is_ok_and(|s| s.success());
        let _ = fs::remove_file(exe);
        let _ = fs::remove_dir(dir);
        assert!(passed, "production cadence rule must reject synthetic pass conditions");
    }

    #[test]
    fn member_not_inferred_from_zoom_or_id() {
        assert!(p("rear 2160p 60 3000").unwrap().expected.is_none());
        let cfg = p("logical 2160p 60 3000 physical3").unwrap();
        assert_eq!(cfg.expected.unwrap().to_bytes(), b"physical3");
        assert_eq!(cfg.zoom_milli, 3000);
        assert_eq!(p("back 1080p 30").unwrap().zoom_milli, 0);
        assert!(p("rear 2160p 60 0 physical3").is_none());
        assert!(p("rear 2160p 60 3000 third extra").is_none());
    }
}
