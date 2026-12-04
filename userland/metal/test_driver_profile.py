import hashlib
import json
import tempfile
import unittest
from unittest import mock
from pathlib import Path
import driver_profile
from driver_profile import (BINARIES, SHADER_PATCHES, binary_hashes, describe_binaries,
                            patch_names, mesa_patch_names, stage_bridge, stage_frontend, verify_manifest,
                            RT_UPSTREAM, RT_PIN, RT_PATCHES, RT_PATCH_SHA256, RT_RUNTIME_ID, bundle_member_mode)

FRONTEND = '''  dispatch_source_t source=dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE
  dispatch_source_t timer=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER
  dispatch_source_set_timer(timer,dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC),2*NSEC_PER_SEC,250*NSEC_PER_MSEC);
  dispatch_source_set_event_handler(timer,^{if(gDevice)gTrimmedBlocks+=nmb_device_trim_memory(gDevice,2000);});'''


class Profiles(unittest.TestCase):
    def test_patch_list(self):
        self.assertEqual(patch_names('baseline'), ())
        self.assertEqual(patch_names('sm8850-interactive'), SHADER_PATCHES)
        self.assertEqual(mesa_patch_names('baseline'), ())
        self.assertEqual(mesa_patch_names('sm8850-interactive'), ('a8xx-lrz-end-pass-reset.patch',
                          'turnip-a8xx-no-fs-tex-prefetch.patch',
                          'turnip-a8xx-bindless-invalidate.patch'))
        with self.assertRaises(ValueError):
            patch_names('arbitrary')
        src = 'PATCHES = []\n\ndef git_tree(*steps):'
        for profile in ('baseline', 'sm8850-interactive'):
            staged = stage_bridge(src, profile)
            for p in SHADER_PATCHES:
                self.assertEqual(staged.count(p), int(profile != 'baseline'))
            self.assertEqual(staged.count('trace-metal-vulkan-init.patch'), 1)
            self.assertNotIn('0103-', staged)
            compile(staged + '\n    pass\n', '<bridge>', 'exec')
        with self.assertRaises(ValueError):
            stage_bridge('missing anchor', 'sm8850-interactive')

    def test_rt_overlay_matches_the_recorded_digest(self):
        here = Path(__file__).resolve().parent
        self.assertEqual(len(RT_PATCHES), len(RT_PATCH_SHA256))
        for name, digest in zip(RT_PATCHES, RT_PATCH_SHA256):
            data = (here / 'rt-overlay' / name).read_bytes()
            self.assertEqual(hashlib.sha256(data).hexdigest(), digest, name)

    def test_rt_requires_its_own_builder(self):
        self.assertEqual(patch_names('sm8850-rt'), ())
        self.assertEqual(mesa_patch_names('sm8850-rt'), ())
        with self.assertRaises(ValueError):
            stage_bridge('PATCHES = []\n\ndef git_tree(*steps):', 'sm8850-rt')

    def test_idle_timer(self):
        self.assertEqual(stage_frontend(FRONTEND, 'baseline'), FRONTEND)
        staged = stage_frontend(FRONTEND, 'sm8850-interactive')
        self.assertIn('static dispatch_source_t source;', staged)
        self.assertIn('static dispatch_source_t timer;', staged)
        self.assertIn('ui ? 5000 : 2000', staged)
        self.assertIn('nmb_device_trim_memory(gDevice,idleMs)', staged)
        with self.assertRaises(ValueError):
            stage_frontend(FRONTEND.replace('timer=', 'other='), 'sm8850-interactive')

    def test_guest_package_modes_are_independent_of_host_permissions(self):
        for name in BINARIES:
            self.assertEqual(0o755, bundle_member_mode(name))
        for name in ("Info.plist", "oneios-target", "oneios-driver.json"):
            self.assertEqual(0o644, bundle_member_mode(name))
        self.assertEqual(0o644, bundle_member_mode("nested/NativeAdrenoMetal"))

    def test_package(self):
        def describe(data):
            return [dict(arch='arm64e', platform='ios', filetype=data[4], page_size=4096)]
        with tempfile.TemporaryDirectory() as d:
            bundle = Path(d)
            for name, kind in BINARIES.items():
                (bundle / name).write_bytes(b'\xcf\xfa\xed\xfe' + bytes([kind]))
            files = describe_binaries(bundle, describe)
            manifest = dict(schema=1, target='iPhone18,2 24A446', profile='sm8850-interactive',
                            transport='darwin-virtgpu-drm', files=files,
                            local_shader_patches=list(patch_names('sm8850-interactive')),
                            local_mesa_patches=list(mesa_patch_names('sm8850-interactive')))
            (bundle / 'oneios-driver.json').write_text(json.dumps(manifest))
            self.assertEqual(verify_manifest(bundle, manifest['target'], manifest['profile'], describe), manifest)
            with self.assertRaises(ValueError):
                verify_manifest(bundle, manifest['target'], 'baseline', describe)
            rt = dict(manifest, profile='sm8850-rt', runtime='rt', upstream=RT_UPSTREAM,
                      runtime_pin=RT_PIN, local_shader_patches=[], local_mesa_patches=[],
                      runtime_id=RT_RUNTIME_ID, local_rt_patches=list(RT_PATCHES),
                      local_rt_patch_sha256=list(RT_PATCH_SHA256))
            (bundle / 'oneios-driver.json').write_text(json.dumps(rt))
            self.assertEqual(verify_manifest(bundle, rt['target'], 'sm8850-rt', describe), rt)
            rt['runtime_pin'] = 'wrong'
            (bundle / 'oneios-driver.json').write_text(json.dumps(rt))
            with self.assertRaises(ValueError):
                verify_manifest(bundle, rt['target'], 'sm8850-rt', describe)
            rt['runtime_pin'] = RT_PIN
            rt['local_rt_patch_sha256'] = ['0' * 64]
            (bundle / 'oneios-driver.json').write_text(json.dumps(rt))
            with self.assertRaises(ValueError):
                verify_manifest(bundle, rt['target'], 'sm8850-rt', describe)
            rt['local_rt_patch_sha256'] = list(RT_PATCH_SHA256)
            rt['runtime_id'] = '0' * 32
            (bundle / 'oneios-driver.json').write_text(json.dumps(rt))
            with self.assertRaises(ValueError):
                verify_manifest(bundle, rt['target'], 'sm8850-rt', describe)
            rt['runtime_id'] = RT_RUNTIME_ID
            legacy = {k: v for k, v in rt.items() if k not in ('runtime_id', 'local_rt_patches', 'local_rt_patch_sha256')}
            (bundle / 'oneios-driver.json').write_text(json.dumps(legacy))
            with self.assertRaises(ValueError):
                verify_manifest(bundle, legacy['target'], 'sm8850-rt', describe)
            legacy_sha = hashlib.sha256((bundle / 'oneios-driver.json').read_bytes()).hexdigest()
            with mock.patch.object(driver_profile, 'LEGACY_RT_MANIFEST_SHA256', (legacy_sha,)):
                self.assertEqual(verify_manifest(bundle, legacy['target'], 'sm8850-rt', describe), legacy)
            changed = dict(legacy, target=legacy['target'])
            (bundle / 'oneios-driver.json').write_text(json.dumps(changed) + ' ')
            with mock.patch.object(driver_profile, 'LEGACY_RT_MANIFEST_SHA256', (legacy_sha,)):
                with self.assertRaises(ValueError):
                    verify_manifest(bundle, legacy['target'], 'sm8850-rt', describe)
            (bundle / 'oneios-driver.json').write_text(json.dumps(legacy))
            partial = dict(rt)
            partial.pop('runtime_id')
            (bundle / 'oneios-driver.json').write_text(json.dumps(partial))
            with self.assertRaises(ValueError):
                verify_manifest(bundle, partial['target'], 'sm8850-rt', describe)
            (bundle / 'oneios-driver.json').write_text(json.dumps(manifest))
            p = bundle / 'libvulkan_freedreno.dylib'
            p.write_bytes(p.read_bytes() + b'changed')
            with self.assertRaises(ValueError):
                verify_manifest(bundle, manifest['target'], manifest['profile'], describe)
            p.write_bytes(b'\x7fELF' + bytes([6]))
            with self.assertRaises(ValueError):
                describe_binaries(bundle, describe)
            p.unlink()
            p.symlink_to('NativeAdrenoMetal')
            with self.assertRaises(ValueError):
                binary_hashes(bundle)


if __name__ == '__main__':
    unittest.main()
