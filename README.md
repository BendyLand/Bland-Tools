# bland-tools (`blandtools`)

`bland-tools` consolidates all of my custom command-line tools under a single umbrella repository—and compiles them into one portable, space-optimized executable (`blandtools`)—so everything lives in one place and is easy to find, clone, and install on any machine.

## Why This Exists

Over time, building separate standalone utilities (`blfmt`, `bldiff`, `blmake`, `blconv`, `blcap`, `blmath`) across different languages (C, C++, Rust, Go, Odin) makes them harder to discover, keep track of, and set up on a new environment.

`bland-tools` solves both sides of that problem:
1. **One place to find everything**: Every tool is linked here as a tracked Git submodule, so browsing or cloning `bland-tools` gives you the entire suite at once—while still letting each individual project evolve independently in its own repository.
2. **One binary to carry around**: Instead of installing and managing six separate executables per platform, `blandtools` packs compressed builds of every sub-tool inside itself and dispatches commands straight to the right tool (or acts as a transparent passthrough to whichever default tool you `use` most right now).

### Included Tools

| Tool | Language | Description |
| :--- | :--- | :--- |
| **`blcap`** | C++20 + C11 (`whisper.cpp`) | Automatic video captioning & SRT subtitle generator with embedded in-process Whisper inference and built-in `blcap setup` / `blcap models` provisioning |
| **`blconv`** | Rust + C | Universal format converter for images (including HEIC/WebP), audio, video, PDFs, Markdown, and data (`json`/`yaml`/`toml`/`xml`/`csv`) |
| **`bldiff`** | Go | Clean terminal side-by-side & visual marker diff viewer |
| **`blfmt`** | Rust + Tree-sitter | AST-driven C, C++, and plain-text formatter |
| **`blmake`** | C + embedded Lua | Zero-dependency C/C++ build system and multi-backend project generator (`CMake`, `Make`, `Ninja`, `VS`, `Xcode`, `compdb`) |
| **`blmath`** | Odin | Fast CLI math & statistics utility (`add`, `sub`, `mult`, `div`, `mod`, `mean`, `median`, `range`, `sort`, `rsort`) |

---

## Orchestrator Usage

Once built, `blandtools` contains all six tools inside a single executable (~4.3 MB). Every tool can be invoked either by its full `bl`-prefixed name (`blfmt`, `bldiff`, `blmake`, `blconv`, `blcap`, `blmath`) or its short generic name (`fmt`, `diff`, `make`, `conv`, `cap`, `math`)—ideal when aliasing or linking `blandtools` as `bl`:

```bash
# Run any included tool by full name OR short generic name
blandtools blfmt file.c        # or: blandtools fmt file.c
blandtools bldiff old.c new.c  # or: blandtools diff old.c new.c
blandtools blmake build        # or: blandtools make build
blandtools blconv a.png b.webp # or: blandtools conv a.png b.webp
blandtools blcap video.mp4     # or: blandtools cap video.mp4
blandtools blmath add 10 5 3   # or: blandtools math add 10 5 3

# Alias or symlink 'bl -> blandtools' for ultra-short commands:
alias bl='blandtools'
bl fmt -w src/main.c
bl diff old.c new.c
bl math mean 4 8 15 16 23 42
bl cap setup --model base.en-q5_1

# Pin a default tool (accepts full or short name) so blandtools/bl acts as a direct passthrough
bl use fmt
bl file.c                      # Executes: blfmt file.c
bl -w src/main.c               # Executes: blfmt -w src/main.c

# Check or clear the active default tool
bl use
bl use --clear                 # Aliases: none, reset, unuse

# Optional: create direct symlinks (bl, blcap, blconv, bldiff, blfmt, blmake, blmath -> blandtools)
blandtools --bland-links ~/.local/bin

# Inspect embedded tool sizes, compression savings, and cache status
blandtools --bland-list
```

---

## Repository & Submodule Maintenance

Each child directory remains a normal Git repository attached to its `main` branch, so you can work inside any individual tool on its own (`cd blfmt && git commit && git push`) **or** update everything at once from the parent repo with `./scripts/repos.sh`:

```bash
# View branch, commit, cleanliness, and upstream delta across parent + all tools
./scripts/repos.sh status

# Pull latest changes for one specific tool—or all tools at once
./scripts/repos.sh pull blfmt
./scripts/repos.sh pull

# Pull updates and stage/commit the updated submodule pointers in bland-tools
./scripts/repos.sh sync --commit

# Push local commits from one (or all) child repositories
./scripts/repos.sh push blfmt

# Initialize all child repos after a fresh clone of bland-tools
./scripts/repos.sh init
```

*(Makefile shortcuts: `make status`, `make pull`, `make sync`, `make init-repos`.)*

---

## Building & Cross-Platform Setup

Building compiles each child project in release mode with size optimizations (`-Os`/`opt-level=z`, LTO, dead-section GC, `-ldflags="-s -w"`, symbol stripping), compresses each binary using executable-aware **BCJ branch filtering + LZMA2-9e** (falling back automatically to pure-C **BCJ + DEFLATE-9** via vendored `zlib` when `liblzma` is unavailable), and bundles them into `blandtools`:

```bash
# Build everything for the current host (Linux, macOS, FreeBSD, or MSYS2)
make                      # or: ./scripts/build.sh

# Fast repack after modifying main.c or tools/pack.c without rebuilding child tools
make orchestrator

# Install blandtools (and optional per-tool symlinks) into ~/.local/bin
make install
make install-links

# Target / cross-platform builds
./scripts/setup-cross.sh                          # Install local cross-compilers & macOS SDK once
./scripts/build.sh --platform linux-x86_64
./scripts/build.sh --platform linux-arm64
./scripts/build.sh --platform macos-x86_64
./scripts/build.sh --platform macos-arm64
./scripts/build.sh --platform windows-x86_64
./scripts/build.sh --platform windows-arm64

# Pull latest submodules, build all 6 targets, and package GitHub Release .tar.gz archives
make release                                      # or: ./scripts/build-release.sh
```

On native Windows (PowerShell with MSVC or MinGW):

```powershell
.\scripts\build.ps1 -Arch x86_64
```

Cross-platform CMake ([CMakeLists.txt](CMakeLists.txt)), `blmake` ([blmake.lua](blmake.lua)), and a multi-OS GitHub Actions build matrix ([.github/workflows/release.yml](.github/workflows/release.yml) covering Linux, macOS, and Windows) are also configured.

---

## How Space Optimization & Loading Work

Rather than embedding raw uncompressed binaries into a huge C array, `blandtools` keeps both disk and memory overhead minimal:
1. **Executable BCJ + LZMA2/DEFLATE Compression**: `tools/pack.c` inspects ELF, Mach-O, and PE headers to apply x86 (`E8`/`E9`) or ARM64 (`BL`) relative-call filtering before compression, cutting the combined binary footprint by ~77% (and >85% compared to unstripped builds) with CRC-32 and 64-bit FNV-1a integrity verification.
2. **Seek-Only Indexed Trailer**: At startup, `blandtools` reads only a 32-byte footer and ~360-byte table of contents from the end of its own executable—unused sub-tools are never read or mapped into memory.
3. **Lazy Content-Addressed Cache & Zero-Disk `memfd` Mode**: Tools are unpacked on demand to `~/.cache/blandtools/<tool>-<hash>` only when first invoked (automatically pruning older hashes after upgrades), so subsequent runs execute directly via `execv` in under a millisecond. On read-only Linux filesystems—or whenever `BLANDTOOLS_EXEC=memfd` is set—`blandtools` decompresses straight into an anonymous kernel `memfd` and executes purely from RAM without writing to disk.
