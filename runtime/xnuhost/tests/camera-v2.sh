#!/bin/sh
# SPDX-License-Identifier: MIT
# Offline Linux wire-model regression tests.
set -eu
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
dir=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
"${CC:-cc}" -std=c11 -O2 -Wall -Wextra -Werror "$dir/camera_v2_transport.c" -o "$tmp/camera-v2"
"$tmp/camera-v2"
