#!/bin/bash
# Build the independent local-file converter from the two upstream source archives.
set -euo pipefail
[[ $# == 1 ]] || { echo "Usage: bash build-helper.sh /path/to/ffmpeg" >&2; exit 64; }
result="$1"
[[ "$result" = /* ]] || result="$PWD/$result"
[[ "$(/usr/bin/uname -m)" = arm64 ]] || { echo "Use an Apple silicon build host." >&2; exit 1; }
cd "$(dirname "$0")"
source_dir="$PWD"
/usr/bin/shasum -a 256 -c SHA256SUMS
for tool in meson ninja pkg-config; do
    command -v "$tool" >/dev/null || { echo "Building the helper from source requires $tool." >&2; exit 1; }
done
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
export MACOSX_DEPLOYMENT_TARGET=26.0
export SDKROOT="$(/usr/bin/xcrun --sdk macosx --show-sdk-path)"
export CC=/usr/bin/clang
export LC_ALL=C
unset CPATH LIBRARY_PATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH CPPFLAGS CFLAGS LDFLAGS PKG_CONFIG_PATH DYLD_LIBRARY_PATH
# Only dav1d built below can be found by pkg-config.
export PKG_CONFIG_LIBDIR="$scratch/local/lib/pkgconfig"
jobs="${JOBS:-8}"
cd "$scratch"
tar -xf "$source_dir/dav1d-1.5.5.tar.xz"
tar -xf "$source_dir/ffmpeg-8.1.4.tar.xz"
meson setup --prefix="$scratch/local" --libdir=lib --default-library=static --buildtype=release \
    --wrap-mode=nodownload -Denable_tools=false -Denable_examples=false -Denable_tests=false \
    -Denable_docs=false dav1d-out dav1d-1.5.5
ninja -C dav1d-out -j "$jobs" install
[[ "$(pkg-config --modversion dav1d)" == 1.5.5 ]]
cd ffmpeg-8.1.4
./configure --target-os=darwin --arch=arm64 --cc=clang --disable-autodetect \
    --disable-shared --enable-static --disable-gpl --disable-nonfree --disable-version3 \
    --disable-network --disable-avdevice --disable-debug --disable-doc \
    --disable-programs --enable-ffmpeg --disable-protocols --enable-protocol=file \
    --disable-demuxers --enable-demuxer=matroska,avi,mov,mpegps,mpegts,asf,asf_o,flv,mxf,dv,ogg \
    --disable-muxers --enable-muxer=mp4 --disable-encoders --enable-encoder=aac,h264_videotoolbox \
    --disable-filters --enable-filter=scale,format,aresample,pad,setsar,fps,setpts,asetpts \
    --enable-videotoolbox --enable-audiotoolbox --enable-zlib --enable-bzlib --enable-iconv --extra-libs=-liconv \
    --enable-libdav1d --pkg-config-flags=--static --extra-cflags=-mmacosx-version-min=26.0 \
    --extra-ldflags=-mmacosx-version-min=26.0
for flag in CONFIG_GPL CONFIG_NONFREE CONFIG_VERSION3 CONFIG_NETWORK; do
    grep -q "^#define $flag 0$" config.h || { echo "Unexpected flag: $flag" >&2; exit 1; }
done
for flag in CONFIG_FILE_PROTOCOL CONFIG_MATROSKA_DEMUXER CONFIG_LIBDAV1D_DECODER CONFIG_H264_VIDEOTOOLBOX_ENCODER CONFIG_AAC_ENCODER CONFIG_MP4_MUXER CONFIG_PAD_FILTER CONFIG_SCALE_FILTER; do
    grep -q "^#define $flag 1$" config_components.h || { echo "Missing component: $flag" >&2; exit 1; }
done
/usr/bin/make -j "$jobs" ffmpeg
/usr/bin/install -m 755 ffmpeg "$result"
/usr/bin/codesign --force --sign - "$result"
