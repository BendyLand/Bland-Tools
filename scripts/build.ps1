# scripts/build.ps1 - Native Windows build script for blandtools (MSVC or MinGW).
# Rebuilds blcap, blconv, bldiff, blfmt, blmake, and blmath, then packs blandtools.exe.

param(
    [string]$Arch = "x86_64",
    [string[]]$Tools = @("blcap", "blconv", "bldiff", "blfmt", "blmake", "blmath"),
    [string]$Codec = "auto",
    [switch]$OrchestratorOnly,
    [switch]$SkipUnavailable
)

$ErrorActionPreference = "Stop"
$RootDir = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
Set-Location $RootDir

$TargetPlatform = "windows-$Arch"
$BuildDir = Join-Path $RootDir "build\$TargetPlatform"
$StageDir = Join-Path $BuildDir "stage"
$DistDir  = Join-Path $RootDir "dist\$TargetPlatform"
New-Item -ItemType Directory -Force -Path $BuildDir, $StageDir, $DistDir | Out-Null

$ZlibDir = Join-Path $RootDir "blmake\contrib\zlib"
$ZlibDec = @("adler32.c","crc32.c","inffast.c","inflate.c","inftrees.c","uncompr.c","zutil.c") |
    ForEach-Object { Join-Path $ZlibDir $_ }
$ZlibEnc = $ZlibDec + (@("compress.c","deflate.c","trees.c") | ForEach-Object { Join-Path $ZlibDir $_ })

$UseMsvc = [bool](Get-Command cl.exe -ErrorAction SilentlyContinue)

function Build-Subtool([string]$Name) {
    $Out = Join-Path $StageDir "$Name.exe"
    switch ($Name) {
        "blcap" {
            Write-Host "==> Building blcap + embedded whisper.cpp..."
            $WDir = "blcap\third_party\whisper"
            $ObjDir = Join-Path $BuildDir "blcap-obj"
            New-Item -ItemType Directory -Force -Path $ObjDir | Out-Null

            $Incs = @(
                "$WDir\include",
                "$WDir\src",
                "$WDir\ggml\include",
                "$WDir\ggml\src",
                "$WDir\ggml\src\ggml-cpu",
                "blcap\src"
            )
            $CSrcs = @(
                "$WDir\ggml\src\ggml.c",
                "$WDir\ggml\src\ggml-alloc.c",
                "$WDir\ggml\src\ggml-quants.c",
                "$WDir\ggml\src\ggml-cpu\ggml-cpu.c",
                "$WDir\ggml\src\ggml-cpu\quants.c"
            )
            $CxxSrcs = @(
                "$WDir\ggml\src\ggml.cpp",
                "$WDir\ggml\src\ggml-backend.cpp",
                "$WDir\ggml\src\ggml-backend-meta.cpp",
                "$WDir\ggml\src\ggml-backend-dl.cpp",
                "$WDir\ggml\src\ggml-backend-reg.cpp",
                "$WDir\ggml\src\ggml-opt.cpp",
                "$WDir\ggml\src\ggml-threading.cpp",
                "$WDir\ggml\src\gguf.cpp",
                "$WDir\ggml\src\ggml-cpu\ggml-cpu.cpp",
                "$WDir\ggml\src\ggml-cpu\repack.cpp",
                "$WDir\ggml\src\ggml-cpu\hbm.cpp",
                "$WDir\ggml\src\ggml-cpu\traits.cpp",
                "$WDir\ggml\src\ggml-cpu\amx\amx.cpp",
                "$WDir\ggml\src\ggml-cpu\amx\mmq.cpp",
                "$WDir\ggml\src\ggml-cpu\tiled\tiled.cpp",
                "$WDir\ggml\src\ggml-cpu\tiled\tiled-kernel.cpp",
                "$WDir\ggml\src\ggml-cpu\binary-ops.cpp",
                "$WDir\ggml\src\ggml-cpu\unary-ops.cpp",
                "$WDir\ggml\src\ggml-cpu\vec.cpp",
                "$WDir\ggml\src\ggml-cpu\ops.cpp",
                "$WDir\src\whisper.cpp",
                "$WDir\src\aneforge\whisper-aneforge.cpp",
                "blcap\src\main.cpp",
                "blcap\src\os.cpp",
                "blcap\src\utils.cpp"
            )
            if ($Arch -eq "arm64") {
                $CSrcs += "$WDir\ggml\src\ggml-cpu\arch\arm\quants.c"
                $CxxSrcs += "$WDir\ggml\src\ggml-cpu\arch\arm\repack.cpp"
            } else {
                $CSrcs += "$WDir\ggml\src\ggml-cpu\arch\x86\quants.c"
                $CxxSrcs += "$WDir\ggml\src\ggml-cpu\arch\x86\repack.cpp"
            }

            $Objs = @()
            if ($UseMsvc) {
                $IncFlags = $Incs | ForEach-Object { "/I$_" }
                $Defs = @(
                    "/DGGML_USE_CPU", "/DGGML_USE_CPU_REPACK", "/DGGML_SCHED_MAX_COPIES=4",
                    "/DWHISPER_VERSION=\`"1.9.6\`"", "/D_CRT_SECURE_NO_WARNINGS",
                    "/D_DISABLE_CONSTEXPR_MUTEX_CONSTRUCTOR", "/DNOMINMAX", "/D_USE_MATH_DEFINES", "/DNDEBUG"
                )
                $ArchFlags = if ($Arch -eq "arm64") { @() } else { @("/arch:AVX2", "/DGGML_AVX2", "/DGGML_FMA", "/DGGML_F16C", "/D__BMI2__", "/DGGML_BMI2") }
                foreach ($s in $CSrcs) {
                    $o = Join-Path $ObjDir (($s -replace '[\\/]', '__') + ".obj")
                    & cl.exe /nologo /std:c11 /O1 /utf-8 @ArchFlags @Defs @IncFlags /c $s "/Fo:$o"
                    if ($LASTEXITCODE -ne 0) { throw "cl.exe failed compiling $s" }
                    $Objs += $o
                }
                foreach ($s in $CxxSrcs) {
                    $o = Join-Path $ObjDir (($s -replace '[\\/]', '__') + ".obj")
                    & cl.exe /nologo /std:c++20 /O1 /EHsc /utf-8 @ArchFlags @Defs @IncFlags /c $s "/Fo:$o"
                    if ($LASTEXITCODE -ne 0) { throw "cl.exe failed compiling $s" }
                    $Objs += $o
                }
                & cl.exe /nologo /O1 @Objs "/Fe:$Out"
                if ($LASTEXITCODE -ne 0) { throw "cl.exe failed linking blcap.exe" }
            } else {
                $IncFlags = $Incs | ForEach-Object { "-I$_" }
                $Defs = @(
                    "-DGGML_USE_CPU", "-DGGML_USE_CPU_REPACK", "-DGGML_SCHED_MAX_COPIES=4",
                    "-DWHISPER_VERSION=\`"1.9.6\`"", "-D_CRT_SECURE_NO_WARNINGS",
                    "-D_DISABLE_CONSTEXPR_MUTEX_CONSTRUCTOR", "-DNOMINMAX", "-D_USE_MATH_DEFINES", "-DNDEBUG"
                )
                $ArchFlags = if ($Arch -eq "arm64") { @() } else { @("-msse4.2", "-mavx", "-mavx2", "-mf16c", "-mfma", "-mbmi2", "-DGGML_SSE42", "-DGGML_AVX", "-DGGML_AVX2", "-DGGML_F16C", "-DGGML_FMA", "-DGGML_BMI2") }
                foreach ($s in $CSrcs) {
                    $o = Join-Path $ObjDir (($s -replace '[\\/]', '__') + ".o")
                    & gcc -std=c11 -Os -ffunction-sections -fdata-sections @ArchFlags @Defs @IncFlags -c $s -o $o
                    if ($LASTEXITCODE -ne 0) { throw "gcc failed compiling $s" }
                    $Objs += $o
                }
                foreach ($s in $CxxSrcs) {
                    $o = Join-Path $ObjDir (($s -replace '[\\/]', '__') + ".o")
                    & g++ -std=c++20 -Os -ffunction-sections -fdata-sections @ArchFlags @Defs @IncFlags -c $s -o $o
                    if ($LASTEXITCODE -ne 0) { throw "g++ failed compiling $s" }
                    $Objs += $o
                }
                & g++ -Os -s -Wl,--gc-sections @Objs -lpthread -o $Out
                if ($LASTEXITCODE -ne 0) { throw "g++ failed linking blcap.exe" }
            }
        }
        "bldiff" {
            Write-Host "==> Building bldiff..."
            Push-Location "bldiff"
            try {
                $env:CGO_ENABLED = "0"
                $env:GOOS = "windows"
                $env:GOARCH = if ($Arch -eq "arm64") { "arm64" } else { "amd64" }
                & go build -trimpath -ldflags="-s -w" -o $Out .
            } finally { Pop-Location }
        }
        "blfmt" {
            Write-Host "==> Building blfmt..."
            Push-Location "blfmt"
            try {
                $env:CARGO_PROFILE_RELEASE_OPT_LEVEL = "z"
                $env:CARGO_PROFILE_RELEASE_LTO = "true"
                $env:CARGO_PROFILE_RELEASE_CODEGEN_UNITS = "1"
                $env:CARGO_PROFILE_RELEASE_STRIP = "symbols"
                & cargo build --release
                Copy-Item "target\release\blfmt.exe" $Out -Force
            } finally { Pop-Location }
        }
        "blconv" {
            Write-Host "==> Building blconv..."
            Push-Location "blconv"
            try {
                $env:CARGO_PROFILE_RELEASE_OPT_LEVEL = "z"
                $env:CARGO_PROFILE_RELEASE_LTO = "true"
                $env:CARGO_PROFILE_RELEASE_CODEGEN_UNITS = "1"
                $env:CARGO_PROFILE_RELEASE_STRIP = "symbols"
                & cargo build --release
                Copy-Item "target\release\blconv.exe" $Out -Force
            } finally { Pop-Location }
        }
        "blmake" {
            Write-Host "==> Building blmake..."
            Push-Location "blmake"
            try {
                if ($UseMsvc) {
                    & cmd.exe /c "Bootstrap.bat"
                } else {
                    & mingw32-make -f Bootstrap.mak mingw PLATFORM=x64 CONFIG=release
                }
                Copy-Item "bin\release\blmake.exe" $Out -Force
            } finally { Pop-Location }
        }
        "blmath" {
            Write-Host "==> Building blmath..."
            if ($Arch -eq "arm64") {
                throw "Odin does not currently expose a windows_arm64 target for blmath"
            }
            & odin build "blmath" -o:size -no-bounds-check -disable-assert -source-code-locations:none "-out:$Out"
            if ($LASTEXITCODE -ne 0) {
                throw "odin build failed for blmath (exit $LASTEXITCODE)"
            }
        }
    }
}

$PackSpecs = @()
foreach ($t in $Tools) {
    $Staged = Join-Path $StageDir "$t.exe"
    if (-not $OrchestratorOnly) {
        try {
            Build-Subtool $t
        } catch {
            if ($SkipUnavailable) {
                Write-Warning "Skipping '$t': $_"
                continue
            }
            throw
        }
    }
    if (-not (Test-Path $Staged)) {
        throw "Staged binary missing: $Staged"
    }
    $PackSpecs += "$t=$Staged"
}

$PackerExe = Join-Path $BuildDir "host-packer.exe"
$StubExe   = Join-Path $BuildDir "blandtools-stub.exe"
$FinalExe  = Join-Path $DistDir  "blandtools.exe"

Write-Host "==> Building packer & orchestrator stub..."
if ($UseMsvc) {
    & cl.exe /nologo /O2 /I"$ZlibDir" "tools\pack.c" @ZlibEnc "/Fe:$PackerExe"
    & cl.exe /nologo /O1 /I"$ZlibDir" "main.c" @ZlibDec "/Fe:$StubExe"
} else {
    & gcc -O2 -I"$ZlibDir" tools/pack.c @ZlibEnc -o $PackerExe
    & gcc -Os -s -I"$ZlibDir" main.c @ZlibDec -o $StubExe
}

Write-Host "==> Packing subtools into $FinalExe..."
& $PackerExe --codec $Codec --arch $Arch --stub $StubExe --out $FinalExe @PackSpecs

Copy-Item $FinalExe (Join-Path $RootDir "blandtools.exe") -Force
Write-Host "==> Ready: $(Join-Path $RootDir 'blandtools.exe')"
