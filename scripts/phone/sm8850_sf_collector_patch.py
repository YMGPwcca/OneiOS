#!/usr/bin/env python3
"""Apply the reviewed AHB-aware SurfaceFlinger collector to a switch script.

The physical AHB1 archive selected the parent `OneiOS display#...` layer and
recorded 157 empty FrameTracker queries. The AHB helper creates a separate
`OneiOS write-only frame#...` child. This patch prefers that child, records the
raw OneiOS layer candidates, and makes a parent-only result explicitly
non-AHB evidence. It is idempotent and does not touch launch/recovery logic.
"""
from __future__ import annotations

OLD_PARENT_NAMES = r"""        sf_names=$(printf '%s\n' "$sf_list" | sed -E 's/^RequestedLayerState\{(OneiOS display( ?\(BLAST\))?(#[0-9]+)?) z=-?[0-9]+\}$/\1/')"""
OLD_CHILD_NAMES = r"""        sf_names=$(printf '%s\n' "$sf_list" | sed -E 's/^RequestedLayerState\{(OneiOS (display( ?\(BLAST\))?|write-only frame)(#[0-9]+)?) z=-?[0-9]+\}$/\1/')"""
NEW_NAMES = r"""        sf_names=$(printf '%s\n' "$sf_list" | sed -E 's/^RequestedLayerState\{(.*) z=-?[0-9]+\}$/\1/')"""
OLD_PARENT_SELECT = r"""        sf_layer=$(printf '%s\n' "$sf_names" | grep -E '^OneiOS display ?\(BLAST\)(#[0-9]+)?$')
        sf_count=$(printf '%s\n' "$sf_layer" | grep -c .)
        if [ "$sf_count" = 0 ]; then
            sf_layer=$(printf '%s\n' "$sf_names" | grep -E '^OneiOS display(#[0-9]+)?$')
            sf_count=$(printf '%s\n' "$sf_layer" | grep -c .)
        fi"""
OLD_CHILD_SELECT = r"""        sf_layer=$(printf '%s\n' "$sf_names" | grep -E '^OneiOS write-only frame(#[0-9]+)?$')
        sf_count=$(printf '%s\n' "$sf_layer" | grep -c .)
        if [ "$sf_count" = 0 ]; then
            sf_layer=$(printf '%s\n' "$sf_names" | grep -E '^OneiOS display ?\(BLAST\)(#[0-9]+)?$')
            sf_count=$(printf '%s\n' "$sf_layer" | grep -c .)
        fi
        if [ "$sf_count" = 0 ]; then
            sf_layer=$(printf '%s\n' "$sf_names" | grep -E '^OneiOS display(#[0-9]+)?$')
            sf_count=$(printf '%s\n' "$sf_layer" | grep -c .)
        fi"""
NEW_SELECT = r"""        # BEGIN SF_AHB_LAYER_SELECTION
        # Prefer the AHB helper's buffer-bearing child. The parent layer is
        # only a fallback and its empty FrameTracker rows are not AHB proof.
        sf_child=$(printf '%s\n' "$sf_names" | grep -E '^OneiOS write-only frame( ?\(BLAST\))?(#[0-9]+)?$')
        sf_child_count=$(printf '%s\n' "$sf_child" | grep -c .)
        sf_parent=$(printf '%s\n' "$sf_names" | grep -E '^OneiOS display( ?\(BLAST\))?(#[0-9]+)?$')
        sf_parent_count=$(printf '%s\n' "$sf_parent" | grep -c .)
        sf_layer=
        sf_selection=none
        sf_count=0
        if [ "$sf_child_count" -eq 1 ]; then
            sf_layer=$sf_child
            sf_selection=ahb_child
            sf_count=1
        elif [ "$sf_child_count" -gt 1 ]; then
            sf_selection=ambiguous_ahb_child
            sf_count=$sf_child_count
        elif [ "$sf_parent_count" -eq 1 ]; then
            sf_layer=$sf_parent
            sf_selection=parent_fallback
            sf_count=1
        elif [ "$sf_parent_count" -gt 1 ]; then
            sf_selection=ambiguous_parent
            sf_count=$sf_parent_count
        fi
        # END SF_AHB_LAYER_SELECTION"""
OLD_PROBE = r"""        printf 'SF_PROBE mono_s=%s list_rc=%s exact_matches=%s\n' "$sf_now" "$sf_list_rc" "$sf_count" >> "$sfout"
"""
NEW_PROBE = r"""        sf_candidates=$(printf '%s\n' "$sf_list" | grep -iF 'oneios' | head -n 16 | cut -c 1-240)
        if [ "$sf_candidates" != "$sf_last_candidates" ]; then
            if [ -n "$sf_candidates" ]; then
                printf '%s\n' "$sf_candidates" | sed 's/^/SF_LAYER_CANDIDATE /' >> "$sfout"
            else
                printf 'SF_LAYER_CANDIDATE NONE\n' >> "$sfout"
            fi
            sf_last_candidates=$sf_candidates
        fi
        printf 'SF_PROBE mono_s=%s list_rc=%s exact_matches=%s child_matches=%s parent_matches=%s selection=%s\n' \
            "$sf_now" "$sf_list_rc" "$sf_count" "$sf_child_count" "$sf_parent_count" "$sf_selection" >> "$sfout"
        if [ "$sf_selection" = parent_fallback ]; then
            printf 'SF_UNAVAILABLE reason=ahb_child_not_found rc=%s exact_matches=%s parent_layer=%s\n' \
                "$sf_list_rc" "$sf_parent_count" "$sf_layer" >> "$sfout"
        fi
"""


def patch_switch(text: str) -> str:
    if "BEGIN SF_AHB_LAYER_SELECTION" in text:
        return text
    if OLD_PARENT_NAMES in text:
        names_old = OLD_PARENT_NAMES
    elif OLD_CHILD_NAMES in text:
        names_old = OLD_CHILD_NAMES
    else:
        raise ValueError("collector layer names anchor is missing")
    if OLD_PARENT_SELECT in text:
        select_old = OLD_PARENT_SELECT
    elif OLD_CHILD_SELECT in text:
        select_old = OLD_CHILD_SELECT
    else:
        raise ValueError("collector layer selection anchor is missing")
    if OLD_PROBE not in text:
        raise ValueError("collector probe anchor is missing")
    text = text.replace(names_old, NEW_NAMES, 1)
    text = text.replace(select_old, NEW_SELECT, 1)
    text = text.replace(OLD_PROBE, NEW_PROBE, 1)
    init_old = "    sf_reason=state_ended\n    sf_i=0\n"
    init_new = "    sf_reason=state_ended\n    sf_last_candidates=\n    sf_i=0\n"
    if "sf_last_candidates=" not in text:
        if init_old not in text:
            raise ValueError("collector init anchor is missing")
        text = text.replace(init_old, init_new, 1)
    return text
