#!/usr/bin/env bash
# scripts/build-release.sh - Update all subcommand repositories, cross-compile all
# subcommands + blandtools orchestrator for Linux, Windows, and macOS (x86_64 & arm64),
# and package each blandtools binary into a GitHub Release-ready .tar.gz archive.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

DEFAULT_PLATFORMS="linux-x86_64 linux-arm64 windows-x86_64 windows-arm64 macos-x86_64 macos-arm64"
PLATFORMS="${PLATFORMS:-$DEFAULT_PLATFORMS}"
TOOLS="${TOOLS:-blcap blconv bldiff blfmt blmake blmath}"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/dist/releases}"
DO_UPDATE=1
DO_CLEAN=0
PRUNE_CARGO=0

print_usage() {
    cat <<EOF
Usage: ./scripts/build-release.sh [options]

Updates all child subcommand repositories to latest upstream commits, ensures
cross-compilation toolchains are installed, builds all subcommands + blandtools
across Linux, Windows, and macOS (x86_64 & arm64), and packages each binary as
blandtools-<os>-<arch>.tar.gz for GitHub Releases.

Options:
  --platforms "<list>"   Space-separated targets to build
                         (default: "$DEFAULT_PLATFORMS")
  --tools "<list>"       Space-separated subtools to bundle
                         (default: "$TOOLS")
  --out-dir <dir>        Output directory for .tar.gz archives
                         (default: dist/releases)
  --no-update            Skip pulling latest upstream commits for submodules
  --clean                Clean build/ and dist/ before starting
  --prune-cargo          Remove per-target Cargo intermediates after each target
  -h, --help             Show this help message
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --platforms)   PLATFORMS="${2:?missing platform list}"; shift 2 ;;
        --tools)       TOOLS="${2:?missing tools list}"; shift 2 ;;
        --out-dir)     OUT_DIR="${2:?missing output directory}"; shift 2 ;;
        --no-update)   DO_UPDATE=0; shift ;;
        --clean)       DO_CLEAN=1; shift ;;
        --prune-cargo) PRUNE_CARGO=1; shift ;;
        -h|--help)     print_usage; exit 0 ;;
        *)
            echo "error: unknown option '$1'" >&2
            print_usage >&2
            exit 1
            ;;
    esac
done

# -------------------------------------------------------------------------
# 1. Ensure all subcommand codebases are initialized & up to date
# -------------------------------------------------------------------------
if [ "$DO_UPDATE" -eq 1 ]; then
    echo "========================================================================"
    echo "==> [Step 1/4] Updating all subcommand repositories to latest upstream..."
    echo "========================================================================"
    ./scripts/repos.sh pull --autostash
    ./scripts/repos.sh status
else
    echo "==> [Step 1/4] Skipping submodule git pull (--no-update)"
fi

# -------------------------------------------------------------------------
# 2. Ensure cross-compilation toolchains & SDKs are ready
# -------------------------------------------------------------------------
echo ""
echo "========================================================================"
echo "==> [Step 2/4] Verifying cross-compilation toolchains..."
echo "========================================================================"
if ! ./scripts/setup-cross.sh --check; then
    ./scripts/setup-cross.sh
else
    echo "==> All cross-compilers, macOS SDK, and Rust targets are installed."
fi

if [ "$DO_CLEAN" -eq 1 ]; then
    echo "==> Cleaning previous build/ and dist/ directories..."
    rm -rf "$ROOT_DIR/build" "$ROOT_DIR/dist"
fi

mkdir -p "$OUT_DIR"
OUT_DIR_ABS="$(cd "$OUT_DIR" && pwd)"

# -------------------------------------------------------------------------
# 3. Build all subcommands + blandtools orchestrator & package .tar.gz
# -------------------------------------------------------------------------
echo ""
echo "========================================================================"
echo "==> [Step 3/4] Building & packaging targets: $PLATFORMS"
echo "========================================================================"

declare -a BUILT_ARCHIVES=()
EXTRA_BUILD_ARGS=()
if [ "$PRUNE_CARGO" -eq 1 ]; then
    EXTRA_BUILD_ARGS+=(--prune-cargo)
fi

for platform in $PLATFORMS; do
    echo ""
    echo "------------------------------------------------------------------------"
    echo "==> Building release target: $platform"
    echo "------------------------------------------------------------------------"
    ./scripts/build.sh \
        --platform "$platform" \
        --tools "$TOOLS" \
        --package-tgz "$OUT_DIR_ABS" \
        "${EXTRA_BUILD_ARGS[@]}"
    BUILT_ARCHIVES+=("blandtools-${platform}.tar.gz")
done

# -------------------------------------------------------------------------
# 4. Generate SHA256SUMS.txt & run smoke checks
# -------------------------------------------------------------------------
echo ""
echo "========================================================================"
echo "==> [Step 4/4] Verifying archives & generating SHA256SUMS.txt..."
echo "========================================================================"

(
    cd "$OUT_DIR_ABS"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "${BUILT_ARCHIVES[@]}" > SHA256SUMS.txt
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "${BUILT_ARCHIVES[@]}" > SHA256SUMS.txt
    fi
)

# Run quick host smoke test if native binary was built
if [ -x "$ROOT_DIR/blandtools" ]; then
    "$ROOT_DIR/blandtools" --bland-list
fi

echo ""
echo "==> Release artifacts ready in: $OUT_DIR_ABS"
printf "  %-38s %-10s %s\n" "ARCHIVE" "SIZE" "CONTENTS"
printf "  %-38s %-10s %s\n" "-------" "----" "--------"
for archive in "${BUILT_ARCHIVES[@]}"; do
    full="$OUT_DIR_ABS/$archive"
    sz="$(du -h "$full" | awk '{print $1}')"
    entries="$(tar -tzf "$full" | paste -sd ',' -)"
    printf "  %-38s %-10s %s\n" "$archive" "$sz" "$entries"
done
if [ -f "$OUT_DIR_ABS/SHA256SUMS.txt" ]; then
    echo ""
    echo "==> SHA-256 Checksums ($OUT_DIR_ABS/SHA256SUMS.txt):"
    sed 's/^/  /' "$OUT_DIR_ABS/SHA256SUMS.txt"
fi
