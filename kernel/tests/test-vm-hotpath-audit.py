#!/usr/bin/env python3
"""Read-only post-series audit. This is wiring evidence, not a boot test."""
from pathlib import Path
import sys
import re
root=Path(sys.argv[1])
p=(root/"osfmk/arm64/hosted/hosted_pmap.h").read_text()
u=(root/"osfmk/arm64/hosted/hosted_user.c").read_text()
s=(root/"osfmk/arm64/hosted/hosted_smp.c").read_text()
m=(root/"osfmk/arm64/machine_routines.c").read_text()
a=(root/"bsd/dev/arm/systemcalls.c").read_text()
assert len(re.findall(r"\bHPC\(task_map,",p))==2
assert len(re.findall(r"\bHPC\(task_unmap,",p))==1
assert "hosted_own_presence_skip(true" in p
assert "hosted_task_unmap_locked(pmap, va, end - va, true);" in p
assert "hosted_task_unmap_locked(user, va, end - va, false);" in p
assert "hosted_presence_mark" in p and "hosted_presence_forget(" not in p
assert "pte_to_pa(before) != pte_to_pa(after)" in p
assert "hosted_pte_prot(before, true) & ~hosted_pte_prot(after, true)" in p
assert "arm_fast_fault(pmap," in p and "hosted_user_fill_soft(pmap, va, access, NULL)" in p
assert "hosted_user_fill_trap(thread->machine.hosted_pmap" in u
assert "TRR_FAULT_NONE" in u and "hosted_cpu_diag_report();" in u
assert "hosted_cpu_init_completed_first()" in m and "hosted_cpu_booted(processor);" in m
assert "hosted_edge_e_to_p" in s and "sched_edge_matrix_set" in s
assert "oneios-madvise-window:" in a and "oneios-mach-timeout-window:" in a
print("VM_HOTPATH_PATCHED_SOURCE_AUDIT=PASS")
