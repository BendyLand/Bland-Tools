#!/usr/bin/env bash
# scripts/build.sh - Cross-platform space-optimized builder for blandtools and its child tools.
#
# Rebuilds each child project (blcap, blconv, bldiff, blfmt, blmake, blmath)
# for the target platform with size-optimization & symbol stripping, builds the
# host packer and target orchestrator stub, and packs all subtools into a single
# self-contained executable (plus optional .tar.gz release archive).

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

TOOLCHAIN_ROOT="${BLANDTOOLS_TOOLCHAIN_DIR:-$HOME/.local/lib/blandtools-toolchains}"
# Prepend in reverse priority order so $TOOLCHAIN_ROOT/{odin,zig,llvm-mingw} take highest precedence
for tc_path in \
    "$HOME/.local/share/bolt/bin" \
    "${CARGO_HOME:-$HOME/.cargo}/bin" \
    "$HOME/.local/bin" \
    "$TOOLCHAIN_ROOT/llvm-mingw/bin" \
    "$TOOLCHAIN_ROOT/zig" \
    "$TOOLCHAIN_ROOT/odin"; do
    if [ -d "$tc_path" ]; then
        export PATH="$tc_path:$PATH"
    fi
done

ZIG_BIN="$(command -v zig || true)"
if [ -x "$TOOLCHAIN_ROOT/zig/zig" ]; then
    ZIG_BIN="$TOOLCHAIN_ROOT/zig/zig"
fi

mkdir -p "$ROOT_DIR/build/tmp" "$ROOT_DIR/build/.zig-cache"
export TMPDIR="$ROOT_DIR/build/tmp"
export ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-$ROOT_DIR/build/.zig-cache}"
unset ZIG_LOCAL_CACHE_DIR
if [ ! -w "${XDG_CACHE_HOME:-$HOME/.cache}" ]; then
    mkdir -p "$ROOT_DIR/build/.xdg-cache"
    export XDG_CACHE_HOME="$ROOT_DIR/build/.xdg-cache"
fi

detect_host_os() {
    case "$(uname -s)" in
        Linux*)               echo "linux" ;;
        Darwin*)              echo "macos" ;;
        FreeBSD*)             echo "freebsd" ;;
        MINGW*|MSYS*|CYGWIN*) echo "windows" ;;
        *)                    echo "linux" ;;
    esac
}

detect_host_arch() {
    case "$(uname -m)" in
        x86_64|amd64)         echo "x86_64" ;;
        aarch64|arm64)        echo "arm64" ;;
        *)                    echo "x86_64" ;;
    esac
}

HOST_OS="$(detect_host_os)"
HOST_ARCH="$(detect_host_arch)"
HOST_PLATFORM="${HOST_OS}-${HOST_ARCH}"

TARGET_PLATFORM="${PLATFORM:-$HOST_PLATFORM}"
SELECTED_TOOLS="${TOOLS:-blcap blconv bldiff blfmt blmake blmath}"
CODEC="${CODEC:-auto}"
EMBED_MODE="${EMBED_MODE:-auto}" # auto | trailer | section
SKIP_SUBTOOLS=0
SKIP_MISSING=0
PRUNE_CARGO=0
PACKAGE_TGZ_DIR=""

print_usage() {
    cat <<EOF
Usage: ./scripts/build.sh [options]

Options:
  --platform <os>-<arch>   Target platform (default: ${HOST_PLATFORM})
                           Supported: linux-x86_64, linux-arm64,
                                      macos-x86_64, macos-arm64,
                                      windows-x86_64, windows-arm64,
                                      freebsd-x86_64
  --tools "<list>"         Space-separated subset of tools to bundle
                           (default: "blcap blconv bldiff blfmt blmake blmath")
  --codec <codec>          Compression codec: auto (default), xz, deflate, raw
  --embed-section          Compile payload into C section instead of trailer
  --orchestrator-only      Repack already-staged subtools without rebuilding them
  --skip-unavailable       Skip subtools missing cross-compile system libs
  --package-tgz <dir>      Package output binary into <dir>/blandtools-<platform>.tar.gz
  --prune-cargo            Clean per-target Cargo intermediates after staging
  -h, --help               Show this help message
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --platform)          TARGET_PLATFORM="${2:?missing value}"; shift 2 ;;
        --tools)             SELECTED_TOOLS="${2:?missing value}"; shift 2 ;;
        --codec)             CODEC="${2:?missing value}"; shift 2 ;;
        --embed-section)     EMBED_MODE="section"; shift ;;
        --orchestrator-only) SKIP_SUBTOOLS=1; shift ;;
        --skip-unavailable)  SKIP_MISSING=1; shift ;;
        --package-tgz)       PACKAGE_TGZ_DIR="${2:?missing directory}"; shift 2 ;;
        --prune-cargo)       PRUNE_CARGO=1; shift ;;
        -h|--help)           print_usage; exit 0 ;;
        *)
            echo "error: unknown option '$1'" >&2
            print_usage >&2
            exit 1
            ;;
    esac
done

TARGET_OS="${TARGET_PLATFORM%%-*}"
TARGET_ARCH="${TARGET_PLATFORM#*-}"

case "$TARGET_OS" in
    darwin|osx) TARGET_OS="macos" ;;
    win32|win64) TARGET_OS="windows" ;;
esac
case "$TARGET_ARCH" in
    amd64) TARGET_ARCH="x86_64" ;;
    aarch64) TARGET_ARCH="arm64" ;;
esac
TARGET_PLATFORM="${TARGET_OS}-${TARGET_ARCH}"

IS_CROSS=0
if [ "$TARGET_PLATFORM" != "$HOST_PLATFORM" ]; then
    IS_CROSS=1
fi

HOST_CC="${HOST_CC:-$(command -v gcc || command -v clang || command -v cc)}"
HOST_CXX="${HOST_CXX:-$(command -v g++ || command -v clang++ || command -v c++)}"

BUILD_DIR="$ROOT_DIR/build/$TARGET_PLATFORM"
STAGE_DIR="$BUILD_DIR/stage"
WRAP_DIR="$BUILD_DIR/wrappers"
SHIM_INC="$BUILD_DIR/shims/include"
SHIM_LIB="$BUILD_DIR/shims/lib"
DIST_DIR="$ROOT_DIR/dist/$TARGET_PLATFORM"
mkdir -p "$BUILD_DIR" "$STAGE_DIR" "$WRAP_DIR" "$SHIM_INC" "$SHIM_LIB" "$DIST_DIR"

# Locate macOS SDK when targeting macOS
MACOS_SDK="${SDKROOT:-${BLANDTOOLS_MACOS_SDK:-$TOOLCHAIN_ROOT/MacOSX.sdk}}"
if [ "$TARGET_OS" = "macos" ] && [ "$HOST_OS" = "macos" ] && [ ! -d "$MACOS_SDK" ]; then
    MACOS_SDK="$(xcrun --show-sdk-path 2>/dev/null || true)"
fi

# Resolve toolchain variables per target platform.
# When cross-compiling, clear generic host CC/CXX/AR/STRIP env vars so child
# build systems (make, cc-rs) never inherit a host-only compiler like CC=clang.
if [ "$IS_CROSS" -eq 1 ]; then
    unset CC CXX AR RANLIB STRIP
    TARGET_CC="${CROSS_CC:-}"
    TARGET_CXX="${CROSS_CXX:-}"
    TARGET_AR="${CROSS_AR:-ar}"
    TARGET_RANLIB="${CROSS_RANLIB:-ranlib}"
    TARGET_STRIP="${CROSS_STRIP:-}"
else
    TARGET_CC="${CC:-}"
    TARGET_CXX="${CXX:-}"
    TARGET_AR="${AR:-ar}"
    TARGET_RANLIB="${RANLIB:-ranlib}"
    TARGET_STRIP="${STRIP:-strip}"
fi

EXE_EXT=""
GOOS_VAL="$TARGET_OS"
GOARCH_VAL="amd64"
RUST_TARGET=""
USE_ZIGBUILD=0
ZIGBUILD_TARGET=""
DEAD_STRIP_LDFLAGS=""
EXTRA_LDFLAGS=""
CAN_POST_STRIP=1

if [ "$TARGET_ARCH" = "arm64" ]; then
    GOARCH_VAL="arm64"
fi

write_wrapper() {
    local path="$1"
    shift
    {
        printf '#!/usr/bin/env bash\n'
        printf 'exec'
        for tok in "$@"; do
            printf ' %q' "$tok"
        done
        printf ' "$@"\n'
    } > "$path"
    chmod +x "$path"
}

ensure_linux_uuid_shim() {
    mkdir -p "$SHIM_INC/uuid"
    cat > "$SHIM_INC/uuid/uuid.h" <<'EOF'
#ifndef BLAND_UUID_SHIM_H
#define BLAND_UUID_SHIM_H
typedef unsigned char uuid_t[16];
void uuid_generate(uuid_t out);
#endif
EOF
    cat > "$BUILD_DIR/shims/uuid_shim.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>
#include <time.h>
#include "uuid/uuid.h"

void uuid_generate(uuid_t out) {
    FILE *fp = fopen("/dev/urandom", "rb");
    if (fp) {
        size_t n = fread(out, 1, 16, fp);
        fclose(fp);
        if (n == 16) {
            out[6] = (unsigned char)((out[6] & 0x0Fu) | 0x40u);
            out[8] = (unsigned char)((out[8] & 0x3Fu) | 0x80u);
            return;
        }
    }
    uint64_t s = (uint64_t)time(NULL) ^ (uintptr_t)out;
    for (int i = 0; i < 16; i++) {
        s = s * 6364136223846793005ULL + 1442695040888963407ULL;
        out[i] = (unsigned char)(s >> 56);
    }
    out[6] = (unsigned char)((out[6] & 0x0Fu) | 0x40u);
    out[8] = (unsigned char)((out[8] & 0x3Fu) | 0x80u);
}
EOF
    "$1" -Os -I"$SHIM_INC" -c "$BUILD_DIR/shims/uuid_shim.c" -o "$BUILD_DIR/shims/uuid_shim.o"
    "$2" rcs "$SHIM_LIB/libuuid.a" "$BUILD_DIR/shims/uuid_shim.o"
}

case "$TARGET_PLATFORM" in
    linux-x86_64)
        GOOS_VAL="linux"
        RUST_TARGET="x86_64-unknown-linux-gnu"
        if [ "$IS_CROSS" -eq 0 ]; then
            TARGET_CC="${TARGET_CC:-$HOST_CC}"
            TARGET_CXX="${TARGET_CXX:-$HOST_CXX}"
        else
            write_wrapper "$WRAP_DIR/raw-cc" "$ZIG_BIN" cc -target x86_64-linux-gnu.2.28
            write_wrapper "$WRAP_DIR/target-ar" "$ZIG_BIN" ar
            write_wrapper "$WRAP_DIR/target-ranlib" "$ZIG_BIN" ranlib
            ensure_linux_uuid_shim "$WRAP_DIR/raw-cc" "$WRAP_DIR/target-ar"
            write_wrapper "$WRAP_DIR/target-cc" "$ZIG_BIN" cc -target x86_64-linux-gnu.2.28 -I"$SHIM_INC" -L"$SHIM_LIB"
            write_wrapper "$WRAP_DIR/target-cxx" "$ZIG_BIN" c++ -target x86_64-linux-gnu.2.28 -I"$SHIM_INC" -L"$SHIM_LIB"
            TARGET_CC="${TARGET_CC:-$WRAP_DIR/target-cc}"
            TARGET_CXX="${TARGET_CXX:-$WRAP_DIR/target-cxx}"
            TARGET_AR="$WRAP_DIR/target-ar"
            TARGET_RANLIB="$WRAP_DIR/target-ranlib"
            TARGET_STRIP="$(command -v llvm-strip || echo strip)"
            USE_ZIGBUILD=1
            ZIGBUILD_TARGET="x86_64-unknown-linux-gnu.2.28"
        fi
        DEAD_STRIP_LDFLAGS="-Wl,--gc-sections"
        ;;

    linux-arm64)
        GOOS_VAL="linux"
        RUST_TARGET="aarch64-unknown-linux-gnu"
        if [ "$IS_CROSS" -eq 0 ]; then
            TARGET_CC="${TARGET_CC:-$HOST_CC}"
            TARGET_CXX="${TARGET_CXX:-$HOST_CXX}"
        elif command -v aarch64-linux-gnu-gcc >/dev/null 2>&1 && command -v aarch64-linux-gnu-g++ >/dev/null 2>&1; then
            TARGET_AR="$(command -v aarch64-linux-gnu-ar || echo ar)"
            TARGET_RANLIB="$(command -v aarch64-linux-gnu-ranlib || echo ranlib)"
            ensure_linux_uuid_shim aarch64-linux-gnu-gcc "$TARGET_AR"
            write_wrapper "$WRAP_DIR/target-cc" aarch64-linux-gnu-gcc -I"$SHIM_INC" -L"$SHIM_LIB"
            write_wrapper "$WRAP_DIR/target-cxx" aarch64-linux-gnu-g++ -I"$SHIM_INC" -L"$SHIM_LIB"
            TARGET_CC="${TARGET_CC:-$WRAP_DIR/target-cc}"
            TARGET_CXX="${TARGET_CXX:-$WRAP_DIR/target-cxx}"
            TARGET_STRIP="${STRIP:-aarch64-linux-gnu-strip}"
        elif [ -n "$ZIG_BIN" ]; then
            write_wrapper "$WRAP_DIR/raw-cc" "$ZIG_BIN" cc -target aarch64-linux-gnu.2.28
            write_wrapper "$WRAP_DIR/target-ar" "$ZIG_BIN" ar
            write_wrapper "$WRAP_DIR/target-ranlib" "$ZIG_BIN" ranlib
            ensure_linux_uuid_shim "$WRAP_DIR/raw-cc" "$WRAP_DIR/target-ar"
            write_wrapper "$WRAP_DIR/target-cc" "$ZIG_BIN" cc -target aarch64-linux-gnu.2.28 -I"$SHIM_INC" -L"$SHIM_LIB"
            write_wrapper "$WRAP_DIR/target-cxx" "$ZIG_BIN" c++ -target aarch64-linux-gnu.2.28 -I"$SHIM_INC" -L"$SHIM_LIB"
            TARGET_CC="${TARGET_CC:-$WRAP_DIR/target-cc}"
            TARGET_CXX="${TARGET_CXX:-$WRAP_DIR/target-cxx}"
            TARGET_AR="$WRAP_DIR/target-ar"
            TARGET_RANLIB="$WRAP_DIR/target-ranlib"
            TARGET_STRIP="${STRIP:-$(command -v llvm-strip || echo "")}"
            [ -z "$TARGET_STRIP" ] && CAN_POST_STRIP=0
            USE_ZIGBUILD=1
            ZIGBUILD_TARGET="aarch64-unknown-linux-gnu.2.28"
        else
            echo "error: missing linux-arm64 cross-compiler; run ./scripts/setup-cross.sh" >&2
            exit 1
        fi
        DEAD_STRIP_LDFLAGS="-Wl,--gc-sections"
        ;;

    macos-x86_64|macos-arm64)
        GOOS_VAL="darwin"
        local_zig_arch="x86_64"
        RUST_TARGET="x86_64-apple-darwin"
        if [ "$TARGET_ARCH" = "arm64" ]; then
            local_zig_arch="aarch64"
            RUST_TARGET="aarch64-apple-darwin"
        fi

        if [ "$HOST_OS" = "macos" ]; then
            mac_flag="x86_64"
            [ "$TARGET_ARCH" = "arm64" ] && mac_flag="arm64"
            write_wrapper "$WRAP_DIR/target-cc" clang -arch "$mac_flag"
            write_wrapper "$WRAP_DIR/target-cxx" clang++ -arch "$mac_flag"
            TARGET_CC="${TARGET_CC:-$WRAP_DIR/target-cc}"
            TARGET_CXX="${TARGET_CXX:-$WRAP_DIR/target-cxx}"
            DEAD_STRIP_LDFLAGS="-Wl,-dead_strip"
        else
            if [ ! -d "$MACOS_SDK/System/Library/Frameworks" ]; then
                echo "error: MacOSX.sdk not found at '$MACOS_SDK'; run ./scripts/setup-cross.sh" >&2
                exit 1
            fi
            if [ -z "$ZIG_BIN" ]; then
                echo "error: zig not found for macOS cross-compilation; run ./scripts/setup-cross.sh" >&2
                exit 1
            fi
            # Use -isysroot + -iframework + -isystem + -F + -L (instead of --sysroot + -F/-L)
            # so both Zig 0.13.x and Zig 0.17+ resolve system headers & frameworks cleanly
            # without double-prepending the SDK path onto -L/-F library directories.
            cat > "$WRAP_DIR/target-cc" <<EOF
#!/usr/bin/env bash
exec "$ZIG_BIN" cc -target "${local_zig_arch}-macos.12.0" \\
    -isysroot "$MACOS_SDK" \\
    -iframework "$MACOS_SDK/System/Library/Frameworks" \\
    -F"$MACOS_SDK/System/Library/Frameworks" \\
    -L"$MACOS_SDK/usr/lib" \\
    -Wno-nullability-completeness \\
    -Wno-expansion-to-defined \\
    "\$@" \\
    -isystem "$MACOS_SDK/usr/include"
EOF
            chmod +x "$WRAP_DIR/target-cc"
            cat > "$WRAP_DIR/target-cxx" <<EOF
#!/usr/bin/env bash
exec "$ZIG_BIN" c++ -target "${local_zig_arch}-macos.12.0" \\
    -isysroot "$MACOS_SDK" \\
    -iframework "$MACOS_SDK/System/Library/Frameworks" \\
    -F"$MACOS_SDK/System/Library/Frameworks" \\
    -L"$MACOS_SDK/usr/lib" \\
    -Wno-nullability-completeness \\
    -Wno-expansion-to-defined \\
    "\$@" \\
    -isystem "$MACOS_SDK/usr/include"
EOF
            chmod +x "$WRAP_DIR/target-cxx"
            write_wrapper "$WRAP_DIR/target-ar" "$ZIG_BIN" ar
            write_wrapper "$WRAP_DIR/target-ranlib" "$ZIG_BIN" ranlib

            TARGET_CC="${TARGET_CC:-$WRAP_DIR/target-cc}"
            TARGET_CXX="${TARGET_CXX:-$WRAP_DIR/target-cxx}"
            TARGET_AR="$WRAP_DIR/target-ar"
            TARGET_RANLIB="$WRAP_DIR/target-ranlib"
            # Strip at link time (-Wl,-S) so Zig's Mach-O LC_CODE_SIGNATURE stays valid on Apple Silicon
            DEAD_STRIP_LDFLAGS="-Wl,-dead_strip -Wl,-S"
            CAN_POST_STRIP=0
            USE_ZIGBUILD=1
            ZIGBUILD_TARGET="$RUST_TARGET"
        fi
        ;;

    windows-x86_64)
        GOOS_VAL="windows"
        EXE_EXT=".exe"
        printf '#include <windows.h>\n' > "$SHIM_INC/Windows.h"
        if [ "$HOST_OS" = "windows" ]; then
            RUST_TARGET="x86_64-pc-windows-gnu"
            TARGET_CC="${TARGET_CC:-gcc}"
            TARGET_CXX="${TARGET_CXX:-g++}"
        elif command -v x86_64-w64-mingw32-clang >/dev/null 2>&1; then
            RUST_TARGET="x86_64-pc-windows-gnullvm"
            write_wrapper "$WRAP_DIR/target-cc" x86_64-w64-mingw32-clang -I"$SHIM_INC"
            write_wrapper "$WRAP_DIR/target-cxx" x86_64-w64-mingw32-clang++ -I"$SHIM_INC"
            TARGET_CC="${TARGET_CC:-$WRAP_DIR/target-cc}"
            TARGET_CXX="${TARGET_CXX:-$WRAP_DIR/target-cxx}"
            TARGET_AR="$(command -v x86_64-w64-mingw32-ar || command -v llvm-ar || echo ar)"
            TARGET_RANLIB="$(command -v x86_64-w64-mingw32-ranlib || command -v llvm-ranlib || echo ranlib)"
            TARGET_STRIP="${STRIP:-$(command -v x86_64-w64-mingw32-strip || command -v llvm-strip || echo strip)}"
            EXTRA_LDFLAGS="-static"
        elif command -v x86_64-w64-mingw32-gcc >/dev/null 2>&1; then
            RUST_TARGET="x86_64-pc-windows-gnu"
            write_wrapper "$WRAP_DIR/target-cc" x86_64-w64-mingw32-gcc -I"$SHIM_INC"
            write_wrapper "$WRAP_DIR/target-cxx" x86_64-w64-mingw32-g++ -I"$SHIM_INC"
            TARGET_CC="${TARGET_CC:-$WRAP_DIR/target-cc}"
            TARGET_CXX="${TARGET_CXX:-$WRAP_DIR/target-cxx}"
            TARGET_AR="$(command -v x86_64-w64-mingw32-ar || echo ar)"
            TARGET_RANLIB="$(command -v x86_64-w64-mingw32-ranlib || echo ranlib)"
            TARGET_STRIP="${STRIP:-x86_64-w64-mingw32-strip}"
            EXTRA_LDFLAGS="-static"
        else
            echo "error: missing windows-x86_64 cross-compiler; run ./scripts/setup-cross.sh" >&2
            exit 1
        fi
        DEAD_STRIP_LDFLAGS="-Wl,--gc-sections"
        ;;

    windows-arm64)
        GOOS_VAL="windows"
        EXE_EXT=".exe"
        RUST_TARGET="aarch64-pc-windows-gnullvm"
        printf '#include <windows.h>\n' > "$SHIM_INC/Windows.h"
        if command -v aarch64-w64-mingw32-clang >/dev/null 2>&1; then
            write_wrapper "$WRAP_DIR/target-cc" aarch64-w64-mingw32-clang -I"$SHIM_INC"
            write_wrapper "$WRAP_DIR/target-cxx" aarch64-w64-mingw32-clang++ -I"$SHIM_INC"
            TARGET_CC="${TARGET_CC:-$WRAP_DIR/target-cc}"
            TARGET_CXX="${TARGET_CXX:-$WRAP_DIR/target-cxx}"
            TARGET_AR="$(command -v aarch64-w64-mingw32-ar || command -v llvm-ar || echo ar)"
            TARGET_RANLIB="$(command -v aarch64-w64-mingw32-ranlib || command -v llvm-ranlib || echo ranlib)"
            TARGET_STRIP="${STRIP:-$(command -v aarch64-w64-mingw32-strip || command -v llvm-strip || echo strip)}"
            EXTRA_LDFLAGS="-static"
        else
            echo "error: missing windows-arm64 cross-compiler (aarch64-w64-mingw32-clang); run ./scripts/setup-cross.sh" >&2
            exit 1
        fi
        DEAD_STRIP_LDFLAGS="-Wl,--gc-sections"
        ;;

    freebsd-x86_64)
        GOOS_VAL="freebsd"
        RUST_TARGET="x86_64-unknown-freebsd"
        TARGET_CC="${TARGET_CC:-clang}"
        TARGET_CXX="${TARGET_CXX:-clang++}"
        DEAD_STRIP_LDFLAGS="-Wl,--gc-sections"
        ;;

    *)
        echo "error: unsupported target platform '$TARGET_PLATFORM'" >&2
        exit 1
        ;;
esac

# On cross-compiled macOS without Apple codesign, embed into Mach-O section so ad-hoc signature covers payload
if [ "$EMBED_MODE" = "auto" ]; then
    if [ "$TARGET_OS" = "macos" ] && ! command -v codesign >/dev/null 2>&1; then
        EMBED_MODE="section"
    else
        EMBED_MODE="trailer"
    fi
fi

ZLIB_DIR="$ROOT_DIR/blmake/contrib/zlib"
ZLIB_DEC_SRCS=(
    "$ZLIB_DIR/adler32.c"
    "$ZLIB_DIR/crc32.c"
    "$ZLIB_DIR/inffast.c"
    "$ZLIB_DIR/inflate.c"
    "$ZLIB_DIR/inftrees.c"
    "$ZLIB_DIR/uncompr.c"
    "$ZLIB_DIR/zutil.c"
)
ZLIB_ENC_SRCS=(
    "${ZLIB_DEC_SRCS[@]}"
    "$ZLIB_DIR/compress.c"
    "$ZLIB_DIR/deflate.c"
    "$ZLIB_DIR/trees.c"
)

# Detect LZMA availability for host packer and target orchestrator
HOST_LZMA_CFLAGS=""
HOST_LZMA_LIBS=""
if pkg-config --exists liblzma 2>/dev/null; then
    HOST_LZMA_CFLAGS="-DBLAND_USE_LZMA=1 $(pkg-config --cflags liblzma)"
    HOST_LZMA_LIBS="$(pkg-config --libs liblzma)"
fi

TARGET_LZMA_CFLAGS=""
TARGET_LZMA_LIBS=""
if [ "$IS_CROSS" -eq 0 ] && [ -n "$HOST_LZMA_CFLAGS" ]; then
    TARGET_LZMA_CFLAGS="$HOST_LZMA_CFLAGS"
    TARGET_LZMA_LIBS="$HOST_LZMA_LIBS"
elif [ "$CODEC" = "xz" ]; then
    echo "warning: cross target lacks target liblzma; falling back to deflate codec" >&2
    CODEC="deflate"
else
    if [ "$IS_CROSS" -eq 1 ]; then
        CODEC="deflate"
    fi
fi

strip_binary() {
    local bin="$1"
    if [ "$CAN_POST_STRIP" -eq 0 ]; then
        return 0
    fi
    if [ -n "$TARGET_STRIP" ] && command -v "${TARGET_STRIP%% *}" >/dev/null 2>&1; then
        if [ "$TARGET_OS" = "macos" ]; then
            $TARGET_STRIP -x "$bin" 2>/dev/null || true
        else
            $TARGET_STRIP -s "$bin" 2>/dev/null || $TARGET_STRIP "$bin" 2>/dev/null || true
        fi
    fi
}

echo "==> Target platform : $TARGET_PLATFORM (host: $HOST_PLATFORM)"
echo "==> Tools selected  : $SELECTED_TOOLS"
echo "==> Payload mode    : $EMBED_MODE (codec: $CODEC)"

# -------------------------------------------------------------------------
# 1. Build & strip each selected child tool for TARGET_PLATFORM
# -------------------------------------------------------------------------

verify_target_binary() {
    local bin="$1"
    if [ ! -s "$bin" ]; then
        echo "error: expected non-empty binary at '$bin'" >&2
        return 1
    fi
    if ! command -v file >/dev/null 2>&1; then
        return 0
    fi
    local desc
    desc="$(file -b "$bin")"
    case "$TARGET_PLATFORM" in
        linux-x86_64)
            [[ "$desc" == *"ELF 64-bit"* && "$desc" == *"x86-64"* ]] || {
                echo "error: '$bin' is not an ELF x86_64 binary (got: $desc)" >&2; return 1;
            }
            ;;
        linux-arm64)
            [[ "$desc" == *"ELF 64-bit"* && "$desc" == *"aarch64"* ]] || {
                echo "error: '$bin' is not an ELF arm64 binary (got: $desc)" >&2; return 1;
            }
            ;;
        macos-x86_64)
            [[ "$desc" == *"Mach-O 64-bit"* && "$desc" == *"x86_64"* ]] || {
                echo "error: '$bin' is not a Mach-O x86_64 binary (got: $desc)" >&2; return 1;
            }
            ;;
        macos-arm64)
            [[ "$desc" == *"Mach-O 64-bit"* && "$desc" == *"arm64"* ]] || {
                echo "error: '$bin' is not a Mach-O arm64 binary (got: $desc)" >&2; return 1;
            }
            ;;
        windows-x86_64)
            [[ "$desc" == *"PE32+ executable"* && "$desc" == *"x86-64"* ]] || {
                echo "error: '$bin' is not a Windows PE32+ x86_64 binary (got: $desc)" >&2; return 1;
            }
            ;;
        windows-arm64)
            [[ "$desc" == *"PE32+ executable"* && ( "$desc" == *"Aarch64"* || "$desc" == *"ARM64"* ) ]] || {
                echo "error: '$bin' is not a Windows PE32+ arm64 binary (got: $desc)" >&2; return 1;
            }
            ;;
    esac
    return 0
}

build_blcap() {
    echo "==> [1/6] Building blcap + embedded whisper.cpp ($TARGET_PLATFORM)..."
    local out="$STAGE_DIR/blcap${EXE_EXT}"
    local wdir="$ROOT_DIR/blcap/third_party/whisper"
    local obj_dir="$BUILD_DIR/blcap-obj"
    mkdir -p "$obj_dir"

    local -a simd_flags=()
    local -a arch_c_srcs=()
    local -a arch_cxx_srcs=()
    if [ "$TARGET_ARCH" = "x86_64" ]; then
        simd_flags=(-msse4.2 -mavx -mavx2 -mf16c -mfma -mbmi2 -DGGML_SSE42 -DGGML_AVX -DGGML_AVX2 -DGGML_F16C -DGGML_FMA -DGGML_BMI2)
        arch_c_srcs=("$wdir/ggml/src/ggml-cpu/arch/x86/quants.c")
        arch_cxx_srcs=("$wdir/ggml/src/ggml-cpu/arch/x86/repack.cpp")
    elif [ "$TARGET_ARCH" = "arm64" ]; then
        arch_c_srcs=("$wdir/ggml/src/ggml-cpu/arch/arm/quants.c")
        arch_cxx_srcs=("$wdir/ggml/src/ggml-cpu/arch/arm/repack.cpp")
    else
        simd_flags=(-DGGML_CPU_GENERIC)
    fi

    local -a os_defs=()
    local -a os_libs=()
    case "$TARGET_OS" in
        linux)
            os_defs=(-D_GNU_SOURCE -D_XOPEN_SOURCE=600)
            os_libs=(-lpthread -lm -ldl)
            ;;
        macos)
            os_defs=(-D_DARWIN_C_SOURCE -D_XOPEN_SOURCE=600)
            os_libs=(-lpthread -lm)
            ;;
        freebsd)
            os_defs=(-D_XOPEN_SOURCE=700 -D__BSD_VISIBLE)
            os_libs=(-lpthread -lm)
            ;;
        windows)
            os_defs=(-D_CRT_SECURE_NO_WARNINGS -D_DISABLE_CONSTEXPR_MUTEX_CONSTRUCTOR -DNOMINMAX -D_USE_MATH_DEFINES)
            os_libs=(-lpthread)
            ;;
    esac

    local -a common_flags=(
        -Os -ffunction-sections -fdata-sections -DNDEBUG
        -Wno-unused-parameter -Wno-unused-function -Wno-deprecated-declarations -Wno-macro-redefined
        -DGGML_USE_CPU -DGGML_USE_CPU_REPACK -DGGML_SCHED_MAX_COPIES=4
        -DWHISPER_VERSION="\"1.9.6\""
        "${os_defs[@]}"
        "${simd_flags[@]}"
        -I"$wdir/include"
        -I"$wdir/src"
        -I"$wdir/ggml/include"
        -I"$wdir/ggml/src"
        -I"$wdir/ggml/src/ggml-cpu"
        -I"$ROOT_DIR/blcap/src"
    )

    local -a c_srcs=(
        "$wdir/ggml/src/ggml.c"
        "$wdir/ggml/src/ggml-alloc.c"
        "$wdir/ggml/src/ggml-quants.c"
        "$wdir/ggml/src/ggml-cpu/ggml-cpu.c"
        "$wdir/ggml/src/ggml-cpu/quants.c"
        "${arch_c_srcs[@]}"
    )

    local -a cxx_srcs=(
        "$wdir/ggml/src/ggml.cpp"
        "$wdir/ggml/src/ggml-backend.cpp"
        "$wdir/ggml/src/ggml-backend-meta.cpp"
        "$wdir/ggml/src/ggml-backend-dl.cpp"
        "$wdir/ggml/src/ggml-backend-reg.cpp"
        "$wdir/ggml/src/ggml-opt.cpp"
        "$wdir/ggml/src/ggml-threading.cpp"
        "$wdir/ggml/src/gguf.cpp"
        "$wdir/ggml/src/ggml-cpu/ggml-cpu.cpp"
        "$wdir/ggml/src/ggml-cpu/repack.cpp"
        "$wdir/ggml/src/ggml-cpu/hbm.cpp"
        "$wdir/ggml/src/ggml-cpu/traits.cpp"
        "$wdir/ggml/src/ggml-cpu/amx/amx.cpp"
        "$wdir/ggml/src/ggml-cpu/amx/mmq.cpp"
        "$wdir/ggml/src/ggml-cpu/tiled/tiled.cpp"
        "$wdir/ggml/src/ggml-cpu/tiled/tiled-kernel.cpp"
        "$wdir/ggml/src/ggml-cpu/binary-ops.cpp"
        "$wdir/ggml/src/ggml-cpu/unary-ops.cpp"
        "$wdir/ggml/src/ggml-cpu/vec.cpp"
        "$wdir/ggml/src/ggml-cpu/ops.cpp"
        "${arch_cxx_srcs[@]}"
        "$wdir/src/whisper.cpp"
        "$wdir/src/aneforge/whisper-aneforge.cpp"
        "$ROOT_DIR/blcap/src/main.cpp"
        "$ROOT_DIR/blcap/src/os.cpp"
        "$ROOT_DIR/blcap/src/utils.cpp"
    )

    local jobs
    jobs="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
    local -a objs=()
    local -a pids=()
    local src rel obj pid fail=0

    for src in "${c_srcs[@]}"; do
        rel="${src#$ROOT_DIR/blcap/}"
        obj="$obj_dir/${rel//\//__}.o"
        objs+=("$obj")
        if [ ! -f "$obj" ] || [ "$src" -nt "$obj" ]; then
            "$TARGET_CC" -std=c11 "${common_flags[@]}" -c "$src" -o "$obj" &
            pids+=($!)
            if [ "${#pids[@]}" -ge "$jobs" ]; then
                for pid in "${pids[@]}"; do wait "$pid" || fail=1; done
                pids=()
                [ "$fail" -eq 0 ] || return 1
            fi
        fi
    done

    for src in "${cxx_srcs[@]}"; do
        rel="${src#$ROOT_DIR/blcap/}"
        obj="$obj_dir/${rel//\//__}.o"
        objs+=("$obj")
        if [ ! -f "$obj" ] || [ "$src" -nt "$obj" ]; then
            "$TARGET_CXX" -std=c++20 "${common_flags[@]}" -c "$src" -o "$obj" &
            pids+=($!)
            if [ "${#pids[@]}" -ge "$jobs" ]; then
                for pid in "${pids[@]}"; do wait "$pid" || fail=1; done
                pids=()
                [ "$fail" -eq 0 ] || return 1
            fi
        fi
    done

    for pid in "${pids[@]}"; do wait "$pid" || fail=1; done
    [ "$fail" -eq 0 ] || return 1

    "$TARGET_CXX" -Os "${objs[@]}" "${os_libs[@]}" $DEAD_STRIP_LDFLAGS $EXTRA_LDFLAGS -o "$out" || return $?
    strip_binary "$out"
    verify_target_binary "$out" || return $?
}

build_bldiff() {
    echo "==> [2/6] Building bldiff ($TARGET_PLATFORM)..."
    local out="$STAGE_DIR/bldiff${EXE_EXT}"
    local sub_rc=0
    (
        set -e
        cd "$ROOT_DIR/bldiff"
        CGO_ENABLED=0 GOOS="$GOOS_VAL" GOARCH="$GOARCH_VAL" \
            go build -trimpath -ldflags="-s -w" -o "$out" . || exit $?
    ) || sub_rc=$?
    [ "$sub_rc" -eq 0 ] || return "$sub_rc"
    verify_target_binary "$out" || return $?
}

build_rust_tool() {
    local dir_name="$1"
    local bin_name="$2"
    local step_label="$3"
    echo "==> [$step_label] Building $bin_name ($TARGET_PLATFORM)..."
    local out="$STAGE_DIR/${bin_name}${EXE_EXT}"
    local bin_src="$ROOT_DIR/$dir_name/target/release/${bin_name}${EXE_EXT}"

    if [ "$IS_CROSS" -eq 1 ]; then
        bin_src="$ROOT_DIR/$dir_name/target/$RUST_TARGET/release/${bin_name}${EXE_EXT}"
    fi

    local sub_rc=0
    (
        set -e
        cd "$ROOT_DIR/$dir_name"
        export CARGO_PROFILE_RELEASE_OPT_LEVEL=z
        export CARGO_PROFILE_RELEASE_LTO=true
        export CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1
        export CARGO_PROFILE_RELEASE_STRIP=symbols

        if [ "$IS_CROSS" -eq 0 ]; then
            cargo build --release || exit $?
        elif [ "$USE_ZIGBUILD" -eq 1 ]; then
            local real_zig="${ZIG_BIN:-$(command -v zig)}"
            mkdir -p "$WRAP_DIR/zigbin" "$ROOT_DIR/build/.zigbuild-cache"
            cat > "$WRAP_DIR/zigbin/zig" <<EOF
#!/usr/bin/env bash
args=()
for a in "\$@"; do
    case "\$a" in
        -Wl,--fix-cortex-a53-843419|--fix-cortex-a53-843419) continue ;;
        -Wl,*--fix-cortex-a53-843419*)
            cleaned="\${a//,--fix-cortex-a53-843419/}"
            cleaned="\${cleaned//--fix-cortex-a53-843419,/}"
            [ "\$cleaned" = "-Wl," ] && continue
            args+=("\$cleaned")
            ;;
        *) args+=("\$a") ;;
    esac
done
exec "$real_zig" "\${args[@]}"
EOF
            chmod +x "$WRAP_DIR/zigbin/zig"
            export PATH="$WRAP_DIR/zigbin:$PATH"
            export ZIG_COMMAND="$WRAP_DIR/zigbin/zig"
            export CARGO_ZIGBUILD_CACHE_DIR="$ROOT_DIR/build/.zigbuild-cache"
            if [ "$TARGET_OS" = "macos" ]; then
                export SDKROOT="$MACOS_SDK"
            fi
            cargo zigbuild --release --target "$ZIGBUILD_TARGET" || exit $?
            rm -f .intentionally-empty-file.o ./*detect_compiler_family.o 2>/dev/null || true
        else
            local triple_under="${RUST_TARGET//-/_}"
            local triple_upper="${triple_under^^}"
            export "CARGO_TARGET_${triple_upper}_LINKER=$TARGET_CC"
            export "CC_${triple_under}=$TARGET_CC"
            export "CXX_${triple_under}=$TARGET_CXX"
            export "AR_${triple_under}=$TARGET_AR"
            cargo build --release --target "$RUST_TARGET" || exit $?
        fi
    ) || sub_rc=$?
    [ "$sub_rc" -eq 0 ] || return "$sub_rc"

    cp "$bin_src" "$out" || return $?
    strip_binary "$out"
    verify_target_binary "$out" || return $?

    if [ "$PRUNE_CARGO" -eq 1 ] && [ "$IS_CROSS" -eq 1 ]; then
        rm -rf "$ROOT_DIR/$dir_name/target/$RUST_TARGET/release/deps" \
               "$ROOT_DIR/$dir_name/target/$RUST_TARGET/release/build" \
               "$ROOT_DIR/$dir_name/target/$RUST_TARGET/release/.fingerprint"
    fi
}

ensure_host_blmake() {
    local host_blmake="$ROOT_DIR/build/host-blmake"
    if [ ! -x "$host_blmake" ]; then
        echo "==> Bootstrapping host blmake generator..."
        local sub_rc=0
        (
            set -e
            cd "$ROOT_DIR/blmake"
            CC="$HOST_CC" make all
        ) || sub_rc=$?
        [ "$sub_rc" -eq 0 ] || return "$sub_rc"
        cp "$ROOT_DIR/blmake/bin/release/blmake" "$host_blmake" || return $?
        chmod +x "$host_blmake"
    fi
}

build_blmake() {
    echo "==> [5/6] Building blmake ($TARGET_PLATFORM)..."
    local out="$STAGE_DIR/blmake${EXE_EXT}"
    local host_blmake="$ROOT_DIR/build/host-blmake"
    local sub_rc=0

    if [ "$IS_CROSS" -eq 0 ]; then
        (
            cd "$ROOT_DIR/blmake"
            CC="$HOST_CC" make all || exit $?
            cp "bin/release/blmake${EXE_EXT}" "$out" || exit $?
            cp "bin/release/blmake${EXE_EXT}" "$host_blmake" 2>/dev/null || true
        ) || sub_rc=$?
        [ "$sub_rc" -eq 0 ] || return "$sub_rc"
    else
        ensure_host_blmake || return $?
        local pm_os="linux"
        local pm_arch="x86_64"
        local pm_cc="gcc"
        local make_cfg="release"

        case "$TARGET_PLATFORM" in
            linux-x86_64)
                pm_os="linux"; pm_arch="x86_64"; pm_cc="gcc"; make_cfg="release"
                ;;
            linux-arm64)
                pm_os="linux"; pm_arch="AARCH64"; pm_cc="gcc"; make_cfg="release"
                ;;
            macos-x86_64)
                pm_os="macosx"; pm_arch="x86_64"; pm_cc="clang"; make_cfg="release"
                ;;
            macos-arm64)
                pm_os="macosx"; pm_arch="AARCH64"; pm_cc="clang"; make_cfg="release"
                ;;
            windows-x86_64)
                pm_os="windows"; pm_arch="x64"; pm_cc="gcc"; make_cfg="release_x64"
                ;;
            windows-arm64)
                pm_os="windows"; pm_arch="ARM64"; pm_cc="clang"; make_cfg="release_arm64"
                ;;
            freebsd-x86_64)
                pm_os="bsd"; pm_arch="x86_64"; pm_cc="clang"; make_cfg="release"
                ;;
        esac

        local gmake_dir="$BUILD_DIR/blmake-gmake"
        rm -rf "$gmake_dir"
        mkdir -p "$gmake_dir"

        # Provide no-op shim for Premake's Windows postbuild `copy /B /Y blmake.exe cmake-bns.exe`
        printf '#!/usr/bin/env bash\nexit 0\n' > "$WRAP_DIR/copy"
        chmod +x "$WRAP_DIR/copy"

        (
            cd "$ROOT_DIR/blmake"
            export PATH="$WRAP_DIR:$PATH"
            rm -f "bin/release/blmake${EXE_EXT}"
            "$host_blmake" --file=cmake-bns.lua --scripts=. embed || exit $?
            "$host_blmake" --file=cmake-bns.lua --scripts=. \
                --os="$pm_os" --arch="$pm_arch" --cc="$pm_cc" \
                --no-luasocket --to="$gmake_dir" gmake || exit $?

            local jobs
            jobs="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
            make -C "$gmake_dir" -j"$jobs" \
                cmake-bns \
                config="$make_cfg" \
                CC="$TARGET_CC" CXX="$TARGET_CXX" AR="$TARGET_AR" || exit $?

            cp "bin/release/blmake${EXE_EXT}" "$out" || exit $?

            # Restore native host blmake binary in blmake/bin/release so host symlinks stay runnable
            if [ "$HOST_OS" != "windows" ] && [ -x "$host_blmake" ]; then
                cp "$host_blmake" "bin/release/blmake"
            fi
        ) || sub_rc=$?
        [ "$sub_rc" -eq 0 ] || return "$sub_rc"
    fi
    strip_binary "$out"
    verify_target_binary "$out" || return $?
}

build_blmath() {
    echo "==> [6/6] Building blmath ($TARGET_PLATFORM)..."
    local out="$STAGE_DIR/blmath${EXE_EXT}"
    local odin_bin="${ODIN:-$(command -v odin || true)}"
    if [ -z "$odin_bin" ]; then
        echo "error: odin compiler not found in PATH; install Odin or run ./scripts/setup-cross.sh" >&2
        return 1
    fi

    local odin_target=""
    local obj_ext=".o"
    case "$TARGET_PLATFORM" in
        linux-x86_64)   odin_target="linux_amd64" ;;
        linux-arm64)    odin_target="linux_arm64" ;;
        macos-x86_64)   odin_target="darwin_amd64" ;;
        macos-arm64)    odin_target="darwin_arm64" ;;
        windows-x86_64) odin_target="windows_amd64"; obj_ext=".obj" ;;
        freebsd-x86_64) odin_target="freebsd_amd64" ;;
        windows-arm64)
            echo "warning: skipping blmath for windows-arm64 (Odin compiler does not expose a windows_arm64 target yet)" >&2
            return 2
            ;;
        *)
            echo "error: unsupported Odin target for platform '$TARGET_PLATFORM'" >&2
            return 1
            ;;
    esac

    local -a odin_flags=(
        -o:size
        -no-bounds-check
        -disable-assert
        -source-code-locations:none
    )

    if [ "$IS_CROSS" -eq 0 ]; then
        "$odin_bin" build "$ROOT_DIR/blmath" \
            -target:"$odin_target" \
            "${odin_flags[@]}" \
            -out:"$out" || return $?
    else
        local obj_out="$BUILD_DIR/blmath${obj_ext}"
        rm -f "$obj_out"
        "$odin_bin" build "$ROOT_DIR/blmath" \
            -target:"$odin_target" \
            -build-mode:obj \
            "${odin_flags[@]}" \
            -out:"$obj_out" || return $?

        case "$TARGET_OS" in
            linux|freebsd)
                "$TARGET_CC" -Os "$obj_out" -lm -lc $DEAD_STRIP_LDFLAGS $EXTRA_LDFLAGS -o "$out" || return $?
                ;;
            macos)
                "$TARGET_CC" -Os "$obj_out" -lSystem $DEAD_STRIP_LDFLAGS $EXTRA_LDFLAGS -o "$out" || return $?
                ;;
            windows)
                local win_shim="$BUILD_DIR/shims/odin_win_shim.c"
                cat > "$win_shim" <<'EOF'
int _fltused = 1;
#if defined(__x86_64__)
__asm__(".global __chkstk\n__chkstk:\n\tjmp ___chkstk_ms\n");
#endif
EOF
                "$TARGET_CC" -Os -municode "$obj_out" "$win_shim" \
                    -lbcrypt -lkernel32 -lntdll -lshell32 \
                    $DEAD_STRIP_LDFLAGS $EXTRA_LDFLAGS -o "$out" || return $?
                ;;
        esac
    fi

    strip_binary "$out"
    verify_target_binary "$out" || return $?
}

declare -a PACK_SPECS=()

if [ "$SKIP_SUBTOOLS" -eq 0 ]; then
    for tool in $SELECTED_TOOLS; do
        rc=0
        case "$tool" in
            blcap)  build_blcap  || rc=$? ;;
            bldiff) build_bldiff || rc=$? ;;
            blfmt)  build_rust_tool "blfmt" "blfmt" "3/6"   || rc=$? ;;
            blconv) build_rust_tool "blconv" "blconv" "4/6" || rc=$? ;;
            blmake) build_blmake || rc=$? ;;
            blmath) build_blmath || rc=$? ;;
            *)
                echo "error: unknown tool '$tool'" >&2
                exit 1
                ;;
        esac
        if [ "$rc" -ne 0 ]; then
            if [ "$rc" -eq 2 ] || [ "$SKIP_MISSING" -eq 1 ]; then
                [ "$rc" -ne 2 ] && echo "warning: skipping '$tool' (build failed / missing target sysroot libraries)" >&2
                continue
            fi
            echo "error: failed building '$tool' for $TARGET_PLATFORM" >&2
            exit "$rc"
        fi
        PACK_SPECS+=("${tool}=${STAGE_DIR}/${tool}${EXE_EXT}")
    done
else
    for tool in $SELECTED_TOOLS; do
        if [ -f "${STAGE_DIR}/${tool}${EXE_EXT}" ]; then
            PACK_SPECS+=("${tool}=${STAGE_DIR}/${tool}${EXE_EXT}")
        elif [ "$tool" = "blmath" ] && [ "$TARGET_PLATFORM" = "windows-arm64" ]; then
            echo "warning: skipping blmath for windows-arm64 (target unsupported by Odin)" >&2
            continue
        else
            echo "error: staged binary '${STAGE_DIR}/${tool}${EXE_EXT}' not found; run without --orchestrator-only first" >&2
            exit 1
        fi
    done
fi

if [ "${#PACK_SPECS[@]}" -eq 0 ]; then
    echo "error: no subtool binaries staged to pack" >&2
    exit 1
fi

# -------------------------------------------------------------------------
# 2. Build host packer (`tools/pack.c`)
# -------------------------------------------------------------------------

PACKER_BIN="$ROOT_DIR/build/host-packer"
echo "==> Building host binary packer..."
$HOST_CC -O2 -Wall -Wextra -I"$ZLIB_DIR" $HOST_LZMA_CFLAGS \
    "$ROOT_DIR/tools/pack.c" "${ZLIB_ENC_SRCS[@]}" \
    $HOST_LZMA_LIBS -o "$PACKER_BIN"

# -------------------------------------------------------------------------
# 3. Build target orchestrator (`main.c`) & bundle subtools
# -------------------------------------------------------------------------

FINAL_OUT="$DIST_DIR/blandtools${EXE_EXT}"

if [ "$EMBED_MODE" = "section" ]; then
    EMBED_C="$BUILD_DIR/embedded_pak.c"
    echo "==> Generating section-embedded payload C source..."
    "$PACKER_BIN" --codec "$CODEC" --arch "$TARGET_ARCH" --c-out "$EMBED_C" "${PACK_SPECS[@]}"
    echo "==> Compiling self-contained orchestrator ($FINAL_OUT)..."
    "$TARGET_CC" -Os -Wall -Wextra -ffunction-sections -fdata-sections \
        -DBLAND_EMBEDDED_PAK=1 -I"$ZLIB_DIR" $TARGET_LZMA_CFLAGS \
        "$ROOT_DIR/main.c" "$EMBED_C" "${ZLIB_DEC_SRCS[@]}" \
        $DEAD_STRIP_LDFLAGS $EXTRA_LDFLAGS $TARGET_LZMA_LIBS -o "$FINAL_OUT"
    strip_binary "$FINAL_OUT"
else
    STUB_BIN="$BUILD_DIR/blandtools-stub${EXE_EXT}"
    echo "==> Compiling orchestrator stub ($TARGET_PLATFORM)..."
    "$TARGET_CC" -Os -Wall -Wextra -ffunction-sections -fdata-sections \
        -I"$ZLIB_DIR" $TARGET_LZMA_CFLAGS \
        "$ROOT_DIR/main.c" "${ZLIB_DEC_SRCS[@]}" \
        $DEAD_STRIP_LDFLAGS $EXTRA_LDFLAGS $TARGET_LZMA_LIBS -o "$STUB_BIN"
    strip_binary "$STUB_BIN"

    echo "==> Packing compressed subtools into $FINAL_OUT..."
    "$PACKER_BIN" --codec "$CODEC" --arch "$TARGET_ARCH" \
        --stub "$STUB_BIN" --out "$FINAL_OUT" "${PACK_SPECS[@]}"

    if [ "$TARGET_OS" = "macos" ] && command -v codesign >/dev/null 2>&1; then
        codesign --force --sign - "$FINAL_OUT"
    fi
fi

chmod +x "$FINAL_OUT" 2>/dev/null || true
verify_target_binary "$FINAL_OUT"

# Copy host build to root ./blandtools for immediate local usage
if [ "$IS_CROSS" -eq 0 ]; then
    cp "$FINAL_OUT" "$ROOT_DIR/blandtools${EXE_EXT}"
    chmod +x "$ROOT_DIR/blandtools${EXE_EXT}" 2>/dev/null || true
    echo "==> Ready: $ROOT_DIR/blandtools${EXE_EXT} ($(du -h "$ROOT_DIR/blandtools${EXE_EXT}" | awk '{print $1}'))"
else
    echo "==> Ready: $FINAL_OUT ($(du -h "$FINAL_OUT" | awk '{print $1}'))"
fi

# Optional .tar.gz packaging for GitHub Releases
if [ -n "$PACKAGE_TGZ_DIR" ]; then
    mkdir -p "$PACKAGE_TGZ_DIR"
    ARCHIVE_PATH="$(cd "$PACKAGE_TGZ_DIR" && pwd)/blandtools-${TARGET_PLATFORM}.tar.gz"
    BIN_BASENAME="blandtools${EXE_EXT}"
    if tar --version 2>/dev/null | grep -qi "gnu"; then
        tar --owner=0 --group=0 --numeric-owner -cf - -C "$DIST_DIR" "$BIN_BASENAME" | gzip -9 > "$ARCHIVE_PATH"
    else
        tar -cf - -C "$DIST_DIR" "$BIN_BASENAME" | gzip -9 > "$ARCHIVE_PATH"
    fi
    echo "==> Packaged release archive: $ARCHIVE_PATH ($(du -h "$ARCHIVE_PATH" | awk '{print $1}'))"
fi
