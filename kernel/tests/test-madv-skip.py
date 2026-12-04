#!/usr/bin/env python3
"""Model of kernel 0089's opt-in advisory madvise skip (oneios-madv-reusable-skip).

The C predicate in osfmk/vm/vm_map.c decides whether an advisory
MADV_FREE_REUSABLE / MADV_FREE call may return success without clearing
refmod. This model is the same decision; the test also pins the shipped
default (off) and the safety constants in the patch text, so an edit that
turns it on or changes a bound is caught without a kernel build.
"""

PAGE_SHIFT = 12  # 4 KiB pages (kernel/README.md, osfmk/mach/arm/vm_param.h PAGE_SHIFT_CONST)
MIB = 1 << 20
LIMIT_INFINITY = 0xFFFFFFFFFFFFFFFF
SKIP_MAX_BYTES = 4 * MIB
HEADROOM_PAGES = (1024 * MIB) >> PAGE_SHIFT


def should_skip(enabled, map_ok, pmap_is_kernel, has_ledger, bytes,
                available_pages, limit, balance):
    if not enabled:
        return False
    if not map_ok or pmap_is_kernel or not has_ledger:
        return False
    if bytes == 0 or bytes > SKIP_MAX_BYTES:
        return False
    if available_pages < HEADROOM_PAGES:
        return False
    if limit is not None and 0 < limit < LIMIT_INFINITY:
        if balance < 0 or balance + bytes >= limit // 2:
            return False
    return True


def check(name, got, want):
    assert got == want, f"{name}: got {got}, want {want}"


def main():
    on = dict(enabled=1, map_ok=True, pmap_is_kernel=False, has_ledger=True,
              bytes=64 * 1024, available_pages=2 * 1024 * 1024,
              limit=4 * 1024 * MIB, balance=256 * MIB)
    check("enabled/headroom", should_skip(**on), True)
    check("default off", should_skip(**{**on, "enabled": 0}), False)
    check("kernel pmap", should_skip(**{**on, "pmap_is_kernel": True}), False)
    check("no pmap/ledger", should_skip(**{**on, "has_ledger": False}), False)
    check("zero bytes", should_skip(**{**on, "bytes": 0}), False)
    check("over 4 MiB", should_skip(**{**on, "bytes": SKIP_MAX_BYTES + 1}), False)
    check("exactly 4 MiB", should_skip(**{**on, "bytes": SKIP_MAX_BYTES}), True)
    check("just under 1 GiB headroom",
          should_skip(**{**on, "available_pages": HEADROOM_PAGES - 1}), False)
    check("at 1 GiB headroom",
          should_skip(**{**on, "available_pages": HEADROOM_PAGES}), True)
    check("negative balance", should_skip(**{**on, "balance": -1}), False)
    check("at half the limit",
          should_skip(**{**on, "balance": on["limit"] // 2 - 1, "bytes": 1}), False)
    check("half limit minus bytes",
          should_skip(**{**on, "balance": on["limit"] // 2 - 2, "bytes": 1}), True)
    check("unlimited ledger", should_skip(**{**on, "limit": LIMIT_INFINITY}), True)
    check("no limit", should_skip(**{**on, "limit": None}), True)

    # The shipped patch: opt-in, the same bounds, a lock-free ledger read,
    # and no reusable-page success accounting on the skipped path.
    from pathlib import Path
    patch = (Path(__file__).resolve().parents[1]
             / "patches/oneios-hosted/0089-madvise-reusable-skip.patch").read_text()
    assert '"oneios-madv-reusable-skip", 0)' in patch, "0089 must default to off"
    assert "bytes > (4ULL << 20)" in patch
    assert "memorystatus_available_pages < ((1024ULL << 20) >> PAGE_SHIFT)" in patch
    assert "LEO_NO_SETTLE, &bal)" in patch
    assert "LEO_SETTLE, &bal)" not in patch
    assert "reusable_pages_success++" not in patch
    assert "map->pmap == kernel_pmap" in patch
    print(f"MADV_SKIP_MODEL=PASS checks=15 headroom_pages={HEADROOM_PAGES}")


if __name__ == "__main__":
    main()
