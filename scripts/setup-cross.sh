#!/usr/bin/env bash
# scripts/setup-cross.sh - Install & configure local cross-compilation toolchains
# for building blandtools across Linux, Windows, and macOS (x86_64 + arm64).
#
# Installs user-local toolchains under ~/.local/share/blandtools-toolchains
# (no root/sudo required) and adds required Rust target triples via rustup:
#   - Zig 0.13.0 (C/C++ cross-compiler + glibc aarch64 sysroot + Mach-O linker)
#   - cargo-zigbuild (Rust + C cross-builder for linux-arm64 & macos-*)
#   - llvm-mingw UCRT (x86_64 + arm64 MinGW Clang/C++20 + Rust gnullvm linker)
#   - Odin compiler (for cross-target blmath builds when not already in PATH)
#   - MacOSX14.5.sdk (macOS framework headers & universal x86_64/arm64 .tbd stubs)

set -euo pipefail

TOOLCHAIN_ROOT="${BLANDTOOLS_TOOLCHAIN_DIR:-$HOME/.local/lib/blandtools-toolchains}"
LEGACY_TOOLCHAIN_ROOT="$HOME/.local/share/blandtools-toolchains"
LOCAL_BIN="$HOME/.local/bin"
CARGO_BIN="${CARGO_HOME:-$HOME/.cargo}/bin"
DL_DIR="$TOOLCHAIN_ROOT/.downloads"

export PATH="$TOOLCHAIN_ROOT/odin:$TOOLCHAIN_ROOT/zig:$TOOLCHAIN_ROOT/llvm-mingw/bin:$LOCAL_BIN:$CARGO_BIN:$PATH"

ODIN_VERSION="dev-2025-02"
ODIN_URL="https://github.com/odin-lang/Odin/releases/download/${ODIN_VERSION}/odin-linux-amd64-${ODIN_VERSION}.tar.gz"

ZIG_VERSION="0.13.0"
ZIG_URL="https://ziglang.org/download/${ZIG_VERSION}/zig-linux-x86_64-${ZIG_VERSION}.tar.xz"

CARGO_ZIGBUILD_VERSION="v0.19.7"
CARGO_ZIGBUILD_URL="https://github.com/rust-cross/cargo-zigbuild/releases/download/${CARGO_ZIGBUILD_VERSION}/cargo-zigbuild-${CARGO_ZIGBUILD_VERSION}.x86_64-unknown-linux-musl.tar.gz"

LLVM_MINGW_TAG="20240619"
LLVM_MINGW_NAME="llvm-mingw-${LLVM_MINGW_TAG}-ucrt-ubuntu-20.04-x86_64"
LLVM_MINGW_URL="https://github.com/mstorsjo/llvm-mingw/releases/download/${LLVM_MINGW_TAG}/${LLVM_MINGW_NAME}.tar.xz"

MACOS_SDK_URL="https://github.com/joseluisq/macosx-sdks/releases/download/14.5/MacOSX14.5.sdk.tar.xz"
MACOS_SDK_FALLBACK_URL="https://github.com/phracker/MacOSX-SDKs/releases/download/11.3/MacOSX11.3.sdk.tar.xz"

RUST_TARGETS=(
    x86_64-unknown-linux-gnu
    aarch64-unknown-linux-gnu
    x86_64-pc-windows-gnullvm
    aarch64-pc-windows-gnullvm
    x86_64-apple-darwin
    aarch64-apple-darwin
)

fetch_file() {
    local url="$1"
    local dest="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fL --retry 3 --connect-timeout 20 -o "$dest" "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -q --tries=3 -O "$dest" "$url"
    else
        echo "error: neither curl nor wget is installed" >&2
        return 1
    fi
}

check_only=0
if [ "${1:-}" = "--check" ]; then
    check_only=1
fi

check_ready() {
    command -v odin >/dev/null 2>&1 || return 1
    command -v zig >/dev/null 2>&1 || return 1
    command -v cargo-zigbuild >/dev/null 2>&1 || return 1
    command -v x86_64-w64-mingw32-clang >/dev/null 2>&1 || return 1
    command -v aarch64-w64-mingw32-clang >/dev/null 2>&1 || return 1
    [ -d "$TOOLCHAIN_ROOT/MacOSX.sdk/System/Library/Frameworks" ] || [ -n "${SDKROOT:-}" ] || return 1
    local installed
    installed="$(rustup target list --installed 2>/dev/null || true)"
    local t
    for t in "${RUST_TARGETS[@]}"; do
        printf '%s\n' "$installed" | grep -qx "$t" || return 1
    done
    return 0
}

if [ "$check_only" -eq 1 ]; then
    if check_ready; then
        exit 0
    else
        exit 1
    fi
fi

if [ -d "$LEGACY_TOOLCHAIN_ROOT" ] && [ ! -d "$TOOLCHAIN_ROOT" ]; then
    mkdir -p "$(dirname "$TOOLCHAIN_ROOT")"
    mv "$LEGACY_TOOLCHAIN_ROOT" "$TOOLCHAIN_ROOT"
fi

mkdir -p "$TOOLCHAIN_ROOT" "$LOCAL_BIN" "$CARGO_BIN" "$DL_DIR"
export TMPDIR="$DL_DIR"

# 1. Install Zig
if [ ! -x "$TOOLCHAIN_ROOT/zig/zig" ] && ! command -v zig >/dev/null 2>&1; then
    NeedZig=1
elif [ ! -x "$TOOLCHAIN_ROOT/zig/zig" ]; then
    NeedZig=1
else
    NeedZig=0
fi
if [ "$NeedZig" -eq 1 ]; then
    echo "==> Installing Zig ${ZIG_VERSION}..."
    archive="$DL_DIR/zig-${ZIG_VERSION}.tar.xz"
    fetch_file "$ZIG_URL" "$archive"
    rm -rf "$TOOLCHAIN_ROOT/zig" "$DL_DIR/zig-extract"
    mkdir -p "$DL_DIR/zig-extract"
    tar -xf "$archive" -C "$DL_DIR/zig-extract"
    mv "$DL_DIR"/zig-extract/zig-* "$TOOLCHAIN_ROOT/zig"
    rm -rf "$DL_DIR/zig-extract" "$archive"
    ln -sf "$TOOLCHAIN_ROOT/zig/zig" "$LOCAL_BIN/zig"
else
    echo "==> Zig already available: $TOOLCHAIN_ROOT/zig/zig ($("$TOOLCHAIN_ROOT/zig/zig" version))"
fi

# 2. Install cargo-zigbuild
if ! command -v cargo-zigbuild >/dev/null 2>&1; then
    echo "==> Installing cargo-zigbuild ${CARGO_ZIGBUILD_VERSION}..."
    archive="$DL_DIR/cargo-zigbuild.tar.gz"
    if fetch_file "$CARGO_ZIGBUILD_URL" "$archive"; then
        tar -xzf "$archive" -C "$CARGO_BIN"
        chmod +x "$CARGO_BIN/cargo-zigbuild"
        rm -f "$archive"
    else
        echo "    Falling back to 'cargo install cargo-zigbuild'..."
        cargo install cargo-zigbuild --locked
    fi
else
    echo "==> cargo-zigbuild already available: $(command -v cargo-zigbuild)"
fi

# 3. Install llvm-mingw (Windows x86_64 + arm64 UCRT toolchain)
if ! command -v x86_64-w64-mingw32-clang >/dev/null 2>&1 || ! command -v aarch64-w64-mingw32-clang >/dev/null 2>&1; then
    echo "==> Installing llvm-mingw (${LLVM_MINGW_TAG}, UCRT x86_64 + arm64)..."
    archive="$DL_DIR/${LLVM_MINGW_NAME}.tar.xz"
    fetch_file "$LLVM_MINGW_URL" "$archive"
    rm -rf "$TOOLCHAIN_ROOT/llvm-mingw" "$DL_DIR/mingw-extract"
    mkdir -p "$DL_DIR/mingw-extract"
    tar -xf "$archive" -C "$DL_DIR/mingw-extract"
    mv "$DL_DIR/mingw-extract/${LLVM_MINGW_NAME}" "$TOOLCHAIN_ROOT/llvm-mingw"
    rm -rf "$DL_DIR/mingw-extract" "$archive"
else
    echo "==> llvm-mingw already available: $(command -v x86_64-w64-mingw32-clang)"
fi

# 4. Install macOS SDK (headers + universal x86_64/arm64 .tbd stubs)
if [ ! -d "$TOOLCHAIN_ROOT/MacOSX.sdk/System/Library/Frameworks" ]; then
    echo "==> Installing MacOSX.sdk for macOS x86_64 & arm64 cross-linking..."
    archive="$DL_DIR/MacOSX.sdk.tar.xz"
    if ! fetch_file "$MACOS_SDK_URL" "$archive"; then
        echo "    Primary SDK mirror unavailable, trying fallback SDK mirror..."
        fetch_file "$MACOS_SDK_FALLBACK_URL" "$archive"
    fi
    rm -rf "$TOOLCHAIN_ROOT/MacOSX.sdk" "$DL_DIR/sdk-extract"
    mkdir -p "$DL_DIR/sdk-extract"
    tar -xf "$archive" -C "$DL_DIR/sdk-extract"
    sdk_extracted="$(find "$DL_DIR/sdk-extract" -maxdepth 2 -type d -name "MacOSX*.sdk" | head -n 1)"
    if [ -z "$sdk_extracted" ]; then
        echo "error: failed to locate extracted MacOSX*.sdk directory" >&2
        exit 1
    fi
    mv "$sdk_extracted" "$TOOLCHAIN_ROOT/MacOSX.sdk"
    rm -rf "$DL_DIR/sdk-extract" "$archive"
else
    echo "==> MacOSX.sdk already available: $TOOLCHAIN_ROOT/MacOSX.sdk"
fi

# 5. Install Odin compiler if not already installed
if ! command -v odin >/dev/null 2>&1; then
    echo "==> Installing Odin (${ODIN_VERSION})..."
    archive="$DL_DIR/odin-${ODIN_VERSION}.tar.gz"
    fetch_file "$ODIN_URL" "$archive"
    rm -rf "$TOOLCHAIN_ROOT/odin" "$DL_DIR/odin-extract"
    mkdir -p "$DL_DIR/odin-extract"
    tar -xzf "$archive" -C "$DL_DIR/odin-extract"
    odin_extracted="$(find "$DL_DIR/odin-extract" -maxdepth 2 -type f -name "odin" -exec dirname {} \; | head -n 1)"
    if [ -z "$odin_extracted" ]; then
        echo "error: failed to locate extracted odin directory" >&2
        exit 1
    fi
    mv "$odin_extracted" "$TOOLCHAIN_ROOT/odin"
    chmod +x "$TOOLCHAIN_ROOT/odin/odin"
    ln -sf "$TOOLCHAIN_ROOT/odin/odin" "$LOCAL_BIN/odin"
    rm -rf "$DL_DIR/odin-extract" "$archive"
else
    echo "==> Odin already available: $(command -v odin)"
fi

# 6. Install Rust cross-compilation targets & pre-fetch multi-OS crates
echo "==> Ensuring Rust target triples are installed..."
rustup target add "${RUST_TARGETS[@]}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
for rust_dir in blfmt blconv; do
    if [ -f "$ROOT_DIR/$rust_dir/Cargo.toml" ]; then
        cargo fetch --manifest-path "$ROOT_DIR/$rust_dir/Cargo.toml"
    fi
done

rm -rf "$DL_DIR"
echo "==> Cross-compilation toolchains ready under $TOOLCHAIN_ROOT"
