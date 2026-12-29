<#
.SYNOPSIS
    Downloads all dependencies for VapourBox on Windows x64.

.DESCRIPTION
    This script downloads and sets up:
    - VapourSynth R78 (installed as a Python wheel; vspipe.exe rebuilt with a fix, task #68)
    - Python 3.12 embeddable (hosts the wheel and VSScript)
    - FFmpeg (latest GPL build)
    - VapourSynth plugins (mvtools, nnedi3cl, znedi3, eedi3m, fmtconv, miscfilters, dfttest, neo_f3kdb, cas, fft3dfilter, descratch, temporalmedian)
    - FFTW library (required by dfttest, fft3dfilter, dctfilter; installed into vs-plugins\)
    - Python packages (havsfunc, mvsfunc, adjust)
    - NNEDI3 weights
    - Patches havsfunc for API compatibility (mvtools, DFTTest, YCOCG, EEDI3CL fallback, ...)

.PARAMETER TargetDir
    The target directory for dependencies. Default: deps/windows-x64

.PARAMETER Tier
    CPU tier to build: v3 (x86-64-v3, Haswell and later; the default) or v2
    (anything older). See the tier block below.

.EXAMPLE
    .\download-deps-windows.ps1
    .\download-deps-windows.ps1 -Tier v2
    .\download-deps-windows.ps1 -TargetDir "C:\vapourbox\deps\windows-x64"
#>

param(
    [string]$TargetDir = "deps\windows-x64",
    [ValidateSet("v3", "v2")]
    [string]$Tier = "v3"
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"  # Speed up downloads

# Get script directory and project root
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ProjectRoot = Split-Path -Parent $ScriptDir
$FullTargetDir = Join-Path $ProjectRoot $TargetDir

# CPU tier (issue #92). The x86 bundle ships twice: v3 for x86-64-v3 CPUs
# (Haswell, 2013, and later) and v2 for anything older, chosen by the app from
# `vapourbox-worker --probe-cpu`. This block is the ONLY place the tier is
# interpreted; everything below reads these variables and never $Tier itself.
#   $ZsmoothCpu   zsmooth's baseline (upstream has no runtime dispatch)
# That is the whole difference on Windows: every other plugin in this bundle
# renders under Intel SDE emulating Sandy Bridge (AVX without AVX2) — see
# .github/workflows/probe-cpu-compat.yml. CPUs without AVX at all cannot be
# checked there (Microsoft's runtime trips SDE first), so they are unverified.
$ZsmoothCpu = if ($Tier -eq "v3") { "haswell" } else { "x86_64_v2" }

Write-Host "=== VapourBox Windows Dependency Downloader ===" -ForegroundColor Cyan
Write-Host "Target directory: $FullTargetDir"
Write-Host "CPU tier: $Tier"
Write-Host ""

# Both tiers build into the same directory (the tier lives in version.json, not
# the path), and every step skips what already exists. So building one tier
# over the other would keep the previous zsmooth and silently mix the bundles.
$ExistingVersionFile = Join-Path $FullTargetDir "version.json"
if (Test-Path $ExistingVersionFile) {
    $ExistingTier = (Get-Content $ExistingVersionFile -Raw | ConvertFrom-Json).tier
    if (-not $ExistingTier) { $ExistingTier = "v3" }
    if ($ExistingTier -ne $Tier) {
        throw "$FullTargetDir holds the $ExistingTier bundle; building $Tier over it would mix the two. Delete it first."
    }
}

# Create directory structure
$Directories = @(
    "$FullTargetDir\vapoursynth\vs-plugins",
    "$FullTargetDir\vapoursynth\Lib\site-packages",
    "$FullTargetDir\ffmpeg"
)

foreach ($Dir in $Directories) {
    if (-not (Test-Path $Dir)) {
        New-Item -ItemType Directory -Force -Path $Dir | Out-Null
        Write-Host "Created: $Dir" -ForegroundColor Gray
    }
}

# Temporary download directory
$TempDir = Join-Path $env:TEMP "vapourbox-deps"
if (-not (Test-Path $TempDir)) {
    New-Item -ItemType Directory -Force -Path $TempDir | Out-Null
}

# VapourSynth release and the embeddable Python it is installed into.
# The wheel is cp312-abi3, so any Python >= 3.12 works; keep this in step
# with the macOS and Linux bundles.
$VSRelease = "R78"
$PythonVersion = "3.12.10"
$PythonTag = "312"

# Every download goes through Invoke-WithRetry. Upstream hosts (GitHub's release
# CDN above all) sometimes time out with a 5xx or cut a transfer short; a few
# spaced retries ride that out instead of failing the whole build. Written as
# a loop rather than -MaximumRetryCount, which Windows PowerShell 5.1 lacks.
function Invoke-WithRetry {
    param([scriptblock]$Action, [string]$What, [int]$Attempts = 6, [int]$DelaySec = 15)
    for ($i = 1; ; $i++) {
        try { return & $Action }
        catch {
            if ($i -ge $Attempts) { throw }
            Write-Host "    $What failed (attempt $i of $Attempts): $($_.Exception.Message); retrying in $DelaySec s" -ForegroundColor Yellow
            Start-Sleep -Seconds $DelaySec
        }
    }
}

function Download-File {
    param([string]$Url, [string]$OutFile)
    Write-Host "  Downloading: $Url" -ForegroundColor Gray
    Invoke-WithRetry -What $Url { Invoke-WebRequest -Uri $Url -OutFile $OutFile -UseBasicParsing }
}

# =============================================================================
# 1. Python 3.12 embeddable + VapourSynth R78 wheel
# =============================================================================
# R74 turned VapourSynth into a Python package and R78 ships Windows purely as
# a wheel: VapourSynth64-Portable-R78.zip contains only wheel\, vspipe.bat,
# pip.bat and docs - no VSPipe.exe, no DLLs, no Python. The wheel itself is
# self-contained (vspipe.exe, libvapoursynth.dll, libvapoursynthfilters*.dll,
# vsscript.dll, vapoursynth.pyd), so the R73 flow - portable zip first, then
# bolt Python 3.8 on the side - no longer applies.
#
# This mirrors the official Install-Portable-VapourSynth-R78.ps1: unpack an
# embeddable Python, add Lib\site-packages to its ._pth, then install the
# wheel. We expand the wheel rather than bootstrapping pip into the embeddable
# interpreter; a wheel is a zip, this one has no .data payload and no scripts,
# and expanding keeps the build deterministic and offline-friendly.
#
# Python 3.12 is the floor R74 set (the wheel is cp312-abi3, so 3.12+ all work)
# and matches the macOS and Linux bundles. Pinned rather than probing for the
# newest patch, so the bundle is reproducible.
Write-Host ""
Write-Host "[1/7] Installing Python $PythonVersion embeddable + VapourSynth $VSRelease..." -ForegroundColor Yellow

$VSDir = "$FullTargetDir\vapoursynth"
$VSPipePath = "$VSDir\Lib\site-packages\vapoursynth\vspipe.exe"

if (-not (Test-Path $VSPipePath)) {
    # --- Python embeddable ---
    $PythonZip = Join-Path $TempDir "python-embed.zip"
    $PythonUrl = "https://www.python.org/ftp/python/$PythonVersion/python-$PythonVersion-embed-amd64.zip"
    Download-File -Url $PythonUrl -OutFile $PythonZip
    Expand-Archive -Path $PythonZip -DestinationPath $VSDir -Force
    Remove-Item $PythonZip -Force

    # The embeddable interpreter ignores site-packages unless its ._pth says so.
    @"
python$PythonTag.zip
.
Lib\site-packages
import site
"@ | Set-Content "$VSDir\python$PythonTag._pth"

    # --- VapourSynth wheel ---
    $VSZip = Join-Path $TempDir "vapoursynth.zip"
    $VSUrl = "https://github.com/vapoursynth/vapoursynth/releases/download/$VSRelease/VapourSynth64-Portable-$VSRelease.zip"
    Download-File -Url $VSUrl -OutFile $VSZip
    $VSTemp = Join-Path $TempDir "vs-portable"
    Expand-Archive -Path $VSZip -DestinationPath $VSTemp -Force
    Remove-Item $VSZip -Force

    $Wheel = Get-ChildItem "$VSTemp\wheel" -Filter "*.whl" | Select-Object -First 1
    if (-not $Wheel) {
        Write-Host "  ERROR: no wheel found in VapourSynth64-Portable-$VSRelease.zip" -ForegroundColor Red
        exit 1
    }
    # A wheel *is* a zip, but Expand-Archive validates the file extension and
    # rejects .whl outright ("is not a supported archive file format"), so copy
    # it to a .zip name first rather than unpacking in place.
    $WheelZip = Join-Path $TempDir "$($Wheel.BaseName).zip"
    Copy-Item $Wheel.FullName $WheelZip -Force
    Expand-Archive -Path $WheelZip -DestinationPath "$VSDir\Lib\site-packages" -Force
    Remove-Item $WheelZip -Force
    Remove-Item $VSTemp -Recurse -Force

    if (-not (Test-Path $VSPipePath)) {
        Write-Host "  ERROR: vspipe.exe missing after installing $($Wheel.Name)" -ForegroundColor Red
        exit 1
    }
    Write-Host "  VapourSynth $VSRelease installed (Python $PythonVersion)" -ForegroundColor Green
} else {
    Write-Host "  VapourSynth $VSRelease already installed" -ForegroundColor Gray
}

# =============================================================================
# 3. FFmpeg
# =============================================================================
Write-Host ""
Write-Host "[2/7] Downloading FFmpeg..." -ForegroundColor Yellow

$FFmpegZip = Join-Path $TempDir "ffmpeg.zip"
# FFmpeg major.minor series. THIS MUST MATCH the same pin in
# download-deps-{linux,macos}.sh — app/test/ffmpeg_version_pin_test.dart fails
# the push gate if the three drift. A per-OS FFmpeg is a per-OS encoder: the
# arguments in pipeline_executor.rs would then mean subtly different things
# depending on where the job ran.
#
# This was `ffmpeg-master-latest-win64-gpl.zip` until 2026-08-31 — an UNPINNED
# moving target, which is how Windows came to ship a post-9.0 master build
# while Linux was still pinned at 7.1.
#
# The series is the cross-platform contract; the BUILD is pinned exactly, with
# a SHA-256, the same build as download-deps-linux.sh (task #123). BtbN's
# rolling `latest` moved within 9.0 between deps 1.18.0-rc3 and rc4 and broke
# a heavy test. BtbN keeps a dated autobuild for only ~14 days, so the asset
# is mirrored on our `ffmpeg-mirror-v1` release, tried first; BtbN's dated tag
# is the fallback. See the pin block in download-deps-linux.sh for bumping.
$FFmpegSeries = "9.0"
$FFmpegBtbnBuild = "n9.0.2-963-g4d831360c9"
$FFmpegBtbnAutobuild = "autobuild-2026-11-25-12-41"
$FFmpegBtbnMirror = "https://github.com/StuartCameronCode/VapourBox/releases/download/ffmpeg-mirror-v1"
$FFmpegBtbnWin64Sha256 = "a6c8859872154486e18d674783debf7889d317462a98d6b847f9c3cce767993a"
$FFmpegAsset = "ffmpeg-$FFmpegBtbnBuild-win64-gpl-$FFmpegSeries.zip"
$FFmpegUrls = @(
    "$FFmpegBtbnMirror/$FFmpegAsset",
    "https://github.com/BtbN/FFmpeg-Builds/releases/download/$FFmpegBtbnAutobuild/$FFmpegAsset"
)

# The installed ffmpeg.exe is the pinned build when its first -version line
# names it ("ffmpeg version n9.0.2-963-g4d831360c9-20261125 ...").
function Test-PinnedFFmpeg {
    param([string]$Exe)
    if (-not (Test-Path $Exe)) { return $false }
    $line = & $Exe -version 2>$null | Select-Object -First 1
    return ($line -like "ffmpeg version $FFmpegBtbnBuild-*")
}

$InstalledFFmpeg = Join-Path (Join-Path $FullTargetDir "ffmpeg") "ffmpeg.exe"
if (-not (Test-PinnedFFmpeg $InstalledFFmpeg)) {
    if (Test-Path $InstalledFFmpeg) {
        Write-Host "  Replacing an FFmpeg that is not the pinned $FFmpegBtbnBuild" -ForegroundColor Yellow
    }
    $Fetched = $false
    foreach ($FFmpegUrl in $FFmpegUrls) {
        try {
            Download-File -Url $FFmpegUrl -OutFile $FFmpegZip
            $Got = (Get-FileHash -Path $FFmpegZip -Algorithm SHA256).Hash.ToLower()
            if ($Got -eq $FFmpegBtbnWin64Sha256) { $Fetched = $true; break }
            Write-Host "  WARNING: $FFmpegUrl has sha256 $Got, expected $FFmpegBtbnWin64Sha256" -ForegroundColor Yellow
        } catch {
            Write-Host "  WARNING: could not fetch $FFmpegUrl ($($_.Exception.Message))" -ForegroundColor Yellow
        }
    }
    if (-not $Fetched) {
        throw "Neither the mirror nor BtbN's $FFmpegBtbnAutobuild has $FFmpegAsset with SHA-256 $FFmpegBtbnWin64Sha256"
    }

    # Extract to temp, then copy just the binaries
    $FFmpegTempDir = Join-Path $TempDir "ffmpeg-extract"
    Expand-Archive -Path $FFmpegZip -DestinationPath $FFmpegTempDir -Force

    # Find the bin directory
    $BinDir = Get-ChildItem -Path $FFmpegTempDir -Recurse -Directory -Filter "bin" | Select-Object -First 1
    if ($BinDir) {
        Copy-Item "$($BinDir.FullName)\ffmpeg.exe" "$FullTargetDir\ffmpeg\" -Force
        Copy-Item "$($BinDir.FullName)\ffprobe.exe" "$FullTargetDir\ffmpeg\" -Force -ErrorAction SilentlyContinue
    }

    Remove-Item $FFmpegZip -Force
    Remove-Item $FFmpegTempDir -Recurse -Force

    # Fail the build if what landed is not the series we pinned. Without this,
    # an upstream URL change reintroduces cross-platform skew unnoticed.
    $InstalledFFmpeg = Join-Path (Join-Path $FullTargetDir "ffmpeg") "ffmpeg.exe"
    $FFmpegVersionLine = & $InstalledFFmpeg -version 2>$null | Select-Object -First 1
    if ($FFmpegVersionLine -notmatch '^ffmpeg version n?(\d+\.\d+)') {
        throw "Could not read a version from the installed ffmpeg.exe (got: $FFmpegVersionLine)"
    }
    if ($Matches[1] -ne $FFmpegSeries) {
        throw ("FFmpeg is $($Matches[1]) but this bundle pins $FFmpegSeries. Upstream moved " +
               "the URL to a different series. Update the series in ALL THREE " +
               "download-deps-* scripts together, or platforms drift.")
    }
    Write-Host "  FFmpeg $($Matches[1]) installed (matches the pinned $FFmpegSeries series)" -ForegroundColor Green
    if (-not (Test-PinnedFFmpeg $InstalledFFmpeg)) {
        throw "ffmpeg.exe is not the pinned build $FFmpegBtbnBuild (got: $FFmpegVersionLine)"
    }
    Write-Host "  FFmpeg build $FFmpegBtbnBuild (matches the pin)" -ForegroundColor Green
} else {
    Write-Host "  FFmpeg $FFmpegBtbnBuild already installed" -ForegroundColor Gray
}

# =============================================================================
# 4. VapourSynth Plugins (via 7z)
# =============================================================================
Write-Host ""
Write-Host "[3/7] Downloading VapourSynth plugins..." -ForegroundColor Yellow

# Check for 7-Zip
$7zPath = "C:\Program Files\7-Zip\7z.exe"
if (!(Test-Path $7zPath)) {
  $7zPath = $(where.exe 7z) 
}
$Has7z = Test-Path $7zPath

$PluginsDir = "$FullTargetDir\vapoursynth\vs-plugins"

# Plugins that require 7z extraction
$Plugins7z = @(
    @{
        Name = "mvtools"
        Url = "https://github.com/dubhater/vapoursynth-mvtools/releases/download/v24/vapoursynth-mvtools-v24-win64.7z"
        Check = "libmvtools.dll"
    },
    @{
        Name = "nnedi3cl"
        Url = "https://github.com/HomeOfVapourSynthEvolution/VapourSynth-NNEDI3CL/releases/download/r8/NNEDI3CL-r8.7z"
        Check = "NNEDI3CL.dll"
    },
    @{
        Name = "znedi3"
        Url = "https://github.com/sekrit-twc/znedi3/releases/download/r2.1/znedi3_r2.1.7z"
        Check = "vsznedi3.dll"
    },
    @{
        Name = "eedi3m"
        Url = "https://github.com/HomeOfVapourSynthEvolution/VapourSynth-EEDI3/releases/download/r8/EEDI3-r8.7z"
        Check = "EEDI3m.dll"
    },
    @{
        Name = "miscfilters"
        Url = "https://github.com/vapoursynth/vs-miscfilters-obsolete/releases/download/R2/miscfilters-r2.7z"
        Check = "MiscFilters.dll"
    },
    @{
        # core.ttmpsm.TTempSmooth - used by havsfunc MCTemporalDenoise
        Name = "ttempsmooth"
        Url = "https://github.com/HomeOfVapourSynthEvolution/VapourSynth-TTempSmooth/releases/download/r4.1/TTempSmooth-r4.1-win64.7z"
        Check = "TTempSmooth.dll"
    },
    @{
        Name = "neo_f3kdb"
        Url = "https://github.com/HomeOfAviSynthPlusEvolution/neo_f3kdb/releases/download/r10/neo_f3kdb_r10.7z"
        Check = "neo-f3kdb.dll"
    },
    @{
        Name = "cas"
        Url = "https://github.com/HomeOfVapourSynthEvolution/VapourSynth-CAS/releases/download/r2/CAS-r2.7z"
        Check = "CAS.dll"
    },
    @{
        Name = "deblock"
        Url = "https://github.com/HomeOfVapourSynthEvolution/VapourSynth-Deblock/releases/download/r6/Deblock-r6.7z"
        Check = "Deblock.dll"
    },
    @{
        Name = "awarpsharp2"
        Url = "https://github.com/dubhater/vapoursynth-awarpsharp2/releases/download/v4/vapoursynth-awarpsharp2-v4-win64.7z"
        Check = "libawarpsharp2.dll"
    },
    # Retinex is not here: r4's DLL appends the template's sigma to its own
    # defaults, so it is built from source in 4b6 (task #113).
    @{
        # FluxSmooth (core.flux.SmoothT / SmoothST), and what havsfunc's STPresso
        # calls internally. Pinned to v2 on every platform: this is the newest
        # tag with a published Windows binary, and Windows has no from-source
        # build path here, so macOS/Linux track the version Windows can get
        # rather than letting the same job denoise differently per OS.
        Name = "fluxsmooth"
        Url = "https://github.com/dubhater/vapoursynth-fluxsmooth/releases/download/v2/vapoursynth-fluxsmooth-v2-win64.7z"
        Check = "libfluxsmooth.dll"
    },
    @{
        Name = "removegrain"
        Url = "https://github.com/vapoursynth/vs-removegrain/releases/download/R1/removegrain-r1.7z"
        Check = "RemoveGrainVS.dll"
    },
    @{
        Name = "addgrain"
        Url = "https://github.com/HomeOfVapourSynthEvolution/VapourSynth-AddGrain/releases/download/r10/AddGrain-r10-win64.7z"
        Check = "AddGrain.dll"
    },
    @{
        Name = "vivtc"
        Url = "https://github.com/vapoursynth/vivtc/releases/download/R1/VIVTC-R1.7z"
        Check = "VIVTC.dll"
    },
    @{
        # core.descratch.DeScratch - vertical scratch removal (pipeline Pass 3).
        # Same upstream repo macOS builds from; R3 is the latest tag with a win64 asset.
        Name = "descratch"
        Url = "https://github.com/vapoursynth/descratch/releases/download/R3/descratch-r3.7z"
        Check = "DeScratch.dll"
    },
    @{
        # core.tmedian.TemporalMedian - used by the SpotLess filter (spotless.py).
        Name = "temporalmedian"
        Url = "https://github.com/dubhater/vapoursynth-temporalmedian/releases/download/v1/vapoursynth-temporalmedian-v1-win64.7z"
        Check = "libtemporalmedian.dll"
    },
    @{
        # core.fb.FillBorders - fills dead edges left by a capture.
        # Pinned to v2: tags v3 and v4 exist but publish NO release assets, and
        # this script has no from-source path, so macOS/Linux track v2 too
        # rather than letting the same job fill borders differently per OS.
        Name = "fillborders"
        Url = "https://github.com/dubhater/vapoursynth-fillborders/releases/download/v2/vapoursynth-fillborders-v2-win64.7z"
        Check = "libfillborders.dll"
    },
    @{
        # core.removedirt.RestoreMotionBlocks / SCSelect - dirt and spot removal.
        # The archive ships FOUR builds of the same DLL name: x64\, x64_Clang\,
        # x86\ and x86_Clang\. The generic $Win64 filter matches both x64 dirs,
        # so without Prefer the winner is decided by copy order and could change
        # between runs. Upstream states no preference between the MSVC and Clang
        # builds; pinning one is about determinism, not about which is better.
        Name = "removedirt"
        Url = "https://github.com/pinterf/RemoveDirt/releases/download/v1.1/RemoveDirt-1.1.7z"
        Check = "RemoveDirt.dll"
        Prefer = '(?i)x64_Clang'
    }
)

# Plugins with zip format. NOTE: fmtconv-r31.zip ships BOTH win32/fmtconv.dll and
# win64/fmtconv.dll under arch subfolders, so the copy loop below must pick win64
# (copying both would let win32 clobber the 64-bit DLL depending on file order).
#
# fmtconv upstream moved from GitHub to GitLab in Aug 2023 and no longer publishes
# GitHub release assets, so r31 comes from the author's site - that is the asset the
# official GitLab release for r31 links to. Keep this version in step with
# FMTCONV_TAG in download-deps-{macos,linux}.sh: r31 changed interlaced PAL-DV
# chroma placement, so a version skew between platforms would make the same job
# produce different chroma on Windows than on macOS/Linux. If this URL ever dies,
# deps-expected-plugins.json makes it a red build rather than a silent gap.
$PluginsZip = @(
    @{
        Name = "fmtconv"
        Url = "https://ldesoras.fr/src/vs/fmtconv-r31.zip"
        Check = "fmtconv.dll"
    }
    # KNLMeansCL is NOT here: it is a PyPI wheel, see the wheel section below.
    # zsmooth is NOT here: which build ships depends on the CPU tier. See
    # section 4a below.
    # FFT3DFilter is NOT here: it is built from source with a patch. See
    # section 4b2 below.
)

foreach ($Plugin in $Plugins7z) {
    if (-not (Test-Path "$PluginsDir\$($Plugin.Check)")) {
        Write-Host "  Downloading $($Plugin.Name)..." -ForegroundColor Gray

        if (-not $Has7z) {
            Write-Host "    Skipping (7-Zip not installed)" -ForegroundColor Yellow
            continue
        }

        try {
            $ArchiveFile = Join-Path $TempDir "$($Plugin.Name).7z"
            $ExtractDir = Join-Path $TempDir "$($Plugin.Name)-extract"

            Download-File -Url $Plugin.Url -OutFile $ArchiveFile
            & $7zPath x $ArchiveFile -o"$ExtractDir" -y | Out-Null

            # Prefer 64-bit DLLs when the archive ships per-arch folders (e.g.
            # neo_f3kdb_r10.7z ships x86\ + x64\). Get-ChildItem -Recurse copies
            # last-write-wins, and x86 sorts after x64, so without this the 32-bit
            # DLL clobbers the x64 one and fails to load with GetLastError 193
            # (ERROR_BAD_EXE_FORMAT). Same logic as the zip loop below.
            $Dlls = Get-ChildItem -Path $ExtractDir -Recurse -Filter "*.dll"
            $Win64 = $Dlls | Where-Object { $_.DirectoryName -match '(?i)win64|x64|amd64|x86_64' }
            if ($Win64) { $Dlls = $Win64 }
            # An archive can ship several x64 builds of the same DLL (RemoveDirt
            # has x64\ and x64_Clang\), in which case the filter above leaves the
            # choice to copy order. Prefer pins one.
            if ($Plugin.Prefer) {
                $Preferred = $Dlls | Where-Object { $_.FullName -match $Plugin.Prefer }
                if ($Preferred) { $Dlls = $Preferred }
            }
            $Dlls | ForEach-Object {
                Copy-Item $_.FullName $PluginsDir -Force
                Write-Host "    Copied: $($_.Name)" -ForegroundColor Gray
            }
            # Also copy nnedi3_weights.bin if present
            Get-ChildItem -Path $ExtractDir -Recurse -Filter "*.bin" | ForEach-Object {
                Copy-Item $_.FullName $PluginsDir -Force
                Write-Host "    Copied: $($_.Name)" -ForegroundColor Gray
            }

            Remove-Item $ArchiveFile -Force -ErrorAction SilentlyContinue
            Remove-Item $ExtractDir -Recurse -Force -ErrorAction SilentlyContinue
        } catch {
            Write-Host "    Failed: $_" -ForegroundColor Red
        }
    } else {
        Write-Host "  $($Plugin.Name) already installed" -ForegroundColor Gray
    }
}

foreach ($Plugin in $PluginsZip) {
    if (-not (Test-Path "$PluginsDir\$($Plugin.Check)")) {
        Write-Host "  Downloading $($Plugin.Name)..." -ForegroundColor Gray

        try {
            $ArchiveFile = Join-Path $TempDir "$($Plugin.Name).zip"
            $ExtractDir = Join-Path $TempDir "$($Plugin.Name)-extract"

            Download-File -Url $Plugin.Url -OutFile $ArchiveFile
            Expand-Archive -Path $ArchiveFile -DestinationPath $ExtractDir -Force

            # Prefer 64-bit DLLs when the archive ships per-arch folders (e.g.
            # fmtconv: win32/ + win64/) so a 32-bit DLL never clobbers the x64 one.
            $Dlls = Get-ChildItem -Path $ExtractDir -Recurse -Filter "*.dll"
            $Win64 = $Dlls | Where-Object { $_.DirectoryName -match '(?i)win64|x64|amd64|x86_64' }
            if ($Win64) { $Dlls = $Win64 }
            if ($Plugin.Prefer) {
                $Preferred = $Dlls | Where-Object { $_.FullName -match $Plugin.Prefer }
                if ($Preferred) { $Dlls = $Preferred }
            }
            $Dlls | ForEach-Object {
                Copy-Item $_.FullName $PluginsDir -Force
                Write-Host "    Copied: $($_.Name)" -ForegroundColor Gray
            }

            Remove-Item $ArchiveFile -Force -ErrorAction SilentlyContinue
            Remove-Item $ExtractDir -Recurse -Force -ErrorAction SilentlyContinue
        } catch {
            Write-Host "    Failed: $_" -ForegroundColor Red
        }
    } else {
        Write-Host "  $($Plugin.Name) already installed" -ForegroundColor Gray
    }
}

Write-Host "  Plugins installed" -ForegroundColor Green

# Verify every plugin DLL is 64-bit. A 32-bit DLL (e.g. when an archive ships
# x86\ + x64\ and the wrong one is picked) loads with GetLastError 193
# (ERROR_BAD_EXE_FORMAT) at VapourSynth autoload time — only a *warning*, so the
# VSPipe smoke test below won't catch it. Read the PE header machine field
# (0x8664 = AMD64, 0x14C = i386) and fail the build on any non-AMD64 DLL.
Write-Host "  Verifying plugin architectures (must be x64)..." -ForegroundColor Gray
$BadArch = @()
Get-ChildItem -Path $PluginsDir -Filter "*.dll" | ForEach-Object {
    $bytes = [System.IO.File]::ReadAllBytes($_.FullName)
    # e_lfanew at 0x3C points to the PE signature; machine is 4 bytes past it.
    $peOffset = [System.BitConverter]::ToInt32($bytes, 0x3C)
    $machine = [System.BitConverter]::ToUInt16($bytes, $peOffset + 4)
    if ($machine -ne 0x8664) {
        $BadArch += ("{0} (machine 0x{1:X})" -f $_.Name, $machine)
    }
}
if ($BadArch.Count -gt 0) {
    throw "Non-x64 plugin DLL(s) detected - bundle would fail to load them: $($BadArch -join ', ')"
}
Write-Host "  All plugin DLLs are x64" -ForegroundColor Green

# =============================================================================
# 4a. zsmooth — exactly one build, in vs-plugins
# =============================================================================
# core.zsmooth.CCD (also Cnr4 and a set of RemoveGrain/TemporalMedian-family
# filters). zsmooth has NO runtime dispatch: each build is compiled for one CPU
# baseline throughout, so a build above the machine's baseline loads fine and
# then dies with an illegal instruction (0xC000001D) the instant a filter runs.
# That is issue #82, reported on a Celeron J4105 and a Core i7 870, and it is
# silent: vspipe prints nothing, so the encode surfaces as ffmpeg reading an
# empty pipe.
#
# The tier block at the top picks $ZsmoothCpu: the author's haswell build for
# v3, or an x86_64_v2 build compiled here for v2 (SSE4.2/POPCNT, everything
# from Nehalem 2009 on; measured 1.4x slower than haswell on CCD and Cnr4,
# against 2-3x for plain x86_64). One build per bundle means it loads from
# vs-plugins like any other plugin; bundles up to 1.10.0 shipped both builds in
# a separate zsmooth\ directory for the worker to load by path.
#
# Keep ZSMOOTH_VERSION in step with download-deps-{macos,linux}.sh: a skew
# would make the same job produce different chroma per OS.
Write-Host ""
Write-Host "[4a/8] Installing zsmooth ($ZsmoothCpu)..." -ForegroundColor Yellow

$ZsmoothVersion = "0.19.0"
# Must satisfy zsmooth's build.zig.zon `minimum_zig_version`; 0.15.2 for 0.19.0.
$ZigVersion = "0.15.2"
$ZsmoothOut = "$PluginsDir\zsmooth.dll"
Remove-Item "$FullTargetDir\vapoursynth\zsmooth" -Recurse -Force -ErrorAction SilentlyContinue

if (Test-Path $ZsmoothOut) {
    Write-Host "  zsmooth.dll already installed" -ForegroundColor Gray
} elseif ($ZsmoothCpu -eq "haswell") {
    Write-Host "  Downloading zsmooth $ZsmoothVersion (haswell/AVX2)..." -ForegroundColor Gray
    try {
        $ZsZip = Join-Path $TempDir "zsmooth-haswell.zip"
        $ZsExtract = Join-Path $TempDir "zsmooth-haswell-extract"
        Download-File -Url "https://github.com/adworacz/zsmooth/releases/download/$ZsmoothVersion/zsmooth-x86_64-windows.zip" -OutFile $ZsZip
        Expand-Archive -Path $ZsZip -DestinationPath $ZsExtract -Force
        $Dll = Get-ChildItem -Path $ZsExtract -Recurse -Filter "zsmooth.dll" | Select-Object -First 1
        if (-not $Dll) { throw "no zsmooth.dll in the upstream archive" }
        Copy-Item $Dll.FullName $ZsmoothOut -Force
        Remove-Item $ZsZip -Force -ErrorAction SilentlyContinue
        Remove-Item $ZsExtract -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "    Installed: zsmooth.dll (haswell)" -ForegroundColor Gray
    } catch {
        Write-Host "    Failed: $_" -ForegroundColor Red
    }
} else {
    # The portable build has no upstream asset and must be compiled. Zig
    # cross-compiles with its own libc and builds zsmooth's fftw dependency
    # itself, so it needs no MSVC — only git and network access (zig build
    # fetches zsmooth's own Zig dependencies).
    Write-Host "  Building zsmooth $ZsmoothVersion ($ZsmoothCpu, runs without AVX2)..." -ForegroundColor Gray
    try {
        $ZigDir = Join-Path $TempDir "zig-toolchain"
        $ZigZip = Join-Path $TempDir "zig.zip"
        $ZsSrc = Join-Path $TempDir "zsmooth-src"
        Remove-Item $ZigDir, $ZsSrc -Recurse -Force -ErrorAction SilentlyContinue

        Download-File -Url "https://ziglang.org/download/$ZigVersion/zig-x86_64-windows-$ZigVersion.zip" -OutFile $ZigZip
        Expand-Archive -Path $ZigZip -DestinationPath $ZigDir -Force
        $ZigExe = (Get-ChildItem -Path $ZigDir -Recurse -Filter "zig.exe" | Select-Object -First 1).FullName
        if (-not $ZigExe) { throw "zig.exe not found in the toolchain archive" }

        # No `2>&1` on a native command: this script runs with
        # $ErrorActionPreference = "Stop", and in PowerShell 5.1 redirecting a
        # native executable's stderr wraps every line in a NativeCommandError —
        # so git's ordinary "Cloning into ..." progress becomes a terminating
        # error and the build "fails" having worked. Let git write where it
        # likes and judge it by its exit code.
        & git -c advice.detachedHead=false clone --quiet --depth 1 --branch $ZsmoothVersion https://github.com/adworacz/zsmooth.git $ZsSrc
        if ($LASTEXITCODE -ne 0) { throw "git clone of zsmooth failed (exit $LASTEXITCODE)" }

        Push-Location $ZsSrc
        try {
            # Quoted: PowerShell passes a bare -Dcpu=$ZsmoothCpu to a native command
            # literally, unexpanded.
            & $ZigExe build -Doptimize=ReleaseFast -Dtarget=x86_64-windows-gnu "-Dcpu=$ZsmoothCpu"
            if ($LASTEXITCODE -ne 0) { throw "zig build failed (exit $LASTEXITCODE)" }
        } finally {
            Pop-Location
        }

        $Built = Get-ChildItem -Path (Join-Path $ZsSrc "zig-out") -Recurse -Filter "zsmooth.dll" | Select-Object -First 1
        if (-not $Built) { throw "zig build produced no zsmooth.dll" }
        Copy-Item $Built.FullName $ZsmoothOut -Force
        Remove-Item $ZigZip -Force -ErrorAction SilentlyContinue
        Remove-Item $ZigDir, $ZsSrc -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "    Built: zsmooth.dll ($ZsmoothCpu)" -ForegroundColor Gray
    } catch {
        Write-Host "    Failed: $_" -ForegroundColor Red
    }
}

# Fail near the cause rather than at packaging: without zsmooth the Chroma
# Denoise pass is gone on every machine.
if (-not (Test-Path $ZsmoothOut)) {
    throw "zsmooth ($ZsmoothCpu) is missing"
}
Write-Host "  zsmooth: $ZsmoothCpu build present" -ForegroundColor Green

# =============================================================================
# 4b. FFTW Library (required by DFTTest, FFT3DFilter and DCTFilter)
# =============================================================================
# VapourSynth loads a plugin with its own directory as the search path, so the
# plugins find FFTW only in vs-plugins\. The copy in vapoursynth\ is not on
# that path. Up to deps 1.18.0-rc2, DCTFilter r2's 7z unpacked its own
# libfftw3f-3.dll into vs-plugins\, and DFTTest and FFT3DFilter loaded that
# one. Building DCTFilter from source (task #96) dropped the 7z, and all three
# plugins then failed to load (GetLastError 126) (task #90). So this section
# installs FFTW 3.3.5 into vs-plugins\ too, and fails the build without it.
Write-Host ""
Write-Host "[4b/8] Downloading FFTW library..." -ForegroundColor Yellow

$FFTWPath = "$FullTargetDir\vapoursynth\libfftw3f-3.dll"
$FFTWPluginPath = "$PluginsDir\libfftw3f-3.dll"
if (-not (Test-Path $FFTWPath) -or -not (Test-Path $FFTWPluginPath)) {
    Write-Host "  Downloading FFTW 3.3.5..." -ForegroundColor Gray
    $FFTWZip = Join-Path $TempDir "fftw.zip"
    $FFTWUrl = "https://fftw.org/pub/fftw/fftw-3.3.5-dll64.zip"

    try {
        Download-File -Url $FFTWUrl -OutFile $FFTWZip
        $FFTWExtractDir = Join-Path $TempDir "fftw-extract"
        Expand-Archive -Path $FFTWZip -DestinationPath $FFTWExtractDir -Force

        # Copy the single-precision float DLL (required by DFTTest)
        Copy-Item "$FFTWExtractDir\libfftw3f-3.dll" "$FullTargetDir\vapoursynth\" -Force
        Copy-Item "$FFTWExtractDir\libfftw3f-3.dll" "$PluginsDir\" -Force
        Write-Host "    Copied: libfftw3f-3.dll (vapoursynth\ and vs-plugins\)" -ForegroundColor Gray

        Remove-Item $FFTWZip -Force -ErrorAction SilentlyContinue
        Remove-Item $FFTWExtractDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "  FFTW library installed" -ForegroundColor Green
    } catch {
        Write-Host "    Failed: $_" -ForegroundColor Red
    }
} else {
    Write-Host "  FFTW library already installed" -ForegroundColor Gray
}
if (-not (Test-Path $FFTWPluginPath)) {
    throw "libfftw3f-3.dll is missing from vs-plugins\: DFTTest, FFT3DFilter and DCTFilter would not load (task #90)"
}

# =============================================================================
# 4b2. FFT3DFilter, built from source at R2 with VapourBox's patch (task #62)
# =============================================================================
# Every published build of FFT3DFilter, R2's FFT3DFilter-r2.7z included, has
# two faults that make its output differ from run to run, so a preview never
# matched its encode: the left border was mirrored from the previous frame's
# pixels, and a per-frame sigma lived in a shared member of a parallel filter.
# patches/fft3dfilter-r2-determinism.patch fixes both (its header explains);
# download-deps-{macos,linux}.sh build the same tag with the same patch. Keep
# $Fft3dTag in step with them.
#
# Zig cross-compiles it as it does zsmooth's v2 build ($ZigVersion above), for
# both tiers: four C++ files with no intrinsics, at the x86-64 baseline, so one
# build serves both (no _tierFiles entry). It links FFTW 3.3.5's DLL (the one
# section 4b installs, which exports the threads API itself) through an import
# library made from that zip's .def, and takes VapourSynth's API4 headers from
# the R78 tag. Zig links its libc++ statically against the UCRT, so the DLL
# imports only libfftw3f-3.dll, KERNEL32 and api-ms-win-crt-*. Any failure
# throws: shipping without it removes three passes' denoiser.
Write-Host ""
Write-Host "[4b2/8] Building FFT3DFilter (patched)..." -ForegroundColor Yellow

$Fft3dTag = "R2"
$Fft3dOut = "$PluginsDir\fft3dfilter.dll"
if (Test-Path $Fft3dOut) {
    Write-Host "  fft3dfilter.dll already installed" -ForegroundColor Gray
} else {
    $Fft3dWork = Join-Path $TempDir "fft3dfilter-build"
    Remove-Item $Fft3dWork -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Path $Fft3dWork -Force | Out-Null
    Push-Location $Fft3dWork
    try {
        $ZigZip = Join-Path $Fft3dWork "zig.zip"
        Download-File -Url "https://ziglang.org/download/$ZigVersion/zig-x86_64-windows-$ZigVersion.zip" -OutFile $ZigZip
        Expand-Archive -Path $ZigZip -DestinationPath (Join-Path $Fft3dWork "zig") -Force
        $ZigExe = (Get-ChildItem -Path (Join-Path $Fft3dWork "zig") -Recurse -Filter "zig.exe" | Select-Object -First 1).FullName
        if (-not $ZigExe) { throw "zig.exe not found in the toolchain archive" }

        # fftw3.h and libfftw3f-3.def for the import library.
        $FftwZip = Join-Path $Fft3dWork "fftw.zip"
        Download-File -Url "https://fftw.org/pub/fftw/fftw-3.3.5-dll64.zip" -OutFile $FftwZip
        $FftwDir = Join-Path $Fft3dWork "fftw"
        Expand-Archive -Path $FftwZip -DestinationPath $FftwDir -Force

        $VsInc = Join-Path $Fft3dWork "vsinc"
        New-Item -ItemType Directory -Path $VsInc -Force | Out-Null
        foreach ($Hdr in @("VapourSynth4.h", "VSHelper4.h", "VSConstants4.h")) {
            Download-File -Url "https://raw.githubusercontent.com/vapoursynth/vapoursynth/$VSRelease/include/$Hdr" -OutFile (Join-Path $VsInc $Hdr)
        }

        # LF on both sides: the runner's git may check out CRLF, and this repo's
        # own copy of the patch is CRLF on a Windows checkout.
        $Src = Join-Path $Fft3dWork "src"
        & git -c advice.detachedHead=false -c core.autocrlf=false clone --quiet --depth 1 --branch $Fft3dTag https://github.com/myrsloik/VapourSynth-FFT3DFilter.git $Src
        if ($LASTEXITCODE -ne 0) { throw "git clone of FFT3DFilter failed (exit $LASTEXITCODE)" }
        $Patch = Join-Path $Fft3dWork "fft3dfilter.patch"
        $PatchText = [IO.File]::ReadAllText((Join-Path $ScriptDir "patches\fft3dfilter-r2-determinism.patch")).Replace("`r`n", "`n")
        [IO.File]::WriteAllText($Patch, $PatchText, (New-Object System.Text.UTF8Encoding($false)))
        & git -C $Src apply $Patch
        if ($LASTEXITCODE -ne 0) {
            throw "patches/fft3dfilter-r2-determinism.patch did not apply to FFT3DFilter $Fft3dTag - re-check the patch"
        }

        & $ZigExe dlltool -m i386:x86-64 -d (Join-Path $FftwDir "libfftw3f-3.def") -D libfftw3f-3.dll -l (Join-Path $Fft3dWork "libfftw3f-3.lib")
        if ($LASTEXITCODE -ne 0) { throw "zig dlltool failed (exit $LASTEXITCODE)" }

        $Sources = @("FFT3DFilter.cpp", "FFT3DFilterTransform.cpp", "fft3dfilter_c.cpp", "Plugin.cpp") | ForEach-Object { Join-Path $Src $_ }
        & $ZigExe c++ -target x86_64-windows-gnu -mcpu=x86_64 -shared -O3 -std=c++17 -fvisibility=hidden `
            "-I$VsInc" "-I$FftwDir" @Sources (Join-Path $Fft3dWork "libfftw3f-3.lib") -o (Join-Path $Fft3dWork "fft3dfilter.dll")
        if ($LASTEXITCODE -ne 0) { throw "zig c++ failed (exit $LASTEXITCODE)" }

        Copy-Item (Join-Path $Fft3dWork "fft3dfilter.dll") $Fft3dOut -Force
        Write-Host "    Built: fft3dfilter.dll ($Fft3dTag, patched)" -ForegroundColor Gray
    } finally {
        Pop-Location
        Remove-Item $Fft3dWork -Recurse -Force -ErrorAction SilentlyContinue
    }
}
if (-not (Test-Path $Fft3dOut)) {
    throw "fft3dfilter.dll is missing"
}

# =============================================================================
# 4b3. vspipe.exe, built from R78 with the frame-done count fix (task #68)
# =============================================================================
# R78's vspipe counts a frame done before it writes it, so its main thread can
# free the script under the last frame's callback: SIGSEGV (0xC0000005) after
# the last frame, intermittently. Upstream fixed it in 4ff3f8a0 (R80), but R80
# dropped API 3, which a dozen bundled plugins still use, so the bundle stays
# on R78 and carries the fix as patches/vapoursynth-r78-vspipe-frame-done-count.patch.
# macOS and Linux build VapourSynth from source and apply it there; here the
# wheel's vspipe.exe is replaced by one built from the same patched R78 source.
#
# vspipe is four C++ files that talk to vsscript.dll through its C API only
# (getVSScriptAPI, getVSScriptAPILastError), so Zig ($ZigVersion above, as for
# FFT3DFilter) builds it against an import library made from those two
# exports, with the defines R78's meson.build passes on Windows. -mcpu=x86_64
# keeps it valid for the v2 tier, so one build serves both (no _tierFiles
# entry). vspipe.rc embeds upstream's manifest (longPathAware, segment heap)
# as the wheel's build does with /MANIFEST:EMBED. The patch's --version line
# doubles as the marker: an exe without it is the wheel's, and is replaced.
Write-Host ""
Write-Host "[4b3/8] Building vspipe.exe (R78, patched)..." -ForegroundColor Yellow

$VSPipeMarker = "VapourBox patch: vspipe frame-done count (task #68)"
function Test-FileContainsAscii([string]$Path, [string]$Text) {
    if (-not (Test-Path $Path)) { return $false }
    # Latin-1 maps every byte to one char, so an ASCII literal in a binary is
    # found as text.
    return [IO.File]::ReadAllText($Path, [Text.Encoding]::GetEncoding(28591)).Contains($Text)
}

$VSPipeOut = "$VSDir\Lib\site-packages\vapoursynth\vspipe.exe"
if (Test-FileContainsAscii $VSPipeOut $VSPipeMarker) {
    Write-Host "  vspipe.exe already patched" -ForegroundColor Gray
} else {
    $VsWork = Join-Path $TempDir "vspipe-build"
    Remove-Item $VsWork -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Path $VsWork -Force | Out-Null
    Push-Location $VsWork
    try {
        $ZigZip = Join-Path $VsWork "zig.zip"
        Download-File -Url "https://ziglang.org/download/$ZigVersion/zig-x86_64-windows-$ZigVersion.zip" -OutFile $ZigZip
        Expand-Archive -Path $ZigZip -DestinationPath (Join-Path $VsWork "zig") -Force
        $ZigExe = (Get-ChildItem -Path (Join-Path $VsWork "zig") -Recurse -Filter "zig.exe" | Select-Object -First 1).FullName
        if (-not $ZigExe) { throw "zig.exe not found in the toolchain archive" }

        # LF on both sides: the runner's git may check out CRLF, and this repo's
        # own copy of the patch is CRLF on a Windows checkout.
        $Src = Join-Path $VsWork "src"
        & git -c advice.detachedHead=false -c core.autocrlf=false clone --quiet --depth 1 --branch $VSRelease https://github.com/vapoursynth/vapoursynth.git $Src
        if ($LASTEXITCODE -ne 0) { throw "git clone of VapourSynth $VSRelease failed (exit $LASTEXITCODE)" }
        $Patch = Join-Path $VsWork "vspipe.patch"
        $PatchText = [IO.File]::ReadAllText((Join-Path $ScriptDir "patches\vapoursynth-r78-vspipe-frame-done-count.patch")).Replace("`r`n", "`n")
        [IO.File]::WriteAllText($Patch, $PatchText, (New-Object System.Text.UTF8Encoding($false)))
        & git -C $Src apply $Patch
        if ($LASTEXITCODE -ne 0) {
            throw "patches/vapoursynth-r78-vspipe-frame-done-count.patch did not apply to VapourSynth $VSRelease - if VapourSynth has moved past R79 the fix is upstream; drop it"
        }

        # Import library for the wheel's vsscript.dll.
        $Def = Join-Path $VsWork "vsscript.def"
        [IO.File]::WriteAllText($Def, "LIBRARY vsscript.dll`nEXPORTS`ngetVSScriptAPI`ngetVSScriptAPILastError`n")
        & $ZigExe dlltool -m i386:x86-64 -d $Def -D vsscript.dll -l (Join-Path $VsWork "vsscript.lib")
        if ($LASTEXITCODE -ne 0) { throw "zig dlltool failed (exit $LASTEXITCODE)" }

        Copy-Item (Join-Path $Src "src\vspipe\vspipe.manifest") (Join-Path $VsWork "vspipe.manifest") -Force
        [IO.File]::WriteAllText((Join-Path $VsWork "vspipe.rc"), "1 24 `"vspipe.manifest`"`n")

        $Sources = @("src\vspipe\vspipe.cpp", "src\vspipe\vsjson.cpp", "src\vspipe\printgraph.cpp", "src\common\wave.cpp") |
            ForEach-Object { Join-Path $Src $_ }
        & $ZigExe c++ -target x86_64-windows-gnu -mcpu=x86_64 -O2 -std=c++20 -municode -fno-char8_t `
            -DVS_TARGET_OS_WINDOWS -D_UNICODE -DUNICODE -DVS_TARGET_CPU_X86 `
            -D_CRT_SECURE_NO_WARNINGS -DNOMINMAX -DVS_CURRENT_RELEASE=78 `
            -DVS_GRAPH_API -DVS_USE_LATEST_API -DVSSCRIPT_USE_LATEST_API -Wno-ignored-attributes `
            "-I$(Join-Path $Src 'include')" @Sources (Join-Path $VsWork "vspipe.rc") (Join-Path $VsWork "vsscript.lib") `
            -o (Join-Path $VsWork "vspipe.exe")
        if ($LASTEXITCODE -ne 0) { throw "zig c++ failed building vspipe.exe (exit $LASTEXITCODE)" }

        $Built = Join-Path $VsWork "vspipe.exe"
        if (-not (Test-FileContainsAscii $Built $VSPipeMarker)) { throw "the built vspipe.exe lacks the task #68 marker" }
        if (-not (Test-FileContainsAscii $Built "longPathAware")) { throw "the built vspipe.exe has no embedded manifest" }
        Copy-Item $Built $VSPipeOut -Force
        Write-Host "    Built: vspipe.exe ($VSRelease, frame-done count fix)" -ForegroundColor Gray
    } finally {
        Pop-Location
        Remove-Item $VsWork -Recurse -Force -ErrorAction SilentlyContinue
    }
}
if (-not (Test-FileContainsAscii $VSPipeOut $VSPipeMarker)) {
    throw "vspipe.exe is not the patched build (task #68)"
}

# =============================================================================
# 4b4. DCTFilter, built from r3.2 with upstream's thread-safety fix (task #96)
# =============================================================================
# DCTFilter's published Windows build (r2, 2017) keeps a scratch buffer per
# worker thread in an unordered_map filled from getFrame with no lock. Two
# threads starting together lose an insert, .at() throws inside noexcept code,
# and vspipe aborts: exit 0xC0000409, about one run in a hundred of anything
# that reaches DCTFilter (the Deblock pass's DCTFilter and QED methods).
# patches/dctfilter-r3.2-thread-safety.patch is upstream's c924a7a, which no
# tag contains: a buffer per call. download-deps-{macos,linux}.sh build the
# same tag with the same patch. Keep $DctTag in step with their DCTFILTER_TAG.
#
# The recipe is FFT3DFilter's (4b2): Zig ($ZigVersion), FFTW 3.3.5's DLL through
# an import library from its .def, VapourSynth's API4 headers from $VSRelease.
# One C++ file with no intrinsics, at the x86-64 baseline, so one build serves
# both tiers (no _tierFiles entry). r3.2 is API 4 and exports
# VapourSynthPluginInit2 where r2 (API 3) exported VapourSynthPluginInit, which
# is how a DCTFilter.dll from an older run of this script is recognised and
# replaced. Any failure throws: shipping r2 again would bring the abort back.
Write-Host ""
Write-Host "[4b4/8] Building DCTFilter (r3.2, patched)..." -ForegroundColor Yellow

$DctTag = "r3.2"
$DctOut = "$PluginsDir\DCTFilter.dll"
if (Test-FileContainsAscii $DctOut "VapourSynthPluginInit2") {
    Write-Host "  DCTFilter.dll ($DctTag) already installed" -ForegroundColor Gray
} else {
    $DctWork = Join-Path $TempDir "dctfilter-build"
    Remove-Item $DctWork -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Path $DctWork -Force | Out-Null
    Push-Location $DctWork
    try {
        $ZigZip = Join-Path $DctWork "zig.zip"
        Download-File -Url "https://ziglang.org/download/$ZigVersion/zig-x86_64-windows-$ZigVersion.zip" -OutFile $ZigZip
        Expand-Archive -Path $ZigZip -DestinationPath (Join-Path $DctWork "zig") -Force
        $ZigExe = (Get-ChildItem -Path (Join-Path $DctWork "zig") -Recurse -Filter "zig.exe" | Select-Object -First 1).FullName
        if (-not $ZigExe) { throw "zig.exe not found in the toolchain archive" }

        $FftwZip = Join-Path $DctWork "fftw.zip"
        Download-File -Url "https://fftw.org/pub/fftw/fftw-3.3.5-dll64.zip" -OutFile $FftwZip
        $FftwDir = Join-Path $DctWork "fftw"
        Expand-Archive -Path $FftwZip -DestinationPath $FftwDir -Force

        $VsInc = Join-Path $DctWork "vsinc"
        New-Item -ItemType Directory -Path $VsInc -Force | Out-Null
        foreach ($Hdr in @("VapourSynth4.h", "VSHelper4.h", "VSConstants4.h")) {
            Download-File -Url "https://raw.githubusercontent.com/vapoursynth/vapoursynth/$VSRelease/include/$Hdr" -OutFile (Join-Path $VsInc $Hdr)
        }

        # LF on both sides, as for FFT3DFilter.
        $Src = Join-Path $DctWork "src"
        & git -c advice.detachedHead=false -c core.autocrlf=false clone --quiet --depth 1 --branch $DctTag https://github.com/HomeOfVapourSynthEvolution/VapourSynth-DCTFilter.git $Src
        if ($LASTEXITCODE -ne 0) { throw "git clone of DCTFilter failed (exit $LASTEXITCODE)" }
        $Patch = Join-Path $DctWork "dctfilter.patch"
        $PatchText = [IO.File]::ReadAllText((Join-Path $ScriptDir "patches\dctfilter-r3.2-thread-safety.patch")).Replace("`r`n", "`n")
        [IO.File]::WriteAllText($Patch, $PatchText, (New-Object System.Text.UTF8Encoding($false)))
        & git -C $Src apply $Patch
        if ($LASTEXITCODE -ne 0) {
            throw "patches/dctfilter-r3.2-thread-safety.patch did not apply to DCTFilter $DctTag - re-check the patch (a release containing c924a7a makes it unnecessary)"
        }

        & $ZigExe dlltool -m i386:x86-64 -d (Join-Path $FftwDir "libfftw3f-3.def") -D libfftw3f-3.dll -l (Join-Path $DctWork "libfftw3f-3.lib")
        if ($LASTEXITCODE -ne 0) { throw "zig dlltool failed (exit $LASTEXITCODE)" }

        $Built = Join-Path $DctWork "DCTFilter.dll"
        & $ZigExe c++ -target x86_64-windows-gnu -mcpu=x86_64 -shared -O3 -std=c++17 -fvisibility=hidden `
            "-I$VsInc" "-I$FftwDir" (Join-Path $Src "DCTFilter\DCTFilter.cpp") (Join-Path $DctWork "libfftw3f-3.lib") -o $Built
        if ($LASTEXITCODE -ne 0) { throw "zig c++ failed building DCTFilter.dll (exit $LASTEXITCODE)" }
        if (-not (Test-FileContainsAscii $Built "VapourSynthPluginInit2")) { throw "the built DCTFilter.dll does not export VapourSynthPluginInit2" }

        Copy-Item $Built $DctOut -Force
        Write-Host "    Built: DCTFilter.dll ($DctTag, patched)" -ForegroundColor Gray
    } finally {
        Pop-Location
        Remove-Item $DctWork -Recurse -Force -ErrorAction SilentlyContinue
    }
}
if (-not (Test-FileContainsAscii $DctOut "VapourSynthPluginInit2")) {
    throw "DCTFilter.dll is not the r3.2 build (task #96)"
}

# =============================================================================
# 4b5. DFTTest, LGhost, CTMF, TCanny with task #98's thread-safety patches
# =============================================================================
# Each keeps scratch buffers per worker thread in an unordered_map that its
# getFrame fills with no lock; two threads starting an instance together lose
# an insert, .at() throws inside noexcept code, and vspipe aborts: exit
# 0xC0000409. The published DLLs (DFTTest r7, LGhost r1, CTMF r5, TCanny r14)
# all have it. Each is built here at the commit download-deps-{macos,linux}.sh
# pin, with patches/<plugin>-<ver>-thread-safety.patch, which locks the map
# and adds $Task98Marker to the plugin's name: that is how a DLL from an older
# run of this script is recognised and replaced. Keep the pins in step.
#
# Task #101: DFTTest also takes patches/dfttest-bc5e018-fftw-estimate.patch,
# applied after the thread-safety one (its context is that patch's name
# line), which plans with FFTW_ESTIMATE instead of FFTW_PATIENT (PATIENT
# timed its plans per process, so a preview and its encode could filter
# differently) and adds $DftMarker to the name. Each row lists its patches in
# the order they apply and every marker its DLL must carry.
#
# DCTFilter's recipe (4b4) with several translation units, as each meson.build
# lays them out: the C/SSE2 files and VCL2's instrset_detect at the x86-64
# baseline, the AVX2 and AVX-512 kernels in files of their own, picked at run
# time, so one build serves both CPU tiers (no _tierFiles entry).
# -ffp-contract=off keeps clang from fusing a*b+c into FMA in the AVX files,
# which MSVC (the published DLLs' compiler) never did. Zig's -mcpu feature
# list needs evex512 named beside avx512f, or the 512-bit intrinsics refuse
# to inline. Any failure throws:
# shipping the old DLLs would bring the abort back.
Write-Host ""
Write-Host "[4b5/8] Building DFTTest, LGhost, CTMF, TCanny (patched, task #98)..." -ForegroundColor Yellow

$Task98Marker = "locked per-thread buffers, task #98"
$DftMarker = "FFTW_ESTIMATE, task #101"
$DftCommit = "bc5e0186a7f309556f20a8e9502f2238e39179b8"     # r7 + 2; no later tag
$LGhostTag = "r1"
$CtmfTag = "r5"
$TCannyCommit = "14ac2ceeb59afc7089974d0ae233fe8d0ea183c8"  # r14 + 1
$Task98Plugins = @(
    @{ Dir = "DFTTest"; Ref = $DftCommit; Dll = "DFTTest.dll"; Fftw = $true
       Patches = @("dfttest-bc5e018-thread-safety.patch", "dfttest-bc5e018-fftw-estimate.patch")
       Markers = @($Task98Marker, $DftMarker)
       Repo = "https://github.com/HomeOfVapourSynthEvolution/VapourSynth-DFTTest.git" },
    @{ Dir = "LGhost"; Ref = $LGhostTag; Patches = @("lghost-r1-thread-safety.patch"); Markers = @($Task98Marker)
       Dll = "LGhost.dll"; Fftw = $false
       Repo = "https://github.com/HomeOfVapourSynthEvolution/VapourSynth-LGhost.git" },
    @{ Dir = "CTMF"; Ref = $CtmfTag; Patches = @("ctmf-r5-thread-safety.patch"); Markers = @($Task98Marker)
       Dll = "CTMF.dll"; Fftw = $false
       Repo = "https://github.com/HomeOfVapourSynthEvolution/VapourSynth-CTMF.git" },
    @{ Dir = "TCanny"; Ref = $TCannyCommit; Patches = @("tcanny-14ac2ce-thread-safety.patch"); Markers = @($Task98Marker)
       Dll = "TCanny.dll"; Fftw = $false
       Repo = "https://github.com/HomeOfVapourSynthEvolution/VapourSynth-TCanny.git" }
)
function Test-Task98Markers([string]$Path, $Plugin) {
    foreach ($M in $Plugin.Markers) {
        if (-not (Test-FileContainsAscii $Path $M)) { return $false }
    }
    return $true
}
$Task98Pending = @($Task98Plugins | Where-Object { -not (Test-Task98Markers "$PluginsDir\$($_.Dll)" $_) })
if ($Task98Pending.Count -eq 0) {
    Write-Host "  All four already installed (patched)" -ForegroundColor Gray
} else {
    $T98Work = Join-Path $TempDir "task98-build"
    Remove-Item $T98Work -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Path $T98Work -Force | Out-Null
    Push-Location $T98Work
    try {
        $ZigZip = Join-Path $T98Work "zig.zip"
        Download-File -Url "https://ziglang.org/download/$ZigVersion/zig-x86_64-windows-$ZigVersion.zip" -OutFile $ZigZip
        Expand-Archive -Path $ZigZip -DestinationPath (Join-Path $T98Work "zig") -Force
        $ZigExe = (Get-ChildItem -Path (Join-Path $T98Work "zig") -Recurse -Filter "zig.exe" | Select-Object -First 1).FullName
        if (-not $ZigExe) { throw "zig.exe not found in the toolchain archive" }

        $FftwZip = Join-Path $T98Work "fftw.zip"
        Download-File -Url "https://fftw.org/pub/fftw/fftw-3.3.5-dll64.zip" -OutFile $FftwZip
        $FftwDir = Join-Path $T98Work "fftw"
        Expand-Archive -Path $FftwZip -DestinationPath $FftwDir -Force
        $FftwLib = Join-Path $T98Work "libfftw3f-3.lib"
        & $ZigExe dlltool -m i386:x86-64 -d (Join-Path $FftwDir "libfftw3f-3.def") -D libfftw3f-3.dll -l $FftwLib
        if ($LASTEXITCODE -ne 0) { throw "zig dlltool failed (exit $LASTEXITCODE)" }

        # DFTTest, LGhost and CTMF are API 3, TCanny API 4.
        $VsInc = Join-Path $T98Work "vsinc"
        New-Item -ItemType Directory -Path $VsInc -Force | Out-Null
        foreach ($Hdr in @("VapourSynth.h", "VSHelper.h", "VapourSynth4.h", "VSHelper4.h", "VSConstants4.h")) {
            Download-File -Url "https://raw.githubusercontent.com/vapoursynth/vapoursynth/$VSRelease/include/$Hdr" -OutFile (Join-Path $VsInc $Hdr)
        }

        $Common = @("-target", "x86_64-windows-gnu", "-std=c++17", "-O3", "-fvisibility=hidden",
                    "-fno-math-errno", "-fno-trapping-math", "-ffp-contract=off", "-Wno-deprecated-declarations",
                    "-I$VsInc", "-I$FftwDir")
        foreach ($P in $Task98Pending) {
            $Dir = $P.Dir
            Write-Host "  $Dir ($($P.Ref))..." -ForegroundColor Gray
            # LF on both sides, as for FFT3DFilter.
            $Src = Join-Path $T98Work $Dir
            & git -c advice.detachedHead=false -c core.autocrlf=false clone --quiet $P.Repo $Src
            if ($LASTEXITCODE -ne 0) { throw "git clone of $Dir failed (exit $LASTEXITCODE)" }
            & git -C $Src -c advice.detachedHead=false checkout --quiet $P.Ref
            if ($LASTEXITCODE -ne 0) { throw "git checkout of $Dir $($P.Ref) failed (exit $LASTEXITCODE)" }
            foreach ($PatchName in $P.Patches) {
                $Patch = Join-Path $T98Work "$Dir-$PatchName"
                $PatchText = [IO.File]::ReadAllText((Join-Path $ScriptDir "patches\$PatchName")).Replace("`r`n", "`n")
                [IO.File]::WriteAllText($Patch, $PatchText, (New-Object System.Text.UTF8Encoding($false)))
                & git -C $Src apply $Patch
                if ($LASTEXITCODE -ne 0) { throw "patches/$PatchName did not apply to $Dir $($P.Ref) - re-check the patch" }
            }

            $Define = "-D$($Dir.ToUpper())_X86"
            $Units = @(
                @{ File = "$Dir.cpp"; Cpu = "x86_64" },
                @{ File = "${Dir}_SSE2.cpp"; Cpu = "x86_64" },
                @{ File = "VCL2\instrset_detect.cpp"; Cpu = "x86_64" },
                @{ File = "${Dir}_AVX2.cpp"; Cpu = "x86_64+avx2+fma" },
                @{ File = "${Dir}_AVX512.cpp"; Cpu = "x86_64+avx512f+avx512vl+avx512bw+avx512dq+evex512+fma" }
            )
            $Objs = @()
            foreach ($U in $Units) {
                $Obj = Join-Path $Src ("obj-" + ($U.File -replace '[\\/]', '_') + ".o")
                & $ZigExe c++ @Common "-mcpu=$($U.Cpu)" $Define -c (Join-Path (Join-Path $Src $Dir) $U.File) -o $Obj
                if ($LASTEXITCODE -ne 0) { throw "zig c++ failed compiling $Dir\$($U.File) (exit $LASTEXITCODE)" }
                $Objs += $Obj
            }
            if ($P.Fftw) { $Objs += $FftwLib }
            $Built = Join-Path $T98Work $P.Dll
            & $ZigExe c++ -target x86_64-windows-gnu -shared @Objs -o $Built
            if ($LASTEXITCODE -ne 0) { throw "zig c++ failed linking $($P.Dll) (exit $LASTEXITCODE)" }
            if (-not (Test-Task98Markers $Built $P)) { throw "the built $($P.Dll) lacks a marker ($($P.Markers -join '; '))" }
            Copy-Item $Built "$PluginsDir\$($P.Dll)" -Force
            Write-Host "    Built: $($P.Dll) ($($P.Ref), patched)" -ForegroundColor Gray
        }
    } finally {
        Pop-Location
        Remove-Item $T98Work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
foreach ($P in $Task98Plugins) {
    if (-not (Test-Task98Markers "$PluginsDir\$($P.Dll)" $P)) {
        throw "$($P.Dll) is not the patched build ($($P.Markers -join '; '))"
    }
}

# =============================================================================
# 4b6. Retinex at 6bfbdd42 (task #113)
# =============================================================================
# r4, the only Retinex release with a Windows DLL, starts MSRCP's sigma list
# from its defaults {25, 80, 250} and appends the caller's values, so the
# template's sigma=[X] (Shadow Detail) ran as [25, 80, 250, X]: about 10 8-bit
# levels from macOS/Linux, which build 6bfbdd42 ("Fix unexpected appending when
# sigma is specified", the commit after r4) and run [X]. So Windows builds
# $RetinexCommit too, kept in step with RETINEX_COMMIT in
# download-deps-{macos,linux}.sh, with patches/retinex-6bfbdd4-vapourbox-marker.patch,
# which changes no code and adds $RetinexMarker to the plugin's description:
# that is how an r4 DLL left by an older run of this script is replaced, and
# how the test tells the builds apart (API 3 reports no version).
# Five plain C++14 files, API 3, no FFTW; the 4b5 recipe otherwise. The meson
# build's -msse2 -mfpmath=sse are x86-64's baseline already. Retinex includes
# <vapoursynth/VapourSynth.h>, so the headers sit under vsinc\vapoursynth\.
# One build serves both CPU tiers (no _tierFiles entry). Any failure throws:
# shipping r4 would bring the per-OS difference back.
# =============================================================================
Write-Host ""
Write-Host "[4b6/8] Building Retinex (6bfbdd42, task #113)..." -ForegroundColor Yellow

$RetinexCommit = "6bfbdd429159c85075dc4b08e0ac4e706470916b"   # r4 + sigma fix (2021-10-18)
$RetinexMarker = "sigma not appended, task #113"
$RetinexOut = "$PluginsDir\Retinex.dll"
if (Test-FileContainsAscii $RetinexOut $RetinexMarker) {
    Write-Host "  Retinex.dll already built at 6bfbdd42" -ForegroundColor Gray
} else {
    $RtxWork = Join-Path $TempDir "retinex-build"
    Remove-Item $RtxWork -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Path $RtxWork -Force | Out-Null
    Push-Location $RtxWork
    try {
        $ZigZip = Join-Path $RtxWork "zig.zip"
        Download-File -Url "https://ziglang.org/download/$ZigVersion/zig-x86_64-windows-$ZigVersion.zip" -OutFile $ZigZip
        Expand-Archive -Path $ZigZip -DestinationPath (Join-Path $RtxWork "zig") -Force
        $ZigExe = (Get-ChildItem -Path (Join-Path $RtxWork "zig") -Recurse -Filter "zig.exe" | Select-Object -First 1).FullName
        if (-not $ZigExe) { throw "zig.exe not found in the toolchain archive" }

        $VsIncRoot = Join-Path $RtxWork "vsinc"
        $VsInc = Join-Path $VsIncRoot "vapoursynth"
        New-Item -ItemType Directory -Path $VsInc -Force | Out-Null
        foreach ($Hdr in @("VapourSynth.h", "VSHelper.h")) {
            Download-File -Url "https://raw.githubusercontent.com/vapoursynth/vapoursynth/$VSRelease/include/$Hdr" -OutFile (Join-Path $VsInc $Hdr)
        }

        # LF on both sides, as for FFT3DFilter.
        $Src = Join-Path $RtxWork "Retinex"
        & git -c advice.detachedHead=false -c core.autocrlf=false clone --quiet "https://github.com/HomeOfVapourSynthEvolution/VapourSynth-Retinex.git" $Src
        if ($LASTEXITCODE -ne 0) { throw "git clone of Retinex failed (exit $LASTEXITCODE)" }
        & git -C $Src -c advice.detachedHead=false checkout --quiet $RetinexCommit
        if ($LASTEXITCODE -ne 0) { throw "git checkout of Retinex $RetinexCommit failed (exit $LASTEXITCODE)" }
        $PatchName = "retinex-6bfbdd4-vapourbox-marker.patch"
        $Patch = Join-Path $RtxWork $PatchName
        $PatchText = [IO.File]::ReadAllText((Join-Path $ScriptDir "patches\$PatchName")).Replace("`r`n", "`n")
        [IO.File]::WriteAllText($Patch, $PatchText, (New-Object System.Text.UTF8Encoding($false)))
        & git -C $Src apply $Patch
        if ($LASTEXITCODE -ne 0) { throw "patches/$PatchName did not apply to Retinex $RetinexCommit - re-check the patch" }

        $Common = @("-target", "x86_64-windows-gnu", "-std=c++14", "-O3", "-fvisibility=hidden",
                    "-fno-math-errno", "-ffp-contract=off", "-mcpu=x86_64", "-DNDEBUG",
                    "-I$(Join-Path $Src 'include')", "-I$VsIncRoot")
        $Objs = @()
        foreach ($Unit in @("Gaussian", "MSR", "MSRCP", "MSRCR", "VSPlugin")) {
            $Obj = Join-Path $Src "obj-$Unit.o"
            & $ZigExe c++ @Common -c (Join-Path $Src "source\$Unit.cpp") -o $Obj
            if ($LASTEXITCODE -ne 0) { throw "zig c++ failed compiling Retinex source\$Unit.cpp (exit $LASTEXITCODE)" }
            $Objs += $Obj
        }
        $Built = Join-Path $RtxWork "Retinex.dll"
        & $ZigExe c++ -target x86_64-windows-gnu -shared @Objs -o $Built
        if ($LASTEXITCODE -ne 0) { throw "zig c++ failed linking Retinex.dll (exit $LASTEXITCODE)" }
        if (-not (Test-FileContainsAscii $Built "VapourSynthPluginInit")) { throw "the built Retinex.dll does not export VapourSynthPluginInit" }
        if (-not (Test-FileContainsAscii $Built $RetinexMarker)) { throw "the built Retinex.dll lacks its marker ($RetinexMarker)" }
        Copy-Item $Built $RetinexOut -Force
        Write-Host "    Built: Retinex.dll (6bfbdd42, marked)" -ForegroundColor Gray
    } finally {
        Pop-Location
        Remove-Item $RtxWork -Recurse -Force -ErrorAction SilentlyContinue
    }
}
if (-not (Test-FileContainsAscii $RetinexOut $RetinexMarker)) {
    throw "Retinex.dll is not the 6bfbdd42 build ($RetinexMarker)"
}

# =============================================================================
# 4c. libdvdread (required for DVD disc import)
# =============================================================================
Write-Host ""
Write-Host "[4c/8] Downloading libdvdread..." -ForegroundColor Yellow

$LibDir = "$FullTargetDir\lib"
if (-not (Test-Path $LibDir)) {
    New-Item -ItemType Directory -Force -Path $LibDir | Out-Null
}

$DvdReadPath = "$LibDir\dvdread.dll"
if (-not (Test-Path $DvdReadPath)) {
    Write-Host "  Downloading libdvdread 6.1.3 (ShiftMediaProject MSVC build)..." -ForegroundColor Gray
    $DvdReadZip = Join-Path $TempDir "libdvdread.zip"
    $DvdReadUrl = "https://github.com/ShiftMediaProject/libdvdread/releases/download/6.1.3-1/libdvdread_6.1.3-1_msvc17.zip"

    try {
        Download-File -Url $DvdReadUrl -OutFile $DvdReadZip
        $DvdReadExtractDir = Join-Path $TempDir "libdvdread-extract"
        Expand-Archive -Path $DvdReadZip -DestinationPath $DvdReadExtractDir -Force

        # Find the x64 shared DLL
        $DvdReadDll = Get-ChildItem -Path $DvdReadExtractDir -Recurse -Filter "dvdread.dll" |
            Where-Object { $_.FullName -match "x64" -and $_.FullName -match "shared" } |
            Select-Object -First 1
        if (-not $DvdReadDll) {
            # Fallback: any x64 DLL
            $DvdReadDll = Get-ChildItem -Path $DvdReadExtractDir -Recurse -Filter "dvdread.dll" |
                Where-Object { $_.FullName -match "x64" } |
                Select-Object -First 1
        }
        if ($DvdReadDll) {
            Copy-Item $DvdReadDll.FullName $DvdReadPath -Force
            Write-Host "    Copied: dvdread.dll" -ForegroundColor Gray
        } else {
            Write-Host "    WARNING: dvdread.dll not found in archive" -ForegroundColor Yellow
        }

        Remove-Item $DvdReadZip -Force -ErrorAction SilentlyContinue
        Remove-Item $DvdReadExtractDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "  libdvdread installed (CSS decryption via optional libdvdcss-2.dll)" -ForegroundColor Green
    } catch {
        Write-Host "    Failed: $_" -ForegroundColor Red
    }
} else {
    Write-Host "  libdvdread already installed" -ForegroundColor Gray
}

# =============================================================================
# akarin - LLVM JIT for std.Expr
# =============================================================================
# VapourSynth's own Expr JIT is x86-only (#ifdef VS_TARGET_CPU_X86), so ARM runs
# a scalar per-pixel interpreter. Windows x64 already has that JIT, so it gains
# far less than arm64 does -- but the routing shim is arch-neutral and shipping
# akarin everywhere it exists keeps the same job from producing different output
# per OS, which is the rule the havsfunc patches already follow.
#
# akarin is bit-identical to std.Expr on 45 of the 46 expressions havsfunc
# generates; the one exception rounds a single .5 tie down instead of to even.
$AkarinVersion = "1.5.0"
Write-Host ""
Write-Host "Downloading akarin $AkarinVersion (LLVM JIT for std.Expr)..." -ForegroundColor Yellow
if (-not (Test-Path "$PluginsDir\libakarin.dll")) {
    try {
        $AkMeta = Invoke-WithRetry -What "PyPI vapoursynth-akarin" { Invoke-RestMethod -Uri "https://pypi.org/pypi/vapoursynth-akarin/$AkarinVersion/json" }
        $AkUrl = ($AkMeta.urls | Where-Object { $_.filename -like "*win_amd64.whl" } |
                  Select-Object -First 1).url
        if (-not $AkUrl) { throw "no win_amd64 wheel for akarin $AkarinVersion" }

        $AkWhl = Join-Path $TempDir "akarin.whl"
        $AkZip = Join-Path $TempDir "akarin-wheel.zip"
        $AkOut = Join-Path $TempDir "akarin-extract"
        Download-File -Url $AkUrl -OutFile $AkWhl
        # A wheel is a zip, but Expand-Archive validates the *extension* and
        # refuses .whl outright -- same trap as the VapourSynth wheel above.
        Copy-Item $AkWhl $AkZip -Force
        Remove-Item $AkOut -Recurse -Force -ErrorAction SilentlyContinue
        Expand-Archive -Path $AkZip -DestinationPath $AkOut -Force

        # libzstd.dll sits beside the plugin, which is how the wheel ships it and
        # how Windows resolves a plugin's own dependencies. VapourSynth will probe
        # it during autoload and skip it (no VapourSynthPluginInit2); that is
        # noise in the log, not a failure.
        $AkSrc = Join-Path $AkOut "vapoursynth\plugins\akarin"
        foreach ($dll in @("libakarin.dll", "libzstd.dll")) {
            $p = Join-Path $AkSrc $dll
            if (-not (Test-Path $p)) { throw "$dll missing from the akarin wheel" }
            Copy-Item $p (Join-Path $PluginsDir $dll) -Force
            Write-Host "    Copied: $dll" -ForegroundColor Gray
        }
        Remove-Item $AkWhl, $AkZip -Force -ErrorAction SilentlyContinue
        Remove-Item $AkOut -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "  akarin installed" -ForegroundColor Green
    } catch {
        Write-Host "    Failed: $_" -ForegroundColor Red
    }
} else {
    Write-Host "  akarin already installed" -ForegroundColor Gray
}

# =============================================================================
# Bwdif + DeDot + vszip + BM3D + descale + KNLMeansCL + SangNom + Bifrost - PyPI wheels
# =============================================================================
# None of these upstreams publishes a Windows release asset, so each comes from
# its PyPI wheel, resolved through the JSON API the same way akarin is (never
# hardcode the hashed file URL, and never pip install into the embedded
# interpreter - a wheel is just a zip).
#
# Unlike akarin's wheel, none of these bundles a private DLL: each plugin links
# only the system runtime, so there is nothing to place beside it. Bwdif and
# DeDot hold exactly vapoursynth\plugins\<name>.dll.
#
# vszip (core.vszip.CLAHE, Colour Correction's local contrast, issue #90; and
# from 24.0.0, the first release with it, core.vszip.NLMeans for Noise
# Reduction's CPU non-local means and the Dehalo pass's vine method) holds
# three builds under vapoursynth\plugins\vszip\ - vszip.dll (baseline x86-64),
# vszip.avx2.dll and vszip.zn4.dll (AVX-512) - that VapourSynth picks between
# through the wheel's manifest.vs. Only the baseline is taken, flat in
# vs-plugins: it runs on every CPU, so one file serves both tiers; the
# per-plugin probe and SDE gate see it like any other plugin; and the AVX-512
# build is never chosen on hardware no runner can test. See
# download-deps-linux.sh for the full reasoning.
#
# Keep these versions in step with download-deps-{macos,linux}.sh. macOS x64
# builds DeDot from source instead of taking its wheel - that wheel is minos
# 15.0 and the Intel bundle floor is 12.0 (issue #39) - but it is the same
# upstream release (wheel 3.0 == git tag v3), so the versions still match.
$WheelPlugins = @(
    @{ Name = "bwdif"; Package = "vapoursynth-bwdif"; Version = "5.1"; Dll = "bwdif.dll" },
    @{ Name = "dedot"; Package = "vapoursynth-dedot"; Version = "3.0"; Dll = "dedot.dll" },
    @{ Name = "vszip"; Package = "vapoursynth-vszip"; Version = "24.0.0"; Dll = "vszip.dll"; Src = "vszip\vszip.dll" },
    # core.bm3d (Noise Reduction's BM3D method). Wheel 12.0 is git tag r12, as
    # built from source by download-deps-{macos,linux}.sh. fftw is linked in
    # statically: the DLL imports only the UCRT.
    @{ Name = "bm3d"; Package = "vapoursynth-bm3d"; Version = "12.0"; Dll = "bm3d.dll" },
    # core.descale (the Descale pass). Its AVX2 kernel is chosen at run time, so
    # one DLL serves both tiers. Imports VCRUNTIME140, which Python ships.
    @{ Name = "descale"; Package = "vapoursynth-descale"; Version = "12"; Dll = "libdescale.dll" },
    # core.knlm.KNLMeansCL (Noise Reduction's KNLMeans method, and QTGMC's
    # "knlmeanscl" denoiser). Jaded-Encoding-Thaumaturgy's maintained fork:
    # wheel 1.3 is git tag v1.3, as built from source by
    # download-deps-{macos,linux}.sh. It replaces Khanattila's v1.1.1 release
    # zip (2018), which refuses every 9-15-bit clip except packed YUV444P10 /
    # RGB30 - so any 10-bit 4:2:0 source failed (issue #144). OpenCL is linked
    # statically; the DLL imports only Windows system libraries.
    @{ Name = "knlmeanscl"; Package = "vapoursynth-knlmeanscl"; Version = "1.3"; Dll = "KNLMeansCL.dll" },
    # core.sangnom.SangNom (Anti-aliasing's SangNom method). Wheel 45.0 is git
    # tag r45, the same release the macOS/Linux wheels give. SSE2 only (no AVX
    # in the DLL), so one file serves both tiers; imports only the UCRT. Source
    # is MIT, upstream states its binaries are GPL v2 (licenses\NOTICES.txt).
    @{ Name = "sangnom"; Package = "vapoursynth-sangnom"; Version = "45.0"; Dll = "sangnom.dll" },
    # core.bifrost.Bifrost (Chroma Fixes' temporal rainbow removal). Wheel 4.0
    # is git tag v4.0, which publishes no release asset (v3.0 was a 7z here
    # until task #60), the same release the macOS/Linux wheels give. v4.0
    # initialises the chroma past the last whole 4x4 block, which v3.0 left as
    # uninitialised memory, and runs at 8-16 bits. No AVX in the DLL, so one
    # file serves both tiers; imports only the UCRT. WTFPL.
    @{ Name = "bifrost"; Package = "vapoursynth-bifrost"; Version = "4.0"; Dll = "bifrost.dll" }
)

foreach ($W in $WheelPlugins) {
    Write-Host ""
    Write-Host "Downloading $($W.Name) $($W.Version) (PyPI wheel)..." -ForegroundColor Yellow
    if (-not (Test-Path "$PluginsDir\$($W.Dll)")) {
        try {
            $Meta = Invoke-WithRetry -What "PyPI $($W.Package)" { Invoke-RestMethod -Uri "https://pypi.org/pypi/$($W.Package)/$($W.Version)/json" }
            $Url = ($Meta.urls | Where-Object { $_.filename -like "*win_amd64.whl" } |
                    Select-Object -First 1).url
            if (-not $Url) { throw "no win_amd64 wheel for $($W.Package) $($W.Version)" }

            $Whl = Join-Path $TempDir "$($W.Name).whl"
            $Zip = Join-Path $TempDir "$($W.Name)-wheel.zip"
            $Out = Join-Path $TempDir "$($W.Name)-extract"
            Download-File -Url $Url -OutFile $Whl
            # Expand-Archive validates the *extension* and refuses .whl outright.
            Copy-Item $Whl $Zip -Force
            Remove-Item $Out -Recurse -Force -ErrorAction SilentlyContinue
            Expand-Archive -Path $Zip -DestinationPath $Out -Force

            # Src, when given, is the path inside the wheel's plugins folder.
            $Rel = if ($W.Src) { $W.Src } else { $W.Dll }
            $Src = Join-Path $Out "vapoursynth\plugins\$Rel"
            if (-not (Test-Path $Src)) { throw "$($W.Dll) missing from the $($W.Package) wheel" }
            Copy-Item $Src (Join-Path $PluginsDir $W.Dll) -Force
            Write-Host "    Copied: $($W.Dll)" -ForegroundColor Gray

            Remove-Item $Whl, $Zip -Force -ErrorAction SilentlyContinue
            Remove-Item $Out -Recurse -Force -ErrorAction SilentlyContinue
            Write-Host "  $($W.Name) installed" -ForegroundColor Green
        } catch {
            Write-Host "    Failed: $_" -ForegroundColor Red
        }
    } else {
        Write-Host "  $($W.Name) already installed" -ForegroundColor Gray
    }
}

# =============================================================================
# RIFE 4.26 - the Frame Rate pass's neural interpolator (ncnn on Vulkan)
# =============================================================================
# Lives in vapoursynth\rife\, NOT vs-plugins: the template loads it only for a
# RIFE job (see worker\src\gpu_plugin.rs), so a machine without a Vulkan driver, or
# without the MSVC OpenMP runtime (VCOMP140.DLL) the DLL imports, fails that
# method alone - and the app's probe names which one is missing. vulkan-1.dll
# comes with the GPU driver and is not ours to ship. Keep $RifeTag in step
# with download-deps-{macos,linux}.sh.
#
# The plugin only. Its model is the `frame-rate-rife` add-on (deps 1.16.0 on;
# app\assets\addons\frame-rate-rife.json): every AI model is an add-on, never
# in this bundle (docs\ADDONS.md).
$RifeTag = "r9_mod_v33"
$RifeDllSha256 = "36a25b471be88e6f915320c818022dc8657dd9beac22a8c3158bd7f4260cc410"
$RifeDir = "$FullTargetDir\vapoursynth\rife"

Write-Host ""
Write-Host "Downloading RIFE $RifeTag..." -ForegroundColor Yellow
if (-not ((Test-Path "$RifeDir\librife.dll") -and -not (Test-Path "$RifeDir\models"))) {
    try {
        Remove-Item $RifeDir -Recurse -Force -ErrorAction SilentlyContinue
        New-Item -ItemType Directory -Force -Path $RifeDir | Out-Null
        $RifeDll = Join-Path $TempDir "librife.dll"
        Download-File -Url "https://github.com/styler00dollar/VapourSynth-RIFE-ncnn-Vulkan/releases/download/$RifeTag/librife_windows_x86-64.dll" -OutFile $RifeDll
        $Got = (Get-FileHash -Path $RifeDll -Algorithm SHA256).Hash.ToLower()
        if ($Got -ne $RifeDllSha256) { throw "librife.dll sha256 $Got, expected $RifeDllSha256" }
        Move-Item $RifeDll "$RifeDir\librife.dll" -Force
        Write-Host "  RIFE installed -> vapoursynth\rife\" -ForegroundColor Green
    } catch {
        Remove-Item $RifeDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "    Failed: $_" -ForegroundColor Red
    }
} else {
    Write-Host "  RIFE already installed" -ForegroundColor Gray
}

# =============================================================================
# VSNCNN (vs-mlrt) - runs Crop & Resize's AI upscalers
# =============================================================================
# vs-mlrt's own Windows build, pinned and hash-checked. Lives in
# vapoursynth\ncnn\, never in vs-plugins (see worker\src\gpu_plugin.rs). It links
# its runtime statically (no VC++ redistributable) and loads vulkan-1.dll, the
# GPU driver's, at run time. One file serves both CPU tiers: ncnn dispatches
# its SIMD at run time.
#
# The plugin only. Every model it runs is an add-on (deps 1.16.0 on;
# app\assets\addons\upscale-*.json, docs\ADDONS.md) - the Real-ESRGAN anime and
# Real-CUGAN models included, which were bundled here until then. Keep every
# pin in step with download-deps-{macos,linux}.sh. Needs 7-Zip, like the other
# .7z downloads.
$VsmlrtTag = "v15.16"
$VsncnnArchiveSha256 = "2ccf0ec1f84cd60f4a744c04d2a40d988da32f6970542f4f81669d44e9ea2ff1"
$NcnnDir = "$FullTargetDir\vapoursynth\ncnn"

Write-Host ""
Write-Host "Downloading VSNCNN $VsmlrtTag..." -ForegroundColor Yellow
if (-not $Has7z) {
    Write-Host "    Skipping (7-Zip not installed)" -ForegroundColor Yellow
} elseif (-not ((Test-Path "$NcnnDir\vsncnn.dll") -and -not (Test-Path "$NcnnDir\models"))) {
    try {
        Remove-Item $NcnnDir -Recurse -Force -ErrorAction SilentlyContinue
        New-Item -ItemType Directory -Force -Path $NcnnDir | Out-Null
        $Work = Join-Path $TempDir "vsncnn"
        Remove-Item $Work -Recurse -Force -ErrorAction SilentlyContinue
        New-Item -ItemType Directory -Force -Path $Work | Out-Null

        $Archive = Join-Path $Work "vsncnn.7z"
        Download-File -Url "https://github.com/AmusementClub/vs-mlrt/releases/download/$VsmlrtTag/VSNCNN-Windows-x64.$VsmlrtTag.7z" -OutFile $Archive
        $Got = (Get-FileHash -Path $Archive -Algorithm SHA256).Hash.ToLower()
        if ($Got -ne $VsncnnArchiveSha256) { throw "VSNCNN archive sha256 $Got, expected $VsncnnArchiveSha256" }
        & $7zPath x $Archive -o"$Work" -y | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "7-Zip failed on the VSNCNN archive (exit $LASTEXITCODE)" }
        $Dll = Get-ChildItem -Path $Work -Recurse -Filter "vsncnn.dll" | Select-Object -First 1
        if (-not $Dll) { throw "vsncnn.dll missing from the VSNCNN archive" }
        Copy-Item $Dll.FullName "$NcnnDir\vsncnn.dll" -Force
        Remove-Item $Work -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "  VSNCNN installed -> vapoursynth\ncnn\" -ForegroundColor Green
    } catch {
        Remove-Item $NcnnDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "    Failed: $_" -ForegroundColor Red
    }
} else {
    Write-Host "  VSNCNN already installed" -ForegroundColor Gray
}

# =============================================================================
# 5. Python Packages (havsfunc, mvsfunc, adjust)
# =============================================================================
Write-Host ""
Write-Host "[4/7] Downloading Python packages..." -ForegroundColor Yellow

$SitePackagesDir = "$FullTargetDir\vapoursynth\Lib\site-packages"

# havsfunc r31
if (-not (Test-Path "$SitePackagesDir\havsfunc.py")) {
    Write-Host "  Downloading havsfunc r31..." -ForegroundColor Gray
    $HavsfuncUrl = "https://github.com/HomeOfVapourSynthEvolution/havsfunc/archive/refs/tags/r31.tar.gz"
    $HavsfuncTar = Join-Path $TempDir "havsfunc.tar.gz"

    Download-File -Url $HavsfuncUrl -OutFile $HavsfuncTar
    # Use Windows' own bsdtar by full path. Bare `tar` picks up whatever is first
    # on PATH, and Git for Windows ships GNU tar, which reads the drive letter in
    # "C:\..." as a remote host: "tar (child): Cannot connect to C: resolve failed".
    $SystemTar = Join-Path $env:SystemRoot "System32\tar.exe"
    if (-not (Test-Path $SystemTar)) { $SystemTar = "tar" }
    & $SystemTar -xzf $HavsfuncTar -C $TempDir
    if ($LASTEXITCODE -ne 0) { throw "tar failed to extract $HavsfuncTar (exit $LASTEXITCODE)" }

    $HavsfuncPy = Get-ChildItem -Path $TempDir -Recurse -Filter "havsfunc.py" | Select-Object -First 1
    if ($HavsfuncPy) {
        Copy-Item $HavsfuncPy.FullName $SitePackagesDir -Force
        Write-Host "    Copied: havsfunc.py" -ForegroundColor Gray
    }

    Remove-Item $HavsfuncTar -Force -ErrorAction SilentlyContinue
    Remove-Item "$TempDir\havsfunc-*" -Recurse -Force -ErrorAction SilentlyContinue
} else {
    Write-Host "  havsfunc.py already installed" -ForegroundColor Gray
}

# mvsfunc
if (-not (Test-Path "$SitePackagesDir\mvsfunc")) {
    Write-Host "  Downloading mvsfunc..." -ForegroundColor Gray
    # Pinned (task #110): keep MvsfuncCommit, AdjustCommit and Znedi3Commit in
    # step with MVSFUNC_COMMIT, ADJUST_COMMIT and ZNEDI3_COMMIT in
    # download-deps-{linux,macos}.sh (app/test/source_pin_test.dart).
    $MvsfuncCommit = "865c7486ca860d323754ec4774bc4cca540a7076"
    $MvsfuncUrl = "https://github.com/HomeOfVapourSynthEvolution/mvsfunc/archive/$MvsfuncCommit.zip"
    $MvsfuncZip = Join-Path $TempDir "mvsfunc.zip"

    Download-File -Url $MvsfuncUrl -OutFile $MvsfuncZip
    Expand-Archive -Path $MvsfuncZip -DestinationPath $TempDir -Force

    $MvsfuncDir = Get-ChildItem -Path $TempDir -Directory -Filter "mvsfunc-*" | Select-Object -First 1
    if ($MvsfuncDir) {
        Copy-Item "$($MvsfuncDir.FullName)\mvsfunc" $SitePackagesDir -Recurse -Force
        Write-Host "    Copied: mvsfunc/" -ForegroundColor Gray
    }

    Remove-Item $MvsfuncZip -Force -ErrorAction SilentlyContinue
    Remove-Item "$TempDir\mvsfunc-*" -Recurse -Force -ErrorAction SilentlyContinue
} else {
    Write-Host "  mvsfunc already installed" -ForegroundColor Gray
}

# adjust
if (-not (Test-Path "$SitePackagesDir\adjust.py")) {
    Write-Host "  Downloading adjust..." -ForegroundColor Gray
    $AdjustCommit = "a3af7cb57cb37747b0667346375536e65b1fed17"
    $AdjustUrl = "https://raw.githubusercontent.com/dubhater/vapoursynth-adjust/$AdjustCommit/adjust.py"
    Download-File -Url $AdjustUrl -OutFile "$SitePackagesDir\adjust.py"
    Write-Host "    Copied: adjust.py" -ForegroundColor Gray
} else {
    Write-Host "  adjust.py already installed" -ForegroundColor Gray
}

Write-Host "  Python packages installed" -ForegroundColor Green

# =============================================================================
# 6. Patch havsfunc for API compatibility
# =============================================================================
Write-Host ""
Write-Host "[5/7] Patching havsfunc for API compatibility..." -ForegroundColor Yellow

$HavsfuncPath = "$SitePackagesDir\havsfunc.py"
if (Test-Path $HavsfuncPath) {
    $Content = Get-Content $HavsfuncPath -Raw
    $PatchesApplied = @()

    # Patch 1: mvtools API (renamed _lambda/_global to lambda/global)
    if ($Content -notmatch "_fix_mv_args") {
        Write-Host "  Applying mvtools API compatibility patch..." -ForegroundColor Gray

        # Add helper function after imports
        $PatchFunction = @"

# Compatibility patch for mvtools API (renamed _lambda/_global to lambda/global)
def _fix_mv_args(args):
    result = {}
    for k, v in args.items():
        if k == '_lambda':
            result['lambda'] = v
        elif k == '_global':
            result['global'] = v
        else:
            result[k] = v
    return result

"@
        # Insert after "import math" line
        $Content = $Content -replace "(import math\r?\n)", "`$1$PatchFunction"

        # Replace analyse_args and recalculate_args calls
        $Content = $Content -replace "\*\*analyse_args\)", "**_fix_mv_args(analyse_args))"
        $Content = $Content -replace "\*\*recalculate_args\)", "**_fix_mv_args(recalculate_args))"
        $PatchesApplied += "mvtools API"
    }

    # Patch 2: DFTTest API (sstring parameter removed in newer versions)
    if ($Content -match "sstring='0.0:4.0 0.2:9.0 1.0:15.0'") {
        Write-Host "  Applying DFTTest API compatibility patch..." -ForegroundColor Gray
        # Replace sstring parameter with sigma (approximate equivalent)
        $Content = $Content -replace "sstring='0.0:4.0 0.2:9.0 1.0:15.0'", "sigma=10.0"
        $PatchesApplied += "DFTTest API"
    }

    # Patch 3: VapourSynth YCOCG removal (no longer exists in newer VS)
    if ($Content -match "vs\.YCOCG") {
        Write-Host "  Applying YCOCG compatibility patch..." -ForegroundColor Gray
        # Remove YCOCG from color family checks (it's deprecated/removed)
        $Content = $Content -replace "input\.format\.color_family not in \[vs\.YUV, vs\.YCOCG\]", "input.format.color_family != vs.YUV"
        $Content = $Content -replace "'LUTDeCrawl: This is not an 8-10 bit YUV or YCoCg clip'", "'LUTDeCrawl: This is not an 8-10 bit YUV clip'"
        $PatchesApplied += "YCOCG removal"
    }

    # Patch 4: EEDI3CL fallback — modern eedi3m plugin removed EEDI3CL (OpenCL).
    # When opencl=True, havsfunc tries core.eedi3m.EEDI3CL which doesn't exist.
    # Fall back to CPU EEDI3 so opencl mode works (NNEDI3CL still uses GPU).
    # Two locations: santiag_stronger (12-space indent) and QTGMC_Interpolate (8-space indent).
    # Must patch deeper indent first to avoid substring matches with .Replace().
    $PatchedEedi3cl = $false

    # 4a: santiag_stronger (12-space indent, uses mdis=mdis)
    $OldSantiag = "            myEEDI3 = core.eedi3m.EEDI3CL`n"
    if ($Content.Contains($OldSantiag)) {
        Write-Host "  Applying EEDI3CL fallback patch (santiag_stronger)..." -ForegroundColor Gray
        $NewSantiag = "            has_eedi3cl = hasattr(core, 'eedi3m') and hasattr(core.eedi3m, 'EEDI3CL')`n            myEEDI3 = core.eedi3m.EEDI3CL if has_eedi3cl else (core.eedi3m.EEDI3 if hasattr(core, 'eedi3m') else core.eedi3.eedi3)`n"
        $Content = $Content.Replace($OldSantiag, $NewSantiag)

        $OldSantiagArgs = "            eedi3_args = dict(alpha=alpha, beta=beta, gamma=gamma, nrad=nrad, mdis=mdis, vcheck=vcheck, device=device)`n"
        $NewSantiagArgs = "            eedi3_args = dict(alpha=alpha, beta=beta, gamma=gamma, nrad=nrad, mdis=mdis, vcheck=vcheck, device=device) if has_eedi3cl else dict(alpha=alpha, beta=beta, gamma=gamma, nrad=nrad, mdis=mdis, vcheck=vcheck)`n"
        $Content = $Content.Replace($OldSantiagArgs, $NewSantiagArgs)
        $PatchedEedi3cl = $true
    }

    # 4b: QTGMC_Interpolate (8-space indent, uses mdis=EdiMaxD)
    $OldQtgmc = "        myEEDI3 = core.eedi3m.EEDI3CL`n"
    if ($Content.Contains($OldQtgmc)) {
        Write-Host "  Applying EEDI3CL fallback patch (QTGMC_Interpolate)..." -ForegroundColor Gray
        $NewQtgmc = "        has_eedi3cl = hasattr(core, 'eedi3m') and hasattr(core.eedi3m, 'EEDI3CL')`n        myEEDI3 = core.eedi3m.EEDI3CL if has_eedi3cl else (core.eedi3m.EEDI3 if hasattr(core, 'eedi3m') else core.eedi3.eedi3)`n"
        $Content = $Content.Replace($OldQtgmc, $NewQtgmc)

        $OldQtgmcArgs = "        eedi3_args = dict(alpha=alpha, beta=beta, gamma=gamma, nrad=nrad, mdis=EdiMaxD, vcheck=vcheck, device=device)`n"
        $NewQtgmcArgs = "        eedi3_args = dict(alpha=alpha, beta=beta, gamma=gamma, nrad=nrad, mdis=EdiMaxD, vcheck=vcheck, device=device) if has_eedi3cl else dict(alpha=alpha, beta=beta, gamma=gamma, nrad=nrad, mdis=EdiMaxD, vcheck=vcheck)`n"
        $Content = $Content.Replace($OldQtgmcArgs, $NewQtgmcArgs)
        $PatchedEedi3cl = $true
    }

    if ($PatchedEedi3cl) {
        $PatchesApplied += "EEDI3CL fallback"
    }

    # Patch 5: Bob() bit depth - fmtconv's generic (non-x86-SIMD) VERTICAL
    # resampler returns black for any input below 16-bit, and havsfunc's Bob()
    # bobs fields with fmtc.resample(scalev=2, ...). Windows x64 is NOT affected
    # (its SSE2/AVX2 scalers override the broken generic path) - this is applied
    # here purely so every platform generates identical output from an identical
    # havsfunc. On arm64 it is a real fix: it repaired QTGMC's Placebo/Very Slow
    # presets (the only ones defaulting NoiseProcess=2, whose noise pass calls
    # Bob) and the Draft preset (EdiMode='bob'). Promoting to 16-bit is a no-op
    # for quality here because fmtc.resample already outputs 16-bit from 8-bit
    # input, and Bob()'s existing tail dithers back to the source depth.
    $OldBob = "    clip = core.std.SeparateFields(clip, tff).fmtc.resample(scalev=2, kernel='bicubic', a1=b, a2=c, interlaced=1, interlacedd=0)`n"
    if ($Content.Contains($OldBob)) {
        Write-Host "  Applying Bob 16-bit resample patch..." -ForegroundColor Gray
        $NewBob = "    _bob_fields = core.std.SeparateFields(clip, tff)`n" +
                  "    if bits < 16:`n" +
                  "        _bob_fields = core.fmtc.bitdepth(_bob_fields, bits=16)`n" +
                  "    clip = _bob_fields.fmtc.resample(scalev=2, kernel='bicubic', a1=b, a2=c, interlaced=1, interlacedd=0)`n"
        $Content = $Content.Replace($OldBob, $NewBob)
        $PatchesApplied += "Bob 16-bit resample"
    }

    # Patch 6: prefer the NEON nnedi3 over the scalar znedi3 on ARM.
    # znedi3's SIMD kernels are x86-only, so the ARM bundles build it with X86=0
    # and it runs fully scalar; the bundled dubhater nnedi3 ships real NEON
    # kernels and is 6.3x faster for the same call (measured on an M1, QTGMC
    # Slow: 37.8s vs 5.95s of CPU). havsfunc hardcodes znedi3 whenever it is
    # present, so without this every ARM deinterlace pays that cost.
    # Windows x64 is NOT affected - the runtime check below keeps it on znedi3
    # exactly as before. This is applied here purely so every platform generates
    # identical output from an identical havsfunc, same as patch 5.
    $OldEdi = "myNNEDI3 = core.znedi3.nnedi3 if hasattr(core, 'znedi3') else core.nnedi3.nnedi3"
    if ($Content -notmatch "_nnedi3_impl" -and $Content.Contains($OldEdi)) {
        Write-Host "  Applying ARM nnedi3 preference patch..." -ForegroundColor Gray
        # Leading whitespace is untouched, so this covers all three call sites
        # (daa, santiag, QTGMC) despite their differing indentation.
        $Content = $Content.Replace($OldEdi, "myNNEDI3 = _nnedi3_impl()")
        $PatchFunction = @"

# Prefer the NEON nnedi3 over the scalar znedi3 on ARM (see download-deps-*).
def _nnedi3_impl():
    import platform
    if platform.machine().lower() in ('arm64', 'aarch64') and hasattr(core, 'nnedi3'):
        return core.nnedi3.nnedi3
    return core.znedi3.nnedi3 if hasattr(core, 'znedi3') else core.nnedi3.nnedi3

"@
        $Content = $Content -replace "(import math\r?\n)", "`$1$PatchFunction"
        $PatchesApplied += "ARM nnedi3 preference"
    }

    # Patch 7: route std.Expr through akarin's LLVM JIT.
    # VapourSynth's own Expr JIT is x86-only, so ARM walks the whole bytecode
    # program once per pixel. Windows x64 already has that JIT and gains far
    # less, but this is applied here so every platform generates identical
    # output from an identical havsfunc - the same reasoning as patches 5 and 6.
    # havsfunc has 116 core.std.Expr sites, so rebind the module's `core` to a
    # proxy that swaps only .std.Expr and forwards everything else untouched.
    # The shim installs only when akarin is present; where it is absent `core`
    # stays the real core, with no wrapper and no behaviour change.
    if ($Content -notmatch "_akarin_expr") {
        Write-Host "  Applying akarin Expr routing patch..." -ForegroundColor Gray
        $PatchFunction = @"

# Route std.Expr through akarin's LLVM JIT where present (see download-deps-*).
_akarin_expr = getattr(getattr(core, 'akarin', None), 'Expr', None)
if _akarin_expr is not None:
    class _ExprStd:
        __slots__ = ('_std',)
        def __init__(self, std):
            self._std = std
        def __getattr__(self, name):
            return _akarin_expr if name == 'Expr' else getattr(self._std, name)

    class _ExprCore:
        __slots__ = ('_core', '_std')
        def __init__(self, c):
            self._core = c
            self._std = _ExprStd(c.std)
        def __getattr__(self, name):
            return self._std if name == 'std' else getattr(self._core, name)

    core = _ExprCore(core)

"@
        $Content = $Content -replace "(import math\r?\n)", "`$1$PatchFunction"
        $PatchesApplied += "akarin Expr routing"
    }

    # Patch 8: havsfunc's mask ANDs as one Expr (task #82).
    # LUTDeCrawl and LUTDeRainbow AND two masks with
    # core.std.Lut2(a, b, function=lambda x, y: x & y): eight calls, the only
    # Lut2 calls in havsfunc. At 10 bits VapourSynth calls that lambda 2^20
    # times per table, so each filter spent 7.9 s building tables on an M1 at
    # every script evaluation: every preview of a 10/12/16-bit source paid it.
    # In every call one operand is a strict 0/peak mask (Binarize, or an Expr
    # giving `{peak} 0 ?`), and then x & y == min(x, y) exactly, so
    # Expr 'x y min' gives the same picture in no measurable time. R78's
    # std.Expr has no bitand, and akarin's would leave macOS x64 out. Applied
    # here so every platform runs an identical havsfunc, as patches 5-7. The
    # counts are checked, so a havsfunc that changes these calls fails the
    # build (docs/reports/task-82-havsfunc-mask-and).
    if ($Content -notmatch "_mask_and") {
        Write-Host "  Applying mask AND as Expr patch..." -ForegroundColor Gray
        $OldCall = "core.std.Lut2("
        $OldFn = ", function=lambda x, y: x & y)"
        $OldFnMl = ",`n                          function=lambda x, y: x & y)"
        $Counts = @(
            ([regex]::Matches($Content, [regex]::Escape($OldCall))).Count,
            ([regex]::Matches($Content, [regex]::Escape($OldFn))).Count,
            ([regex]::Matches($Content, [regex]::Escape($OldFnMl))).Count
        )
        if (($Counts -join ",") -ne "8,7,1") {
            throw "havsfunc's Lut2 calls changed (calls, one-line, multi-line = $($Counts -join ', '), expected 8, 7, 1): patch 8 no longer applies"
        }
        $Content = $Content.Replace($OldFnMl, ")").Replace($OldFn, ")").Replace($OldCall, "_mask_and(")
        $PatchFunction = @"

# AND of two masks, one always 0 or peak, so min is exact (see download-deps-*).
def _mask_and(clipa, clipb):
    return core.std.Expr([clipa, clipb], ['x y min'])

"@
        $Content = $Content -replace "(import math\r?\n)", "`$1$PatchFunction"
        $PatchesApplied += "mask AND as Expr (8 sites)"
    }

    if ($PatchesApplied.Count -gt 0) {
        Set-Content $HavsfuncPath $Content -NoNewline
        Write-Host "  havsfunc patched ($($PatchesApplied -join ', '))" -ForegroundColor Green
    } else {
        Write-Host "  havsfunc already patched" -ForegroundColor Gray
    }
} else {
    Write-Host "  havsfunc.py not found, skipping patch" -ForegroundColor Yellow
}

# =============================================================================
# 7. NNEDI3 Weights (if not already copied with znedi3)
# =============================================================================
Write-Host ""
Write-Host "[6/7] Verifying NNEDI3 weights..." -ForegroundColor Yellow

$WeightsPath = "$PluginsDir\nnedi3_weights.bin"
if (-not (Test-Path $WeightsPath)) {
    Write-Host "  Downloading nnedi3_weights.bin..." -ForegroundColor Gray
    # Pinned (task #110). The file is at the repo's root: the old
    # raw/master/znedi3/ path does not exist, so this fallback never worked.
    $Znedi3Commit = "34b2aa9f5d10c31775469b7a358f1ff52375ed1e"
    $WeightsUrl = "https://github.com/sekrit-twc/znedi3/raw/$Znedi3Commit/nnedi3_weights.bin"
    Download-File -Url $WeightsUrl -OutFile $WeightsPath
    Write-Host "  NNEDI3 weights installed" -ForegroundColor Green
} else {
    Write-Host "  NNEDI3 weights already installed" -ForegroundColor Gray
}

# =============================================================================
# 7.5 VSScript smoke test
# =============================================================================
# Run VSPipe --version with the same environment the worker uses. This forces
# VSScript to spin up its embedded Python and import vapoursynth, which fails
# ("Failed to initialize VSScript") if the core vapoursynth.dll isn't sitting
# next to vapoursynth.pyd, python is mis-wired, etc. Catching it here turns a
# silently-broken bundle into a red build instead of a runtime failure that
# only the preview integration test would surface.
Write-Host ""
Write-Host "[7.5/8] Verifying VSScript initializes..." -ForegroundColor Yellow
$VSPipeExe = "$VSDir\Lib\site-packages\vapoursynth\vspipe.exe"
if (Test-Path $VSPipeExe) {
    $env:PYTHONNOUSERSITE = "1"
    $env:PYTHONHOME = $VSDir
    $env:PYTHONPATH = "$VSDir\Lib\site-packages"
    $env:VAPOURSYNTH_EXTRA_PLUGIN_PATH = $PluginsDir
    $env:PATH = "$FullTargetDir\ffmpeg;$VSDir;$env:PATH"
    $VsVersion = & $VSPipeExe --version 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0 -or $VsVersion -notmatch "Core R") {
        throw "VSScript smoke test failed (exit $LASTEXITCODE). VSPipe --version output:`n$VsVersion"
    }
    if (-not $VsVersion.Contains($VSPipeMarker)) {
        throw "VSPipe --version lacks the frame-done count fix's marker (task #68):`n$VsVersion"
    }
    Write-Host "  VSScript OK: $(($VsVersion -split "`n" | Where-Object { $_ -match 'Core R' } | Select-Object -First 1).Trim())" -ForegroundColor Green
} else {
    throw "VSPipe.exe not found at $VSPipeExe"
}

# =============================================================================
# 7.6 Version file
# =============================================================================
# Without this the app considers a locally-built deps tree "missing" on startup
# ("DependencyManager: Version file missing") and downloads the published bundle
# straight over the top of it. That is destructive whenever the local tree is
# ahead of the release - building R78 here and then launching the app silently
# restored the R73 bundle. Stamp the version the app expects so a freshly built
# tree reads as current. macOS and Linux already write this file.
Write-Host ""
Write-Host "[7.6/8] Writing version file..." -ForegroundColor Yellow
$DepsVersionJson = Join-Path $ProjectRoot "app\assets\deps-version.json"
$ExpectedVersion = (Get-Content $DepsVersionJson -Raw | ConvertFrom-Json).version
[ordered]@{
    version     = $ExpectedVersion
    installedAt = (Get-Date).ToUniversalTime().ToString("o")
    platform    = "windows-x64"
    tier        = $Tier
    buildType   = "source"
} | ConvertTo-Json | Set-Content -Path "$FullTargetDir\version.json" -Encoding utf8
Write-Host "  version.json written ($ExpectedVersion, $Tier)" -ForegroundColor Green

# =============================================================================
# 8. Cleanup
# =============================================================================
Write-Host ""
Write-Host "[7/7] Cleaning up..." -ForegroundColor Yellow

Remove-Item $TempDir -Recurse -Force -ErrorAction SilentlyContinue
Write-Host "  Cleanup complete" -ForegroundColor Green

# =============================================================================
# Summary
# =============================================================================
Write-Host ""
Write-Host "=== Installation Complete ===" -ForegroundColor Cyan
Write-Host ""
Write-Host "Dependencies installed to: $FullTargetDir" -ForegroundColor White
Write-Host ""
Write-Host "Directory structure:" -ForegroundColor White
Write-Host "  $FullTargetDir\"
Write-Host "    vapoursynth\           - VapourSynth + Python 3.12 + vspipe.exe"
Write-Host "      vs-plugins\          - VS plugins (.dll)"
Write-Host "      Lib\site-packages\   - Python packages (havsfunc, mvsfunc, etc.)"
Write-Host "    ffmpeg\                - FFmpeg binaries"
Write-Host ""
Write-Host "Next steps:" -ForegroundColor Yellow
Write-Host "  1. Build the Rust worker: cd worker && cargo build --release"
Write-Host "  2. Build the Flutter app: cd app && flutter build windows"
Write-Host ""
