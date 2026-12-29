// SPDX-License-Identifier: MIT
//! The two programs (oneios-encoder, encctl) are dynamic on Android: MediaCodec is libmediandk, a shared library (the
//! C Makefile's LIBS). Only the programs link it (`rustc-link-arg-bins`): xnuhost links this crate's library
//! statically and never reaches that code.
use std::{env, path::PathBuf, process::Command};

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("android") {
        if env::var("CARGO_CFG_TARGET_ARCH").as_deref() == Ok("aarch64") {
            build_stock_control();
        }
        for lib in ["mediandk", "dl", "m"] {
            println!("cargo:rustc-link-arg-bins=-l{lib}");
        }
    }
}

fn build_stock_control() {
    // This stock Camera2 control belongs only to encctl, never xnuhost or
    // oneios-encoder. Compile with the same API30 target as the Rust linker.
    let root = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").unwrap());
    let obj = PathBuf::from(env::var_os("OUT_DIR").unwrap()).join("surface_probe.o");
    let compiler = root.join("../../ndk-cc");
    for file in [
        "bin/surface_probe.c",
        "bin/surface_evidence.h",
        "bin/surface_inventory.h",
        "bin/surface_camera_inventory.h",
        "../../ndk-cc",
    ] {
        println!("cargo:rerun-if-changed={file}");
    }
    for name in ["NDK", "ANDROID_NDK_ROOT", "ANDROID_NDK_HOME"] {
        println!("cargo:rerun-if-env-changed={name}");
    }
    let status = Command::new(compiler)
        .args(["-std=c11", "-fPIC", "-O2", "-Wall", "-Wextra", "-Werror", "-c", "bin/surface_probe.c", "-o"])
        .arg(&obj)
        .status()
        .expect("invoke Android NDK for stock camera Surface control");
    assert!(status.success(), "compile the encctl stock camera Surface control");
    println!("cargo:rustc-link-arg-bin=encctl={}", obj.display());
    for lib in ["camera2ndk", "nativewindow"] {
        println!("cargo:rustc-link-arg-bin=encctl=-l{lib}");
    }
}
