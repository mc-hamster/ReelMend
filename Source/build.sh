#!/bin/bash
# SPDX-FileCopyrightText: 2026 ReelMend contributors
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail
cd "$(dirname "$0")"
out="${1:-../build}"
# Stage off synchronized storage so metadata added by a file provider is not signed.
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
app="$stage/ReelMend 2.0.app"
resources="$app/Contents/Resources"
helper="$app/Contents/Helpers/ffmpeg"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$resources/FFmpeg" "$out"

# A source-only rebuild creates the CLI with its own static libraries.
# The source ZIP also ships the verified helper to allow offline app builds with Xcode alone.
if [[ "${REBUILD_FFMPEG:-0}" == 1 || ! -f Vendor/Prebuilt/ffmpeg ]]; then
    bash Vendor/FFmpeg/build-helper.sh "$helper"
else
    (cd Vendor && shasum -a 256 -c Prebuilt/SHA256SUMS)
    install -m 755 Vendor/Prebuilt/ffmpeg "$helper"
fi
(cd Vendor/FFmpeg && shasum -a 256 -c SHA256SUMS)
# Copy only the reviewed upstream sources and their build and license files.
for file in BUILD.txt COPYING.LGPLv2.1 FFmpeg-LICENSE.md SHA256SUMS build-helper.sh dav1d-COPYING.txt \
    dav1d-1.5.5.tar.xz dav1d-1.5.5.tar.xz.asc ffmpeg-8.1.4.tar.xz ffmpeg-8.1.4.tar.xz.asc; do
    cp -X "Vendor/FFmpeg/$file" "$resources/FFmpeg/"
done
chmod 644 "$resources/FFmpeg/"*
bash check-helper.sh "$helper"

swiftc -Xcc -DACCELERATE_NEW_LAPACK -target arm64-apple-macos26.0 -O -whole-module-optimization -swift-version 6 -framework AVKit \
    Model.swift Tracking.swift VisualIndex.swift Matching.swift Reconstruction.swift ReferenceColor.swift ReferenceMatcher.swift SceneColor.swift BandScan.swift Neural.swift GPU.swift Media.swift Auto.swift \
    Studio.swift Editor.swift Wizard.swift ReelMend.swift -o "$app/Contents/MacOS/ReelMend"
cp -X Info.plist "$app/Contents/"
cp -X Restore.metal ReelMend.icns Credits.rtf "$resources/"
xcrun coremlcompiler compile Models/Detail.mlpackage "$resources/"
cp -X ../LICENSE THIRD-PARTY.txt Models/RealESRGAN-LICENSE.txt "$resources/"

identity="${SIGN_IDENTITY:--}"
signing=(--force --options runtime --sign "$identity")
if [[ "$identity" != "-" ]]; then signing+=(--timestamp); fi
# Sign nested code before the outer bundle, including for local ad-hoc builds.
codesign "${signing[@]}" --identifier local.reelmend.converter "$helper"
codesign "${signing[@]}" "$app"
codesign --verify --strict --deep "$app"
ditto -c -k --keepParent --norsrc --noextattr "$app" "$out/ReelMend.zip"
ditto --norsrc --noextattr "$app" "$out/ReelMend 2.0.app"
codesign --verify --deep "$out/ReelMend 2.0.app"
echo "Built $out/ReelMend 2.0.app"
