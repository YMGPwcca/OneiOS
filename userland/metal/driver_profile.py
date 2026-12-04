"""Build-time GPU profile selection; never selects or loads a live driver."""
from pathlib import Path
import hashlib
import json

PROFILES = ('baseline', 'sm8850-interactive', 'sm8850-rt')
RT_UPSTREAM = 'dd4386907925bf261b6e4a768b26428dde49d925'
RT_PIN = '89fb4207967f7a354d3ae96b9d5f09d3ba852ad4'

# The overlay manifest is the single source of the patch names, digests and the id of
# the resulting patched translator. build.sh reads the same file, so the two cannot drift.
RT_OVERLAY_DIR = Path(__file__).resolve().parent / 'rt-overlay'


def _read_overlay_manifest():
    runtime_id = None
    patches = []
    digests = []
    for line in (RT_OVERLAY_DIR / 'overlays.sha256').read_text().splitlines():
        if line.startswith('# runtime-id='):
            runtime_id = line.split('=', 1)[1].strip()
        elif line.strip() and not line.startswith('#'):
            digest, name = line.split()
            patches.append(name)
            digests.append(digest)
    if runtime_id is None or not patches:
        raise ValueError('RT overlay manifest is incomplete')
    return runtime_id, tuple(patches), tuple(digests)


RT_RUNTIME_ID, RT_PATCHES, RT_PATCH_SHA256 = _read_overlay_manifest()

# Exact SHA-256 of a previously admitted pre-overlay RT driver manifest. A manifest without
# overlay fields is admitted only when its bytes are one of these; otherwise a newly built
# no-overlay driver could claim the legacy exception. Empty until a historical manifest is
# checked in: compatibility is disabled rather than guessed.
LEGACY_RT_MANIFEST_SHA256 = ()
# 0103 is deliberately excluded: the pinned Droid-VM 0019 already supplies
# METAL2VULKAN_BLOCK_MIB and its block_bytes implementation.
SHADER_PATCHES = ('0101-large-indexed-constants-to-blob.patch',
                  '0102-blob-constant-gep-pointers.patch')
MESA_PATCHES = ('a8xx-lrz-end-pass-reset.patch',
                'turnip-a8xx-no-fs-tex-prefetch.patch',
                'turnip-a8xx-bindless-invalidate.patch')
BINARIES = {'NativeAdrenoMetal': 8, 'libvulkan_freedreno.dylib': 6}


def bundle_member_mode(relative_path):
    """Guest modes are a packaging contract, not the host filesystem's mode."""
    return 0o755 if relative_path in BINARIES else 0o644


def rt_patch_names():
    return RT_PATCHES


def patch_names(profile):
    if profile not in PROFILES:
        raise ValueError('unknown Metal profile: ' + profile)
    return SHADER_PATCHES if profile == 'sm8850-interactive' else ()


def mesa_patch_names(profile):
    patch_names(profile)
    return MESA_PATCHES if profile == 'sm8850-interactive' else ()


def replace_once(text, old, new):
    if text.count(old) != 1:
        raise ValueError('pinned source anchor missing or ambiguous: ' + old)
    return text.replace(old, new, 1)


def stage_bridge(text, profile):
    """The upstream Python builder uses an explicit PATCHES list, not globbing."""
    names = patch_names(profile)
    if profile == 'sm8850-rt':
        raise ValueError('RT requires its own frontend and bridge builder')
    anchor = '\n\ndef git_tree(*steps):'
    rows = ''.join("PATCHES.append(ROOT / 'patches/metal2vulkan/9" + name + "')\n"
                   for name in names)
    rows += "PATCHES.append(ROOT / 'patches/metal2vulkan/trace-metal-vulkan-init.patch')\n"
    return replace_once(text, anchor, '\n\n' + rows + anchor)


def stage_frontend(text, profile):
    """Keep pressure handling live; retain idle pools longer in UI processes."""
    if not patch_names(profile):
        return text
    text = replace_once(text,
        '  dispatch_source_t source=dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE',
        '  static dispatch_source_t source;\n  source=dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE')
    text = replace_once(text,
        '  dispatch_source_t timer=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER',
        '  static dispatch_source_t timer;\n  timer=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER')
    text = replace_once(text,
        '  dispatch_source_set_timer(timer,dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC),2*NSEC_PER_SEC,250*NSEC_PER_MSEC);\n'
        '  dispatch_source_set_event_handler(timer,^{if(gDevice)gTrimmedBlocks+=nmb_device_trim_memory(gDevice,2000);});',
        '  // Process-lifetime ARC owner; memory pressure still trims immediately.\n'
        '  const char *name=getprogname();\n'
        '  const bool ui=name && (!strcmp(name,"backboardd") || !strcmp(name,"SpringBoard"));\n'
        '  const uint32_t idleMs=ui ? 5000 : 2000;\n'
        '  dispatch_source_set_timer(timer,dispatch_time(DISPATCH_TIME_NOW,idleMs*NSEC_PER_MSEC),idleMs*NSEC_PER_MSEC,250*NSEC_PER_MSEC);\n'
        '  dispatch_source_set_event_handler(timer,^{if(gDevice)gTrimmedBlocks+=nmb_device_trim_memory(gDevice,idleMs);});')
    return text


def binary_hashes(bundle):
    bundle = Path(bundle)
    result = {}
    for name in BINARIES:
        p = bundle / name
        if p.is_symlink() or not p.is_file():
            raise ValueError('missing regular bundle binary: ' + name)
        result[name] = hashlib.sha256(p.read_bytes()).hexdigest()
    return result


def describe_binaries(bundle, describe):
    """Check the guest format, not ELF Android/Linux driver packages."""
    hashes = binary_hashes(bundle)
    out = {}
    for name, kind in BINARIES.items():
        data = (Path(bundle) / name).read_bytes()
        if data[:4] != b'\xcf\xfa\xed\xfe':
            raise ValueError('driver must be a thin Mach-O: ' + name)
        infos = describe(data)
        if len(infos) != 1:
            raise ValueError('driver must have exactly one slice: ' + name)
        info = infos[0]
        if (info['arch'], info['platform'], info['filetype'], info['page_size']) != ('arm64e', 'ios', kind, 4096):
            raise ValueError('incompatible iOS driver binary: ' + name)
        if hashlib.sha256(data).hexdigest() != hashes[name]:
            raise ValueError('driver changed during inspection: ' + name)
        out[name] = dict(info, bytes=len(data), sha256=hashes[name])
    return out


def verify_manifest(bundle, target, profile, describe):
    bundle = Path(bundle)
    patch_names(profile)
    p = bundle / 'oneios-driver.json'
    if p.is_symlink() or not p.is_file():
        raise ValueError('missing driver manifest; run finish after plugin')
    record = json.loads(p.read_text())
    if (record.get('schema'), record.get('target'), record.get('profile'), record.get('transport')) != (1, target, profile, 'darwin-virtgpu-drm'):
        raise ValueError('driver manifest target/profile mismatch')
    if record.get('local_shader_patches') != list(patch_names(profile)) or record.get('local_mesa_patches') != list(mesa_patch_names(profile)):
        raise ValueError('driver manifest patch profile mismatch')
    if profile == 'sm8850-rt':
        if (record.get('runtime'), record.get('upstream'), record.get('runtime_pin')) != ('rt', RT_UPSTREAM, RT_PIN):
            raise ValueError('RT source identity mismatch')
        overlays = record.get('local_rt_patches')
        if overlays is None:
            # A pre-overlay admitted/prepared driver: it makes no overlay claim, but it must be
            # the exact historical artifact, not a new no-overlay build taking the exception.
            if 'local_rt_patch_sha256' in record or 'runtime_id' in record:
                raise ValueError('RT overlay identity is partial')
            digest = hashlib.sha256(p.read_bytes()).hexdigest()
            if digest not in LEGACY_RT_MANIFEST_SHA256:
                raise ValueError('legacy RT manifest is not a pinned historical artifact')
        elif (record.get('runtime_id') != RT_RUNTIME_ID or
              overlays != list(RT_PATCHES) or
              record.get('local_rt_patch_sha256') != list(RT_PATCH_SHA256)):
            raise ValueError('RT overlay identity mismatch')
    if record.get('files') != describe_binaries(bundle, describe):
        raise ValueError('driver manifest binary mismatch')
    return record
