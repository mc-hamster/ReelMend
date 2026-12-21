#!/bin/bash
# SPDX-FileCopyrightText: 2026 ReelMend contributors
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail
bin="$1"
/usr/bin/lipo -verify_arch arm64 "$bin"
# Static FFmpeg and dav1d, with only macOS system libraries dynamically loaded.
bad=$(/usr/bin/otool -L "$bin" | awk 'NR>1 && $1!~/^\/System\/Library\// && $1!~/^\/usr\/lib\// {print $1}')
if [[ -n "$bad" ]]; then echo "Non-system dependency: $bad" >&2; exit 1; fi
export PATH=/usr/bin:/bin
"$bin" -hide_banner -version > /dev/null
protocols=$("$bin" -v error -protocols | awk 'NF && !/^(Input|Output|Supported file protocols)/ {print $1}' | sort -u)
[[ "$protocols" == file ]] || { echo "Unexpected protocols: $protocols" >&2; exit 1; }
license=$("$bin" -hide_banner -L 2>&1)
[[ "$license" == *"Lesser General Public License"* && "$license" == *"2.1"* ]] || { echo "Unexpected FFmpeg license" >&2; exit 1; }
encoders=$("$bin" -v error -encoders)
decoders=$("$bin" -v error -decoders)
[[ "$encoders" == *h264_videotoolbox* && "$encoders" == *aac* && "$decoders" == *libdav1d* && "$decoders" == *ac3* ]]
echo "Verified arm64 helper, local file protocol, LGPL build and Apple system dependencies."
