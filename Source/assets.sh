#!/bin/bash
# SPDX-FileCopyrightText: 2026 ReelMend contributors
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail
cd "$(dirname "$0")"
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
mkdir "$d/ReelMend.iconset"
swift Icon.swift "$d/master.png"
for s in 16 32 128 256 512; do
  sips -z "$s" "$s" "$d/master.png" --out "$d/ReelMend.iconset/icon_${s}x${s}.png" > /dev/null
  sips -z "$((s*2))" "$((s*2))" "$d/master.png" --out "$d/ReelMend.iconset/icon_${s}x${s}@2x.png" > /dev/null
done
iconutil -c icns "$d/ReelMend.iconset" -o ReelMend.icns
