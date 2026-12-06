#!/bin/bash
# Build a self-contained scrcpy bundle (client + matching scrcpy-server + LGPL dylibs)
# for embedding inside Paneo.app/Contents/Helpers/scrcpy/.
#
# Output: .build/scrcpy-bundle/<arch>/
#   scrcpy
#   scrcpy-server
#   paneo-scrcpy.json
#   NOTICE.txt
#   lib/*.dylib
#
# To update scrcpy later, bump SCRCPY_REF (and SCRCPY_VERSION / SCRCPY_PREBUILT_SERVER_URL).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ARCH="${ARCH:-$(uname -m)}"
SCRCPY_REPO="${SCRCPY_REPO:-https://github.com/Genymobile/scrcpy.git}"
# Upstream dev commit with HiDPI --flex-display (physical pixels) and server fixes.
SCRCPY_REF="${SCRCPY_REF:-51845a1a12c68aba8a64c72cd0ea9ca5c0fd1da4}"
SCRCPY_VERSION="${SCRCPY_VERSION:-5.0.1-dev}"
SCRCPY_PREBUILT_SERVER_URL="${SCRCPY_PREBUILT_SERVER_URL:-https://github.com/Genymobile/scrcpy/releases/download/v5.0.1/scrcpy-server-v5.0.1}"

FFMPEG_VERSION="${FFMPEG_VERSION:-7.1.1}"
FFMPEG_URL="https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VERSION}.tar.xz"

CACHE="$ROOT/.build/scrcpy-cache"
OUT="$ROOT/.build/scrcpy-bundle/$ARCH"
FFMPEG_PREFIX="$CACHE/ffmpeg-${FFMPEG_VERSION}-install-${ARCH}"
SCRCPY_SRC="$CACHE/scrcpy-src"
SCRCPY_BUILD="$CACHE/scrcpy-build-${ARCH}"

mkdir -p "$CACHE" "$OUT/lib"

for tool in git curl meson ninja pkg-config otool install_name_tool; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "Missing required build tool: $tool" >&2
        echo "Install with: brew install meson ninja pkg-config" >&2
        exit 1
    fi
done

# 1. Build lean LGPL FFmpeg (decoders + VideoToolbox + scrcpy record muxers only, no GPL codecs).
if [ ! -f "$FFMPEG_PREFIX/lib/pkgconfig/libavcodec.pc" ]; then
    echo "==> Building lean LGPL FFmpeg ${FFMPEG_VERSION} (${ARCH})..."
    FFMPEG_TAR="$CACHE/ffmpeg-${FFMPEG_VERSION}.tar.xz"
    FFMPEG_SRC="$CACHE/ffmpeg-${FFMPEG_VERSION}"
    if [ ! -f "$FFMPEG_TAR" ]; then
        curl -fL "$FFMPEG_URL" -o "$FFMPEG_TAR.tmp"
        mv "$FFMPEG_TAR.tmp" "$FFMPEG_TAR"
    fi
    rm -rf "$FFMPEG_SRC"
    tar -xf "$FFMPEG_TAR" -C "$CACHE"
    mkdir -p "$FFMPEG_PREFIX"
    (
        cd "$FFMPEG_SRC"
        ./configure \
            --prefix="$FFMPEG_PREFIX" \
            --arch="$ARCH" \
            --enable-shared --disable-static \
            --disable-programs --disable-doc \
            --disable-debug --disable-avdevice --disable-swscale --disable-avfilter \
            --disable-network --disable-autodetect \
            --enable-videotoolbox --enable-zlib \
            --disable-everything \
            --enable-protocol=file \
            --enable-decoder=h264,hevc,av1,vp8,vp9,opus,aac,flac,pcm_s16le \
            --enable-hwaccel=h264_videotoolbox,hevc_videotoolbox,av1_videotoolbox,vp9_videotoolbox \
            --enable-parser=h264,hevc,av1,vp8,vp9,opus,aac,flac \
            --enable-muxer=mp4,matroska,opus,flac,wav \
            --enable-bsf=extract_extradata,h264_mp4toannexb,hevc_mp4toannexb \
            --extra-cflags="-mmacosx-version-min=13.0" \
            --extra-ldflags="-mmacosx-version-min=13.0"
        make -j"$(sysctl -n hw.ncpu)"
        make install
    )
    rm -rf "$FFMPEG_SRC"
fi

# 2. Fetch pinned Genymobile/scrcpy source.
if [ ! -d "$SCRCPY_SRC/.git" ]; then
    echo "==> Cloning scrcpy..."
    git clone --no-checkout "$SCRCPY_REPO" "$SCRCPY_SRC"
fi
if ! git -C "$SCRCPY_SRC" cat-file -e "${SCRCPY_REF}^{commit}" 2>/dev/null; then
    echo "==> Fetching scrcpy commit ${SCRCPY_REF}..."
    git -C "$SCRCPY_SRC" fetch --depth=1 origin "$SCRCPY_REF" || git -C "$SCRCPY_SRC" fetch origin
fi
git -C "$SCRCPY_SRC" checkout --force "$SCRCPY_REF"

# Apply Paneo’s optional input mapping and live capture adapters to the pinned client.
python3 "$ROOT/tools/scrcpy/apply_shortcuts.py" "$SCRCPY_SRC"
python3 "$ROOT/tools/scrcpy/apply_capture.py" "$SCRCPY_SRC"

# 3. Obtain matching scrcpy-server (build from source if Android SDK + Java exist, else fallback).
SERVER_OUT="$OUT/scrcpy-server"
ANDROID_SDK="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Library/Android/sdk}}"
BUILT_SERVER=""
if [ -z "${SCRCPY_USE_PREBUILT_SERVER:-}" ] && [ -d "$ANDROID_SDK" ] && command -v java >/dev/null 2>&1; then
    echo "==> Building scrcpy-server from source (commit ${SCRCPY_REF:0:8})..."
    if (cd "$SCRCPY_SRC" && ANDROID_HOME="$ANDROID_SDK" ANDROID_SDK_ROOT="$ANDROID_SDK" ./gradlew :server:assembleRelease --no-daemon); then
        APK="$SCRCPY_SRC/server/build/outputs/apk/release/server-release-unsigned.apk"
        if [ -f "$APK" ]; then
            cp "$APK" "$SERVER_OUT"
            BUILT_SERVER="source"
        fi
    else
        echo "Warning: Gradle scrcpy-server build failed; falling back to prebuilt server." >&2
    fi
fi
if [ -z "$BUILT_SERVER" ]; then
    echo "==> Using prebuilt scrcpy-server..."
    LOCAL_SERVER="/opt/homebrew/share/scrcpy/scrcpy-server"
    if [ -f "$LOCAL_SERVER" ]; then
        cp "$LOCAL_SERVER" "$SERVER_OUT"
    else
        curl -fL "$SCRCPY_PREBUILT_SERVER_URL" -o "$SERVER_OUT.tmp"
        mv "$SERVER_OUT.tmp" "$SERVER_OUT"
    fi
fi

# 4. Build scrcpy client binary against our lean LGPL FFmpeg + SDL3 + libusb.
echo "==> Building scrcpy client (${ARCH})..."
rm -rf "$SCRCPY_BUILD"
HOMEBREW_PREFIX="${HOMEBREW_PREFIX:-$(brew --prefix)}"
export PKG_CONFIG_PATH="$FFMPEG_PREFIX/lib/pkgconfig:$HOMEBREW_PREFIX/opt/sdl3/lib/pkgconfig:$HOMEBREW_PREFIX/opt/libusb/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"

meson setup "$SCRCPY_BUILD" "$SCRCPY_SRC" \
    --buildtype=release \
    --strip \
    -Db_lto=true \
    -Dcompile_server=false \
    -Dprebuilt_server="$SERVER_OUT"
ninja -C "$SCRCPY_BUILD"

cp "$SCRCPY_BUILD/app/scrcpy" "$OUT/scrcpy"
chmod 755 "$OUT/scrcpy"

# 5. Bundle all non-system transitive dylibs and rewrite install names to @loader_path.
echo "==> Bundling dynamic libraries..."
rm -rf "$OUT/lib"
mkdir -p "$OUT/lib"

python3 - "$OUT/scrcpy" "$OUT/lib" <<'PY'
import os, shutil, subprocess, sys

binary = sys.argv[1]
lib_dir = sys.argv[2]

def linked_deps(path):
    out = subprocess.check_output(["otool", "-L", path], text=True)
    deps = []
    for line in out.splitlines()[1:]:
        dep = line.strip().split(" (", 1)[0]
        if dep and not dep.startswith(("/System/", "/usr/lib/", "@")):
            deps.append(dep)
    return deps

def resolve_dep(dep, loader_path):
    if os.path.isabs(dep) and os.path.exists(dep):
        return dep
    # Handle @rpath if ever encountered
    if dep.startswith("@rpath/"):
        name = dep[len("@rpath/"):]
        for candidate_dir in [os.path.dirname(loader_path)]:
            cand = os.path.join(candidate_dir, name)
            if os.path.exists(cand):
                return cand
    raise RuntimeError(f"Unresolved dependency {dep} from {loader_path}")

# Map original dep string -> (canonical basename, real source path)
copied = {}  # basename -> real source path
queue = [(binary, True)]

while queue:
    target_path, is_main = queue.pop(0)
    deps = linked_deps(target_path)
    for dep in deps:
        src = resolve_dep(dep, target_path)
        real_src = os.path.realpath(src)
        name = os.path.basename(dep)
        dest = os.path.join(lib_dir, name)
        if name not in copied:
            shutil.copy2(real_src, dest)
            os.chmod(dest, 0o755)
            copied[name] = real_src
            subprocess.check_call(["install_name_tool", "-id", f"@loader_path/{name}", dest])
            queue.append((dest, False))
        new_ref = f"@loader_path/lib/{name}" if is_main else f"@loader_path/{name}"
        subprocess.check_call(["install_name_tool", "-change", dep, new_ref, target_path])

# Verify zero external non-system dependencies remain.
for path in [binary] + [os.path.join(lib_dir, n) for n in sorted(copied)]:
    leftovers = linked_deps(path)
    if leftovers:
        raise RuntimeError(f"External dependencies remain in {path}: {leftovers}")
    subprocess.check_call(["codesign", "--force", "-s", "-", path],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

total_mb = (os.path.getsize(binary) + sum(os.path.getsize(os.path.join(lib_dir, n)) for n in copied)) / (1024 * 1024)
print(f"Bundled {len(copied)} dylibs ({total_mb:.1f} MB total including scrcpy binary):")
for n in sorted(copied):
    sz = os.path.getsize(os.path.join(lib_dir, n)) / (1024 * 1024)
    print(f"  {sz:5.2f} MB  {n}")
PY

cat > "$OUT/paneo-scrcpy.json" <<EOF
{
  "version": "${SCRCPY_VERSION}",
  "commit": "${SCRCPY_REF}",
  "arch": "${ARCH}",
  "hiDPIFlex": true,
  "shortcutMapping": 1,
  "liveCapture": 1,
  "nativeTitleBar": 1
}
EOF

cat > "$OUT/NOTICE.txt" <<EOF
Bundled scrcpy and runtime libraries

- scrcpy (${SCRCPY_VERSION}, commit ${SCRCPY_REF})
  https://github.com/Genymobile/scrcpy
  License: Apache License 2.0
  Includes Paneo’s optional keyboard mapping adapter (tools/scrcpy/).

- FFmpeg (${FFMPEG_VERSION}, LGPL build without GPL components)
  https://ffmpeg.org/
  License: GNU Lesser General Public License v2.1 or later

- SDL3
  https://libsdl.org/
  License: zlib License

- libusb
  https://libusb.info/
  License: GNU Lesser General Public License v2.1 or later
EOF

# Quick self-test of the standalone bundle (including symlink invocation, matching Paneo's Dock wrapper).
"$OUT/scrcpy" --version
TMP_LINK="$(mktemp -d "${TMPDIR:-/tmp}/paneo-scrcpy-check.XXXXXX")"
trap 'rm -rf "$TMP_LINK"' EXIT
ln -s "$OUT/scrcpy" "$TMP_LINK/scrcpy"
"$TMP_LINK/scrcpy" --version >/dev/null
echo "==> Bundled scrcpy ready at: $OUT"
