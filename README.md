# bland-tools (`blandtools`)

Unified parent repository and self-contained multi-tool orchestrator bundling:

- **`blcap`** — Automatic video captioning & SRT subtitle tool (C++20)
- **`blconv`** — Universal media, document, PDF, image, and data converter (Rust + C)
- **`bldiff`** — Side-by-side & visual terminal diff tool (Go)
- **`blfmt`** — AST-driven C, C++, and text formatter (Rust + Tree-sitter)
- **`blmake`** — Dependency-free C/C++ build tool & multi-backend generator (C + embedded Lua, tracked in `blmake-pro/`)

---

## 1. Repository & Submodule Maintenance

Each child project is registered as a Git submodule tracking its upstream `main` branch, so you can work inside any individual tool directory directly with standard `git` commands **or** manage all tools at once from the parent repo via `./scripts/repos.sh`:

```bash
# Check branch, commit, working-tree cleanliness, and upstream delta across all repos
./scripts/repos.sh status

# Update a single tool from its remote
./scripts/repos.sh pull blfmt

# Update ALL child tools at once (stays attached to 'main', no detached HEADs)
./scripts/repos.sh pull

# Pull updates and stage/commit updated submodule pointers in the parent repo
./scripts/repos.sh sync --commit

# Push local commits made inside one (or all) child repositories
./scripts/repos.sh push blfmt

# After cloning bland-tools fresh on another machine
./scripts/repos.sh init
```

*(Equivalent `Makefile` shortcuts: `make status`, `make pull`, `make sync`, `make init-repos`.)*

---

## 2. Building & Cross-Platform Configuration

Building rebuilds each child binary with size optimizations (`-Os`/`opt-level=z`, LTO, linker section GC, `-ldflags="-s -w"`, symbol stripping), compresses each executable using architecture-specific **BCJ branch filtering + LZMA2-9e** (with a zero-dependency pure-C **BCJ + DEFLATE-9** fallback via vendored `zlib`), and packs them into a single `blandtools` binary:

```bash
# Native host build (Linux, macOS, FreeBSD, or MSYS2)
make                      # or: ./scripts/build.sh

# Repack orchestrator only (after editing main.c / tools/pack.c)
make orchestrator

# Target/cross-platform build
./scripts/build.sh --platform linux-x86_64
./scripts/build.sh --platform linux-arm64 --skip-unavailable
./scripts/build.sh --platform macos-arm64
./scripts/build.sh --platform windows-x86_64 --skip-unavailable
```

On native Windows (PowerShell with MSVC or MinGW):

```powershell
.\scripts\build.ps1 -Arch x86_64
```

Cross-platform CMake (`CMakeLists.txt`) and a multi-OS GitHub Actions build matrix (`.github/workflows/release.yml` covering `linux-x86_64`, `linux-arm64`, `macos-arm64`, `macos-x86_64`, and `windows-x86_64`) are also included.

---

## 3. Orchestrator Usage

```bash
# Direct dispatch to any embedded sub-binary
blandtools blfmt file.c
blandtools bldiff old.c new.c
blandtools blmake build
blandtools blconv input.png output.webp
blandtools blcap --check

# Configure a persistent default tool for passthrough
blandtools use blfmt
blandtools file.c              # Executes: blfmt file.c
blandtools use                 # Prints active default tool
blandtools use --clear         # Resets default tool (aliases: none, reset, unuse)

# Inspect embedded bundle sizes, compression ratios, and cache status
blandtools --bland-list

# Manage the lazy content-addressed binary cache
blandtools --bland-cache status
blandtools --bland-cache warm
blandtools --bland-cache clean

# Optional: create direct symlinks (blcap, blconv, bldiff, blfmt, blmake -> blandtools)
blandtools --bland-links ~/.local/bin

# Optional (Linux): execute purely from anonymous RAM via memfd_create + fexecve (0 disk writes)
BLANDTOOLS_EXEC=memfd blandtools blfmt file.c
```

---

## 4. Space Optimization & Intelligent Loading

1. **Build-Time Shrinking**: Each subtool is built with dead-code elimination, LTO, and stripped debug/symbol tables before packaging.
2. **Executable-Aware Compression**: `tools/pack.c` detects the target binary format (ELF, Mach-O, PE) to apply x86 (`E8`/`E9`) or ARM64 (`BL`) PC-relative address filtering ahead of LZMA2-9e / DEFLATE-9 compression, verifying CRC-32 and 64-bit FNV-1a hashes on round-trip.
3. **Seek-Only Indexed Trailer**: `blandtools` reads only the 32-byte footer and ~360-byte table of contents at startup—unused embedded tools are never decompressed or mapped into memory.
4. **Lazy Content-Addressed Cache + `memfd` Fallback**: On first invocation of a tool, only that tool's stream is decompressed and atomically persisted under `~/.cache/blandtools/<tool>-<hash>` (automatically pruning older hashes on upgrade), making subsequent invocations instant `execv` calls (<0.2 ms) with OS-shared text pages. On read-only Linux environments (or with `BLANDTOOLS_EXEC=memfd`), `blandtools` executes directly from memory via `memfd_create` + `fexecve`.
