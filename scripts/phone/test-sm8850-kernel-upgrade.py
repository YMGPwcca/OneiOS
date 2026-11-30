#!/usr/bin/env python3
"""Local-only tests: no ADB, root writes, Android Framework or watchdog."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import tarfile
import unittest
from unittest.mock import Mock

from sm8850_kernel_upgrade import CHUNK, CACHE_SHA, NAMES, SIDECARS, digest, make_payload, validate_candidate, upload_kernel_payload

HERE = Path(__file__).resolve().parent


def fixture(root):
    stage, local, incoming = root / "stage", root / "local", root / "incoming"
    for path in (stage, stage / "image", stage / "control", stage / "data", local, incoming):
        path.mkdir(mode=0o700)
    def put(path, data):
        path.write_bytes(data)
        path.chmod(0o600)

    old = {"kernel.kc": b"old-kernel", "kernel.kc.hashes": b"old-chunks",
           SIDECARS[0]: b"addon", SIDECARS[1]: b"trustcache", "os.img": b"immutable-apfs"}
    metadata = {"format": 1, "name": "oneios-image", "version": "27.0.1", "build": "24A446",
                "device": "iPhone18,2", "arch": "arm64e", "kernel": "kernel.kc", "chunk": CHUNK,
                "files": [
                    {"path": "kernel.kc", "role": "kernel", "format": "kernel-collection",
                     "read_only": True, "hashes": "kernel.kc.hashes"},
                    {"path": "kernel.kc.hashes", "role": "hashes", "format": "oneios-hash-list-1"},
                    {"path": "os.img", "role": "os", "format": "apfs-raw"}]}
    for entry in metadata["files"]:
        data = old[entry["path"]]
        entry.update(size=len(data), sha256=digest(data))
    old["manifest.json"] = json.dumps(metadata).encode()
    for name, data in old.items():
        put(stage / "image" / name, data)
    old_sha = "".join(f"{digest(old[n])}  {n}\n" for n in sorted(old)).encode()
    old_ids = "".join(subprocess.check_output(["stat", "-c", "%d:%i:%s:%Y",
                     str(stage / "image" / n)], text=True).strip() + "  " + n + "\n"
                     for n in sorted(old)).encode()
    for name, data in (("image.sha256", old_sha), ("image.ids", old_ids),
                       ("image.ready", b"sm8850-ios27-3d-8cpu-600s\n"),
                       ("data.consumed", b"consumed"), ("data/data.img", b"private guest state"),
                       ("runtime.conf", b"xnuhost=bin/xnuhost\n"), ("image.conf", b"format=1\nbuild=24A446\n")):
        put(stage / name, data)
    kernel = struct.pack("<IIII", 0xfeedfacf, 0x0100000c, 2, 12) + b"K" * (CHUNK + 19)
    chunks = struct.pack("<8sIIQQ", b"OIHL1\0\0\0", CHUNK, 1, len(kernel), 2)
    chunks += b"".join(hashlib.sha256(kernel[i:i+CHUNK]).digest() for i in range(0, len(kernel), CHUNK))
    record = {"output": "kernel.kc", "format": "MH_FILESET", "bytes": len(kernel), "sha256": digest(kernel),
              "inputs": {"kernelcache": {"sha256": CACHE_SHA}, "kernel": {"sha256": "1"*64}}}
    put(local / "kernel.kc", kernel)
    put(local / "kernel.kc.hashes", chunks)
    put(local / "kernel.kc.build.json", json.dumps(record).encode())
    candidate = validate_candidate(local / "kernel.kc", local / "kernel.kc.build.json", digest(kernel))
    pins = {n: digest(old[n]) for n in ("kernel.kc", *SIDECARS)}
    return stage, incoming, local, old, old_sha, old_ids, candidate, pins


def prepare(root):
    stage, incoming, local, old, old_sha, old_ids, candidate, pins = fixture(root)
    payload = make_payload(candidate, old["manifest.json"], old_sha, old_ids, pins)
    for name, data in payload.items():
        path = incoming / name
        path.parent.mkdir(mode=0o700, exist_ok=True)
        path.write_bytes(data)
        path.chmod(0o600)
    return stage, incoming, local, old, old_sha, old_ids, candidate, pins


def run_stage(root, shell="sh", fault=False, operation="upgrade-kernel"):
    source = (HERE / "framework-stage.sh").read_text()
    actual = source.split("# BEGIN SM8850_KERNEL_UPGRADE\n", 1)[1].split("# END SM8850_KERNEL_UPGRADE", 1)[0]
    actual = actual.replace("= 0:600:1 ]", '= "$TEST_UID:600:1" ]')
    harness = r"""set -eu
umask 077
stage="$TEST_ROOT/stage"
incoming="$TEST_ROOT/incoming"
TEST_UID=$(id -u)
MIN_FREE=0
fail() { echo "STAGING REFUSED: $*" >&2; exit 2; }
root_dir() { [ ! -L "$1" ] && [ "$(stat -c '%u:%a' "$1")" = "$TEST_UID:700" ]; }
hash_of() { sha256sum "$1" | cut -d' ' -f1; }
getprop() { [ "$1" = init.svc.zygote ] && echo running; }
pidof() { [ "$1" = system_server ] && return 0; return 1; }
df() { printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\nfixture 999999 0 999999 0%% /\n'; }
"""
    if fault:
        harness += r"""mv() {
    case "$1" in "$incoming/new/kernel.kc"|"$incoming/new/kernel.kc.gpuaddon") return 1 ;; esac
    command mv "$@"
}
"""
    script = root / "harness.sh"
    script.write_text(harness + actual + "\nupgrade_guest_kernel " + operation + "\n")
    return subprocess.run([shell, str(script)], env={**os.environ, "TEST_ROOT": str(root)},
                          capture_output=True, text=True, timeout=30)


class KernelUpgrade(unittest.TestCase):
    def test_upload_pushes_closed_regular_tar_and_verifies_before_extract(self):
        phone = Mock()
        calls = []
        payload = {"new/kernel.kc": b"\x00\x1a\xff" * 100000,
                   "stage.sh": b"#!/system/bin/sh\n"}
        def root(script, **kw):
            self.assertEqual(kw["stdin"], subprocess.DEVNULL)
            calls.append(("root", script))
            if "upgrade-kernel" in script:
                self.assertIn(expected["sha"], script)
                self.assertIn(f'= {expected["size"]} ]', script)
                self.assertLess(script.index("sha256sum -c -"), script.index('tar -xf "$incoming/packet.tar"'))
                self.assertLess(script.index("KERNEL_UPLOAD_EXTRACT=PASS"), script.index("upgrade-kernel"))
                self.assertNotIn("tar -xf - ", script)
            return subprocess.CompletedProcess([], 0)
        expected = {}
        def call(args, **kw):
            self.assertEqual(kw["stdin"], subprocess.DEVNULL)
            calls.append(("call", args))
            if args[0] == "push":
                self.assertEqual("-Z", args[1])
                path = Path(args[2])
                expected.update(sha=digest(path.read_bytes()), size=path.stat().st_size)
                with tarfile.open(path, "r:") as tar:
                    self.assertEqual(["new", *payload], tar.getnames())
                    self.assertTrue(tar.getmember("new").isdir())
                    for name, data in payload.items():
                        self.assertEqual(data, tar.extractfile(name).read())
                        self.assertEqual(0o600, tar.getmember(name).mode)
                self.assertTrue(args[3].startswith("/data/local/tmp/oneios-kernel-upload."))
            return subprocess.CompletedProcess([], 0)
        phone.root.side_effect, phone.call.side_effect = root, call
        self.assertEqual(0, upload_kernel_payload(phone, payload))
        self.assertEqual(["root", "call", "call", "root", "call"], [x[0] for x in calls])
        self.assertIn("image.ready.*-pending", calls[0][1])
        self.assertIn("rmdir /data/local/tmp/oneios-kernel-upload.", calls[-1][1][-1])

    def test_wsl_windows_adb_upload_path(self):
        from sm8850_kernel_upgrade import adb_upload_path
        from unittest.mock import patch
        phone = Mock()
        phone.adb = "/mnt/c/Android/adb.exe"
        packet = Path("/tmp/oneios/packet.tar")
        windows_path = r"\\wsl.localhost\archlinux\tmp\oneios\packet.tar"
        with patch("sm8850_kernel_upgrade.os.name", "posix"), \
                patch("sm8850_kernel_upgrade.subprocess.check_output", return_value=windows_path + "\n") as convert:
            self.assertEqual(windows_path, adb_upload_path(phone, packet))
            convert.assert_called_once_with(["wslpath", "-w", str(packet)], text=True, timeout=15)
        phone.adb = "/usr/bin/adb"
        self.assertEqual(str(packet), adb_upload_path(phone, packet))

    def test_failed_push_never_invokes_root_extraction_or_stage(self):
        phone = Mock()
        phone.root.return_value = subprocess.CompletedProcess([], 0)
        phone.call.side_effect = [subprocess.CompletedProcess([], 0),
                                  subprocess.CalledProcessError(1, ["adb", "push"]),
                                  subprocess.CompletedProcess([], 0)]
        with self.assertRaises(subprocess.CalledProcessError):
            upload_kernel_payload(phone, {"new/kernel.kc": b"test"})
        self.assertEqual(1, phone.root.call_count)
        self.assertEqual(3, phone.call.call_count)
        self.assertIn("rmdir ", phone.call.call_args.args[0][-1])

    def test_failed_transaction_is_returned_without_retry(self):
        phone = Mock()
        phone.root.side_effect = [subprocess.CompletedProcess([], 0),
                                  subprocess.CompletedProcess([], 2)]
        phone.call.return_value = subprocess.CompletedProcess([], 0)
        self.assertEqual(2, upload_kernel_payload(phone, {"new/kernel.kc": b"test"}))
        self.assertEqual(2, phone.root.call_count)
        self.assertEqual(3, phone.call.call_count)

    def test_candidate_rejects_wrong_hash_chunk_or_record(self):
        with tempfile.TemporaryDirectory() as folder:
            _, _, local, _, _, _, candidate, _ = fixture(Path(folder))
            kc, rec = local / "kernel.kc", local / "kernel.kc.build.json"
            with self.assertRaisesRegex(ValueError, "SHA-256"):
                validate_candidate(kc, rec, "0"*64)
            (local / "kernel.kc.hashes").write_bytes(b"bad")
            with self.assertRaisesRegex(ValueError, "chunk list"):
                validate_candidate(kc, rec, digest(candidate["kernel.kc"]))
            (local / "kernel.kc.hashes").write_bytes(candidate["kernel.kc.hashes"])
            record = json.loads(rec.read_bytes())
            record["inputs"]["kernelcache"]["sha256"] = "0"*64
            rec.write_text(json.dumps(record))
            with self.assertRaisesRegex(ValueError, "24A446"):
                validate_candidate(kc, rec, digest(candidate["kernel.kc"]))

    def test_manifest_changes_only_kernel_entries_and_requires_sidecar_pin(self):
        with tempfile.TemporaryDirectory() as folder:
            _, _, _, old, sha, ids, candidate, pins = fixture(Path(folder))
            payload = make_payload(candidate, old["manifest.json"], sha, ids, pins)
            before = json.loads(old["manifest.json"])
            after = json.loads(payload["new/manifest.json"])
            for entry in after["files"][:2]:
                n = entry["path"]
                self.assertEqual(entry["sha256"], digest(candidate[n]))
            after["files"][:2] = before["files"][:2]
            self.assertEqual(before, after)
            with self.assertRaisesRegex(ValueError, "Unexpected installed pin"):
                make_payload(candidate, old["manifest.json"], sha, ids, {**pins, SIDECARS[0]: "0"*64})

    def test_real_stage_function_preserves_data_sidecars_and_old_inodes(self):
        for shell in filter(None, (shutil.which("sh"), shutil.which("bash"), shutil.which("mksh"))):
            with self.subTest(shell=shell), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                stage, _, _, old, sha, ids, candidate, _ = prepare(root)
                result = run_stage(root, shell)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn("KERNEL_UPGRADE=PASS_BACKUP_PRESERVED:", result.stdout)
                archive, = (stage / ".rollback").glob("kernel.*")
                for name in NAMES:
                    self.assertEqual((archive / "image" / name).read_bytes(), old[name])
                self.assertEqual((archive / "image.sha256").read_bytes(), sha)
                self.assertEqual((archive / "image.ids").read_bytes(), ids)
                self.assertEqual((stage / "image/kernel.kc").read_bytes(), candidate["kernel.kc"])
                for name in (*SIDECARS, "os.img"):
                    self.assertEqual((stage / "image" / name).read_bytes(), old[name])
                self.assertEqual((stage / "data/data.img").read_bytes(), b"private guest state")
                self.assertEqual((stage / "data.consumed").read_bytes(), b"consumed")
                self.assertTrue((stage / "image.ready").is_file())
                self.assertFalse((stage / "image.ready.kernel-pending").exists())

    def test_tampered_sidecar_refuses_before_disarm(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            stage, _, _, old, _, _, _, _ = prepare(root)
            path = stage / "image" / SIDECARS[0]
            st = path.stat()
            path.write_bytes(b"wrong")
            os.utime(path, ns=(st.st_atime_ns, st.st_mtime_ns))
            result = run_stage(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertTrue((stage / "image.ready").is_file())
            self.assertFalse((stage / ".rollback").exists())
            self.assertEqual((stage / "image/kernel.kc").read_bytes(), old["kernel.kc"])

    def test_interrupted_publication_disarms_and_preserves_archive(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            stage, _, _, old, _, _, _, _ = prepare(root)
            result = run_stage(root, fault=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse((stage / "image.ready").exists())
            self.assertTrue((stage / "image.ready.kernel-pending").exists())
            archive, = (stage / ".rollback").glob("kernel.*")
            self.assertEqual((archive / "image/kernel.kc").read_bytes(), old["kernel.kc"])


class DriverUpgrade(unittest.TestCase):
    @staticmethod
    def binary(kind, ident):
        # Synthetic code-directory fixture: exercise metadata and hash binding,
        # not cryptographic signature generation or execution.
        directory = bytearray(44)
        struct.pack_into(">IIIIII", directory, 0, 0xFADE0C02, 44 + len(ident) + 1,
                         0x20400, 2, 0, 44)
        directory[37], directory[39] = 2, 12
        directory += ident + b"\0"
        sig = struct.pack(">IIIII", 0xFADE0CC0, 20 + len(directory), 1, 0, 20) + directory
        cmds = struct.pack("<IIIIII", 0x32, 24, 2, 27 << 16, (27 << 16) | 256, 0)
        cmds += struct.pack("<IIII", 0x1d, 16, 32 + 40, len(sig))
        return struct.pack("<IIIIIIII", 0xfeedfacf, 0x0100000c, 2, kind, 2, len(cmds), 0, 0) + cmds + sig

    def make_fixture(self, root):
        from sm8850_driver_upgrade import (PREFIX, PUBLISH, TARGET, pack_addon, driver_hashes,
                                          make_driver_payload, BUNDLE_FILES)
        stage, incoming, local, old, _, _, _, pins = fixture(root)
        def addon(suffix):
            return {PREFIX + "NativeAdrenoMetal": (0o755, self.binary(8, b"plugin" + suffix)),
                    PREFIX + "libvulkan_freedreno.dylib": (0o755, self.binary(6, b"turnip" + suffix)),
                    PREFIX + "oneios-target": (0o644, (TARGET + "\n").encode()),
                    PREFIX + "Info.plist": (0o644, b"plist"),
                    PREFIX + "oneios-driver.json": (0o644, b"{}"),
                    PUBLISH: (0o644, b"1\n")}
        before, after = addon(b"old"), addon(b"new")
        before["wallpaper/image"] = (0o644, b"keep me")
        # The predecessor may have been packed with its host dylib mode.
        before[PREFIX + "libvulkan_freedreno.dylib"] = (
            0o644, before[PREFIX + "libvulkan_freedreno.dylib"][1])
        hashes = driver_hashes(before, installed_legacy=True)
        def module(hashes, uid):
            rows = sorted(bytes.fromhex(h) + b"\x02\0\0\0" for h in hashes)
            return struct.pack("<I16sI", 2, uid, len(rows)) + b"".join(rows)
        apple = module(["01"*20], b"A"*16)
        owner = module([*hashes.values(), "02"*20], b"O"*16)
        trust = struct.pack("<III", 2, 12, 12 + len(apple)) + apple + owner
        old[SIDECARS[0]], old[SIDECARS[1]] = pack_addon(before), trust
        for name in SIDECARS:
            (stage / "image" / name).write_bytes(old[name])
            pins[name] = digest(old[name])
        sha = "".join(f"{digest(old[n])}  {n}\n" for n in sorted(old)).encode()
        ids = "".join(subprocess.check_output(["stat", "-c", "%d:%i:%s:%Y", str(stage / "image" / n)],
                      text=True).strip() + "  " + n + "\n" for n in sorted(old)).encode()
        (stage / "image.sha256").write_bytes(sha)
        (stage / "image.ids").write_bytes(ids)
        candidate = pack_addon(after)
        payload = make_driver_payload(candidate, old[SIDECARS[0]], trust,
                                      old["manifest.json"], sha, ids, pins, "sm8850-rt")
        for name, data in payload.items():
            path = incoming / name
            path.parent.mkdir(mode=0o700, exist_ok=True)
            path.write_bytes(data)
            path.chmod(0o600)
        return stage, incoming, old, payload, apple, owner, before, after, candidate, pins

    def test_pair_and_owner_preservation(self):
        from sm8850_driver_upgrade import unpack_addon, trust_modules, driver_hashes
        with tempfile.TemporaryDirectory() as folder:
            stage, _, old, payload, apple, owner, before, after, _, _ = self.make_fixture(Path(folder))
            new = unpack_addon(payload["new/" + SIDECARS[0]])
            self.assertEqual(new["wallpaper/image"], before["wallpaper/image"])
            for name in after:
                self.assertEqual(new[name], after[name])
            modules = trust_modules(payload["new/" + SIDECARS[1]])
            self.assertEqual(apple, modules[0][0])
            self.assertTrue(set(trust_modules(struct.pack("<II", 1, 8) + owner)[0][1]) <= set(modules[1][1]))
            self.assertTrue(set(bytes.fromhex(v) for v in driver_hashes(after).values())
                            <= {row[:20] for row in modules[1][1]})
            self.assertEqual(old["manifest.json"], payload["new/manifest.json"])

    def test_driver_stage_preserves_kernel_data_and_backup(self):
        for shell in filter(None, (shutil.which("sh"), shutil.which("bash"), shutil.which("mksh"))):
            with self.subTest(shell=shell), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                stage, _, old, payload, *_ = self.make_fixture(root)
                result = run_stage(root, shell, operation="upgrade-driver")
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn("GPU_DRIVER_UPGRADE=PASS_BACKUP_PRESERVED:", result.stdout)
                archive, = (stage / ".rollback").glob("driver.*")
                for name in (*SIDECARS, "manifest.json"):
                    self.assertEqual((archive / "image" / name).read_bytes(), old[name])
                    self.assertEqual((stage / "image" / name).read_bytes(), payload["new/" + name])
                for name in ("kernel.kc", "kernel.kc.hashes", "os.img"):
                    self.assertEqual((stage / "image" / name).read_bytes(), old[name])
                self.assertEqual((stage / "data/data.img").read_bytes(), b"private guest state")
                self.assertTrue((stage / "data.consumed").is_file())
                self.assertTrue((stage / "image.ready").is_file())
                self.assertFalse((stage / "image.ready.driver-pending").exists())

    def test_interrupted_driver_publish_stays_disarmed(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            stage, _, old, *_ = self.make_fixture(root)
            result = run_stage(root, fault=True, operation="upgrade-driver")
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse((stage / "image.ready").exists())
            self.assertTrue((stage / "image.ready.driver-pending").exists())
            archive, = (stage / ".rollback").glob("driver.*")
            for name in SIDECARS:
                self.assertEqual((archive / "image" / name).read_bytes(), old[name])
            self.assertEqual((stage / "image/kernel.kc").read_bytes(), old["kernel.kc"])

    def test_candidate_bundle_exact_hash_and_addon_match(self):
        from sm8850_driver_upgrade import (PREFIX, TARGET, pack_addon, unpack_addon, validate_driver, BINARIES)
        from driver_profile import describe_binaries, patch_names, mesa_patch_names
        from roottweak import macho
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            _, _, _, _, _, _, _, entries, _, _ = self.make_fixture(root)
            directory = root / "candidate"
            bundle = directory / "NativeAdrenoMetal.bundle"
            bundle.mkdir(parents=True)
            for name, (_, data) in entries.items():
                if name.startswith(PREFIX):
                    (bundle / name[len(PREFIX):]).write_bytes(data)
            profile = "sm8850-interactive"
            manifest = dict(schema=1, target=TARGET, profile=profile, transport="darwin-virtgpu-drm",
                            files=describe_binaries(bundle, macho.describe),
                            local_shader_patches=list(patch_names(profile)),
                            local_mesa_patches=list(mesa_patch_names(profile)))
            manifest_bytes = json.dumps(manifest).encode()
            (bundle / "oneios-driver.json").write_bytes(manifest_bytes)
            entries[PREFIX + "oneios-driver.json"] = (0o644, manifest_bytes)
            addon = directory / "NativeAdrenoMetal.gpuaddon"
            candidate = pack_addon(entries)
            addon.write_bytes(candidate)
            pins = [manifest["files"][n]["sha256"] for n in BINARIES]
            self.assertEqual(candidate, validate_driver(directory, profile, *pins))
            # Reproduce the host X_OK-dependent packaging on a 0644 dylib
            # and an executable metadata file. Never mutate the source addon.
            legacy = dict(entries)
            legacy[PREFIX + "libvulkan_freedreno.dylib"] = (
                0o644, entries[PREFIX + "libvulkan_freedreno.dylib"][1])
            legacy[PREFIX + "Info.plist"] = (0o755, entries[PREFIX + "Info.plist"][1])
            original = pack_addon(legacy)
            addon.write_bytes(original)
            self.assertEqual(entries, unpack_addon(validate_driver(directory, profile, *pins)))
            self.assertEqual(original, addon.read_bytes())
            # A mismatching binary is still refused even with legacy modes.
            legacy[PREFIX + "libvulkan_freedreno.dylib"] = (
                0o644, entries[PREFIX + "libvulkan_freedreno.dylib"][1] + b"changed")
            addon.write_bytes(pack_addon(legacy))
            with self.assertRaisesRegex(ValueError, "Addon differs from verified bundle bytes"):
                validate_driver(directory, profile, *pins)
            addon.write_bytes(candidate)
            with self.assertRaisesRegex(ValueError, "observed binary pins"):
                validate_driver(directory, profile, "0"*64, pins[1])
            entries[PREFIX + "Info.plist"] = (0o644, b"different")
            addon.write_bytes(pack_addon(entries))
            with self.assertRaisesRegex(ValueError, "Addon differs"):
                validate_driver(directory, profile, *pins)

    def test_prepared_install_and_exact_rollback(self):
        from sm8850_driver_upgrade import (load_prepared_driver, prepared_transaction_payload,
                                          DRIVER_REPLACE)
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            stage, incoming, old, payload, *_, pins = self.make_fixture(root)
            evidence = root / "evidence"
            for name, data in {**payload, **{"previous/" + n: old[n] for n in SIDECARS}}.items():
                path = evidence / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(data)
            new_pins = {n: digest(payload["new/" + n]) for n in SIDECARS}
            prepared = load_prepared_driver(evidence, pins, new_pins, "sm8850-rt")

            def install(rollback=False):
                next_payload = prepared_transaction_payload(
                    prepared, (stage / "image/manifest.json").read_bytes(),
                    (stage / "image.sha256").read_bytes(), (stage / "image.ids").read_bytes(),
                    rollback=rollback)
                for name, data in next_payload.items():
                    path = incoming / name
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_bytes(data)
                    path.chmod(0o600)
                result = run_stage(root, operation="upgrade-driver")
                self.assertEqual(0, result.returncode, result.stdout + result.stderr)

            install()
            for name in DRIVER_REPLACE:
                self.assertEqual(payload["new/" + name], (stage / "image" / name).read_bytes())
            with self.assertRaisesRegex(ValueError, "Live image inventory"):
                prepared_transaction_payload(prepared, (stage / "image/manifest.json").read_bytes(),
                                             (stage / "image.sha256").read_bytes(),
                                             (stage / "image.ids").read_bytes())
            install(rollback=True)
            for name, data in old.items():
                self.assertEqual(data, (stage / "image" / name).read_bytes())
            self.assertEqual(b"private guest state", (stage / "data/data.img").read_bytes())
            self.assertEqual(2, len(list((stage / ".rollback").glob("driver.*"))))
            self.assertTrue((stage / "image.ready").is_file())
            (evidence / "new" / SIDECARS[0]).write_bytes(b"wrong")
            with self.assertRaisesRegex(ValueError, "Prepared sidecar pin mismatch"):
                load_prepared_driver(evidence, pins, new_pins, "sm8850-rt")

    def test_tampered_replacement_refused(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            stage, incoming, old, *_ = self.make_fixture(root)
            (incoming / "new" / SIDECARS[1]).write_bytes(b"tampered")
            result = run_stage(root, operation="upgrade-driver")
            self.assertNotEqual(result.returncode, 0)
            self.assertTrue((stage / "image.ready").is_file())
            self.assertFalse((stage / ".rollback").exists())
            self.assertEqual((stage / "image" / SIDECARS[0]).read_bytes(), old[SIDECARS[0]])

    def test_invalid_addon_and_missing_owner_refused(self):
        from sm8850_driver_upgrade import unpack_addon, add_driver_trust, driver_hashes
        with tempfile.TemporaryDirectory() as folder:
            _, _, old, _, apple, _, before, after, candidate, _ = self.make_fixture(Path(folder))
            for invalid in (candidate[:-1], candidate + b"\0", b"bad"):
                with self.assertRaises(ValueError):
                    unpack_addon(invalid)
            with self.assertRaisesRegex(ValueError, "owner module"):
                add_driver_trust(struct.pack("<II", 1, 8) + apple,
                                 driver_hashes(before, installed_legacy=True), driver_hashes(after))


if __name__ == "__main__":
    unittest.main()
