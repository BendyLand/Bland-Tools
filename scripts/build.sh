#!/usr/bin/env bash
# scripts/build.sh - Cross-platform space-optimized builder for blandtools and its child tools.
#
# Rebuilds each child project (blcap, blconv, bldiff, blfmt, blmake-pro -> blmake)
# for the target platform with size-optimization & symbol stripping, builds the
# host packer and target orchestrator stub, and packs all subtools into a single
# self-contained executable.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
[ -d "$HOME/.cargo/bin" ] && export PATH="$HOME/.cargo/bin:$PATH"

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
SELECTED_TOOLS="${TOOLS:-blcap blconv bldiff blfmt blmake}"
CODEC="${CODEC:-auto}"
EMBED_MODE="${EMBED_MODE:-auto}" # auto | trailer | section
SKIP_SUBTOOLS=0
SKIP_MISSING=0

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
                           (default: "blcap blconv bldiff blfmt blmake")
  --codec <codec>          Compression codec: auto (default), xz, deflate, raw
  --embed-section          Compile payload into C section instead of trailer
  --orchestrator-only      Repack already-staged subtools without rebuilding them
  --skip-unavailable       Skip subtools missing cross-compile system libs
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

# Resolve toolchain variables per target platform
EXE_EXT=""
GOOS_VAL="$TARGET_OS"
GOARCH_VAL="amd64"
RUST_TARGET=""
TARGET_CC="${CC:-}"
TARGET_CXX="${CXX:-}"
TARGET_STRIP="${STRIP:-strip}"
DEAD_STRIP_LDFLAGS=""

if [ "$TARGET_ARCH" = "arm64" ]; then
    GOARCH_VAL="arm64"
fi

case "$TARGET_PLATFORM" in
    linux-x86_64)
        GOOS_VAL="linux"
        RUST_TARGET="x86_64-unknown-linux-gnu"
        TARGET_CC="${TARGET_CC:-gcc}"
        TARGET_CXX="${TARGET_CXX:-g++}"
        DEAD_STRIP_LDFLAGS="-Wl,--gc-sections"
        ;;
    linux-arm64)
        GOOS_VAL="linux"
        RUST_TARGET="aarch64-unknown-linux-gnu"
        if [ "$IS_CROSS" -eq 1 ]; then
            TARGET_CC="${TARGET_CC:-aarch64-linux-gnu-gcc}"
            TARGET_CXX="${TARGET_CXX:-aarch64-linux-gnu-g++}"
            TARGET_STRIP="${STRIP:-aarch64-linux-gnu-strip}"
        else
            TARGET_CC="${TARGET_CC:-gcc}"
            TARGET_CXX="${TARGET_CXX:-g++}"
        fi
        DEAD_STRIP_LDFLAGS="-Wl,--gc-sections"
        ;;
    macos-x86_64)
        GOOS_VAL="darwin"
        RUST_TARGET="x86_64-apple-darwin"
        TARGET_CC="${TARGET_CC:-clang -arch x86_64}"
        TARGET_CXX="${TARGET_CXX:-clang++ -arch x86_64}"
        DEAD_STRIP_LDFLAGS="-Wl,-dead_strip"
        ;;
    macos-arm64)
        GOOS_VAL="darwin"
        RUST_TARGET="aarch64-apple-darwin"
        TARGET_CC="${TARGET_CC:-clang -arch arm64}"
        TARGET_CXX="${TARGET_CXX:-clang++ -arch arm64}"
        DEAD_STRIP_LDFLAGS="-Wl,-dead_strip"
        ;;
    windows-x86_64)
        GOOS_VAL="windows"
        EXE_EXT=".exe"
        if [ "$HOST_OS" = "windows" ]; then
            RUST_TARGET="x86_64-pc-windows-gnu"
            TARGET_CC="${TARGET_CC:-gcc}"
            TARGET_CXX="${TARGET_CXX:-g++}"
        else
            RUST_TARGET="x86_64-pc-windows-gnu"
            TARGET_CC="${TARGET_CC:-x86_64-w64-mingw32-gcc}"
            TARGET_CXX="${TARGET_CXX:-x86_64-w64-mingw32-g++}"
            TARGET_STRIP="${STRIP:-x86_64-w64-mingw32-strip}"
        fi
        DEAD_STRIP_LDFLAGS="-Wl,--gc-sections"
        ;;
    windows-arm64)
        GOOS_VAL="windows"
        EXE_EXT=".exe"
        RUST_TARGET="aarch64-pc-windows-gnullvm"
        TARGET_CC="${TARGET_CC:-aarch64-w64-mingw32-clang}"
        TARGET_CXX="${TARGET_CXX:-aarch64-w64-mingw32-clang++}"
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

# On cross-compiled macOS ARM64 without codesign, embed into Mach-O section
if [ "$EMBED_MODE" = "auto" ]; then
    if [ "$TARGET_OS" = "macos" ] && ! command -v codesign >/dev/null 2>&1; then
        EMBED_MODE="section"
    else
        EMBED_MODE="trailer"
    fi
fi

HOST_CC="${HOST_CC:-$(command -v gcc || command -v clang || command -v cc)}"
BUILD_DIR="$ROOT_DIR/build/$TARGET_PLATFORM"
STAGE_DIR="$BUILD_DIR/stage"
DIST_DIR="$ROOT_DIR/dist/$TARGET_PLATFORM"
mkdir -p "$BUILD_DIR" "$STAGE_DIR" "$DIST_DIR"

ZLIB_DIR="$ROOT_DIR/blmake-pro/contrib/zlib"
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
    echo "warning: cross target may lack liblzma; falling back to deflate codec" >&2
    CODEC="deflate"
else
    # When cross-compiling without target liblzma, ensure packer emits pure-C deflate
    if [ "$IS_CROSS" -eq 1 ]; then
        CODEC="deflate"
    fi
fi

strip_binary() {
    local bin="$1"
    if command -v "${TARGET_STRIP%% *}" >/dev/null 2>&1; then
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

build_blcap() {
    echo "==> [1/5] Building blcap ($TARGET_PLATFORM)..."
    local out="$STAGE_DIR/blcap${EXE_EXT}"
    $TARGET_CXX -std=c++20 -Os -ffunction-sections -fdata-sections \
        -DBLCAP_SOURCE_DIR="\"$ROOT_DIR/blcap\"" \
        "$ROOT_DIR/blcap/src/main.cpp" \
        "$ROOT_DIR/blcap/src/os.cpp" \
        "$ROOT_DIR/blcap/src/utils.cpp" \
        $DEAD_STRIP_LDFLAGS -o "$out"
    strip_binary "$out"
}

build_bldiff() {
    echo "==> [2/5] Building bldiff ($TARGET_PLATFORM)..."
    local out="$STAGE_DIR/bldiff${EXE_EXT}"
    (
        cd "$ROOT_DIR/bldiff"
        CGO_ENABLED=0 GOOS="$GOOS_VAL" GOARCH="$GOARCH_VAL" \
            go build -trimpath -ldflags="-s -w" -o "$out" .
    )
}

build_rust_tool() {
    local dir_name="$1"
    local bin_name="$2"
    local step_label="$3"
    echo "==> [$step_label] Building $bin_name ($TARGET_PLATFORM)..."
    local out="$STAGE_DIR/${bin_name}${EXE_EXT}"
    local -a cargo_args=(build --release)
    local bin_src="$ROOT_DIR/$dir_name/target/release/${bin_name}${EXE_EXT}"

    if [ "$IS_CROSS" -eq 1 ]; then
        cargo_args+=(--target "$RUST_TARGET")
        bin_src="$ROOT_DIR/$dir_name/target/$RUST_TARGET/release/${bin_name}${EXE_EXT}"
    fi

    (
        cd "$ROOT_DIR/$dir_name"
        CARGO_PROFILE_RELEASE_OPT_LEVEL=z \
        CARGO_PROFILE_RELEASE_LTO=true \
        CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1 \
        CARGO_PROFILE_RELEASE_STRIP=symbols \
        PKG_CONFIG_ALLOW_CROSS=1 \
            cargo "${cargo_args[@]}"
    )
    cp "$bin_src" "$out"
    strip_binary "$out"
}

build_blmake() {
    echo "==> [5/5] Building blmake from blmake-pro ($TARGET_PLATFORM)..."
    local out="$STAGE_DIR/blmake${EXE_EXT}"
    (
        cd "$ROOT_DIR/blmake-pro"
        if [ "$IS_CROSS" -eq 0 ]; then
            make all
            cp "bin/release/blmake${EXE_EXT}" "$out"
        else
            case "$TARGET_OS" in
                windows)
                    CC="$TARGET_CC" make -f Bootstrap.mak mingw PLATFORM=x64 CONFIG=release
                    cp "bin/release/blmake.exe" "$out"
                    ;;
                macos)
                    local pm_arch="x64"
                    [ "$TARGET_ARCH" = "arm64" ] && pm_arch="ARM64"
                    CC="$TARGET_CC" make -f Bootstrap.mak osx PLATFORM="$pm_arch" CONFIG=release
                    cp "bin/release/blmake" "$out"
                    ;;
                linux)
                    CC="$TARGET_CC" make -f Bootstrap.mak linux CONFIG=release
                    cp "bin/release/blmake" "$out"
                    ;;
                freebsd)
                    CC="$TARGET_CC" make -f Bootstrap.mak bsd CONFIG=release
                    cp "bin/release/blmake" "$out"
                    ;;
            esac
        fi
    )
    strip_binary "$out"
}

declare -a PACK_SPECS=()

if [ "$SKIP_SUBTOOLS" -eq 0 ]; then
    for tool in $SELECTED_TOOLS; do
        set +e
        case "$tool" in
            blcap)  build_blcap ;;
            bldiff) build_bldiff ;;
            blfmt)  build_rust_tool "blfmt" "blfmt" "3/5" ;;
            blconv) build_rust_tool "blconv" "blconv" "4/5" ;;
            blmake|blmake-pro)
                tool="blmake"
                build_blmake
                ;;
            *)
                echo "error: unknown tool '$tool'" >&2
                exit 1
                ;;
        esac
        rc=$?
        set -e
        if [ "$rc" -ne 0 ]; then
            if [ "$SKIP_MISSING" -eq 1 ]; then
                echo "warning: skipping '$tool' (build failed / missing target sysroot libraries)" >&2
                continue
            fi
            echo "error: failed building '$tool' for $TARGET_PLATFORM" >&2
            exit "$rc"
        fi
        PACK_SPECS+=("${tool}=${STAGE_DIR}/${tool}${EXE_EXT}")
    done
else
    for tool in $SELECTED_TOOLS; do
        [ "$tool" = "blmake-pro" ] && tool="blmake"
        if [ -f "${STAGE_DIR}/${tool}${EXE_EXT}" ]; then
            PACK_SPECS+=("${tool}=${STAGE_DIR}/${tool}${EXE_EXT}")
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
    $TARGET_CC -Os -Wall -Wextra -ffunction-sections -fdata-sections \
        -DBLAND_EMBEDDED_PAK=1 -I"$ZLIB_DIR" $TARGET_LZMA_CFLAGS \
        "$ROOT_DIR/main.c" "$EMBED_C" "${ZLIB_DEC_SRCS[@]}" \
        $DEAD_STRIP_LDFLAGS $TARGET_LZMA_LIBS -o "$FINAL_OUT"
    strip_binary "$FINAL_OUT"
else
    STUB_BIN="$BUILD_DIR/blandtools-stub${EXE_EXT}"
    echo "==> Compiling orchestrator stub ($TARGET_PLATFORM)..."
    $TARGET_CC -Os -Wall -Wextra -ffunction-sections -fdata-sections \
        -I"$ZLIB_DIR" $TARGET_LZMA_CFLAGS \
        "$ROOT_DIR/main.c" "${ZLIB_DEC_SRCS[@]}" \
        $DEAD_STRIP_LDFLAGS $TARGET_LZMA_LIBS -o "$STUB_BIN"
    strip_binary "$STUB_BIN"

    echo "==> Packing compressed subtools into $FINAL_OUT..."
    "$PACKER_BIN" --codec "$CODEC" --arch "$TARGET_ARCH" \
        --stub "$STUB_BIN" --out "$FINAL_OUT" "${PACK_SPECS[@]}"

    if [ "$TARGET_OS" = "macos" ] && command -v codesign >/dev/null 2>&1; then
        codesign --force --sign - "$FINAL_OUT"
    fi
fi

# Copy host build to root ./blandtools for immediate local usage
if [ "$IS_CROSS" -eq 0 ]; then
    cp "$FINAL_OUT" "$ROOT_DIR/blandtools${EXE_EXT}"
    chmod +x "$ROOT_DIR/blandtools${EXE_EXT}" 2>/dev/null || true
    echo "==> Ready: $ROOT_DIR/blandtools${EXE_EXT} ($(du -h "$ROOT_DIR/blandtools${EXE_EXT}" | awk '{print $1}'))"
else
    echo "==> Ready: $FINAL_OUT ($(du -h "$FINAL_OUT" | awk '{print $1}'))"
fi
