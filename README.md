<img src="docs/images/icon.png" alt="VapourBox" width="120" align="right">

# VapourBox

A desktop app for archiving, converting and restoring video — tape captures, camcorder footage, film scans, DVDs and anime — with the tools the restoration community already trusts, and no scripting.

[![Latest release](https://img.shields.io/github/v/release/StuartCameronCode/VapourBox?label=download)](https://github.com/StuartCameronCode/VapourBox/releases/latest)
![Platforms](https://img.shields.io/badge/platforms-macOS%20%7C%20Windows%20%7C%20Linux-blue)
[![License: GPL v3](https://img.shields.io/badge/license-GPLv3-green)](LICENSE)

VapourBox runs [VapourSynth](https://www.vapoursynth.com/), QTGMC and FFmpeg for you: no scripts to write, no plugins to install, no terminal. Everything it needs is downloaded on first launch. It's free, open source, runs on macOS, Windows and Linux, and all processing stays on your machine.

![VapourBox deinterlacing an interlaced capture: the preview split between the original and the deinterlaced result, with the processing queue and the filter pipeline alongside](docs/images/screenshot.png)

## What it does

- **Converts and archives.** Reads camcorder DV and AVCHD, MPEG-2 from discs and recorders, MXF, and ordinary MP4/MKV/AVI/MOV files, including formats consumer converters mishandle (NTSC DV's 4:1:1 chroma, 10–16-bit film scans). Writes H.264, H.265, AV1, ProRes, uncompressed 10-bit 4:2:2 (v210) or lossless FFV1, with hardware encoding where available. DVDs and `VIDEO_TS` folders are read directly, and aspect ratio is carried through correctly.
- **Fixes how the picture is stored.** Detects interlaced and telecined sources, then deinterlaces with QTGMC or recovers the original film frames with inverse telecine (or by stripping soft-telecine flags).
- **Cleans up old footage.** Optional filters for tape noise, smeared colour, dust and scratches, flicker, ghosting, compression blocking, banding, camera shake and dark, flat pictures. They're off until you turn them on, and the presets turn on what a given kind of source needs.
- **Colours black-and-white footage.** **Colourisation** predicts colour for film scans, old broadcasts and home movies with AI (DDColor or DeOldify Video, each an optional download), steadied across frames, and keeps the brightness of every pixel exactly as it was, so the result can be graded in Color Correction.
- **Restores faces.** **Face Restoration** finds the faces in a soft VHS or low-resolution picture and redraws them with AI (RestoreFormer++, or GFPGAN or CodeFormer for non-commercial use) at the output resolution, steadied across frames to keep flicker down, leaving every other pixel untouched.
- **Restores anime.** **Descale** undoes the upscale most HD anime went through in production, **BM3D** cleans flat colour without smearing lines, and **AI upscaling** redraws line art at 2× or 4×: Real-ESRGAN (sharpest, fastest), Real-CUGAN (gentler, with denoising) or AnimeJaNai (trained on HD anime), each an optional download.
- **Upscales live action** with AI models trained on real-world footage, each an optional download: Real-ESRGAN General (fast, with a noise-removing variant), Live Action SPAN (repairs compression, blur and halos on DVD and broadcast sources while keeping colour), or Real-ESRGAN x4plus (most detailed, slow). An **AI Strength** control blends any AI upscale back towards a plain one.
- **Converts frame rates** — the broadcast standards or any rate you type in (24 → 48 or 60, say) — with motion interpolation or the **RIFE** AI interpolator (an optional download).
- **Restores the sound too.** Replaces a dead channel, lines up the two channels of a mono tape that are slightly out of step, removes hum (with fixed notches, or by tracking every harmonic as tape speed wanders), rumble, clicks, clipping and hiss, takes steady noise out from under speech and music with the **UVR-DeNoise-Lite** AI model, cleans up speech with the **DeepFilterNet** AI model, puts sound that is out of step or drifting back in sync, and evens out loudness.
- **Handles subtitles and tracks.** Keeps or leaves out each audio and subtitle track, writes the source's text subtitles as `.srt` files or burns one into the picture, and writes new subtitles from speech with Whisper AI.

## How it works

1. **Add a source.** Drop in a file, a folder, or a `VIDEO_TS` folder, or open a DVD. VapourBox reports what it found (interlaced, telecined or progressive), so you don't have to guess.
2. **Choose the output and any processing.** Pick the output format in the **Output** stage at the end of the filter list, then start from a preset named after your source (VHS Cleanup, DV Camcorder Tape, Anime DVD, …) or switch filters on yourself. Filters that suit the source are marked **Suggested** — Noise Reduction and Dehalo too, when a quick measurement of the picture (run in the background as the video loads) finds it clearly noisy or ringing around its edges. For a noisy source the Noise Reduction panel also says which Strength suits the noise it measured.
3. **Check the preview, then run.** A before/after preview updates as you change settings, and **Preview** plays a few seconds of the result with sound. Queue as many files as you like and leave them to run.

## Download

**[Latest release →](https://github.com/StuartCameronCode/VapourBox/releases/latest)**

| Platform | Minimum OS | File |
|----------|------------|------|
| macOS (Apple Silicon) | macOS 15 Sequoia | `VapourBox-x.x.x-macos-arm64.dmg` |
| macOS (Intel) | macOS 12 Monterey | `VapourBox-x.x.x-macos-x64.dmg` |
| Windows (x64) | Windows 10/11 | `VapourBox-x.x.x-windows-x64-setup.exe` |
| Linux (x64) | glibc 2.39 (Ubuntu 24.04, Debian 13, Fedora 44, Arch) | `VapourBox-x.x.x-x86_64.AppImage` |
| Linux (arm64) | glibc 2.39 (Ubuntu 24.04, Debian 13, Fedora 44) | `VapourBox-x.x.x-aarch64.AppImage` |

There is no account, no telemetry, and nothing is uploaded.

<details>
<summary><b>Installing on macOS</b></summary>

1. Download the `.dmg` for your Mac (Apple menu → About This Mac): `arm64` for Apple Silicon, `x64` for Intel.
2. Open it and drag **VapourBox** to Applications.
3. The first launch downloads its processing components (~130 MB on Apple Silicon, ~115 MB on Intel).

VapourBox is signed with an Apple Developer ID and notarized, so it opens without Gatekeeper warnings.

</details>

<details>
<summary><b>Installing on Windows</b></summary>

1. Download the `-setup.exe` installer and run it.
2. The installer isn't code-signed, so SmartScreen may say it "protected your PC". Choose **More info → Run anyway**.
3. Launch VapourBox from the Start menu. The first launch downloads its processing components (~210 MB).

It installs for your user only (`%LOCALAPPDATA%\Programs\VapourBox`), so it never asks for administrator rights. A newer installer upgrades in place; uninstalling from **Settings → Apps** also removes the downloaded components, and leaves your presets alone.

**Portable option:** each release also has a `.zip` of the same build. Extract it anywhere you can write to (e.g. `C:\VapourBox`, not `Program Files`) and run `vapourbox.exe`.

</details>

<details>
<summary><b>Installing on Linux</b></summary>

1. Download the `.AppImage` for your machine (`x86_64` for Intel/AMD, `aarch64` for ARM).
2. Make it executable: `chmod +x VapourBox-x.x.x-x86_64.AppImage` (or tick *Allow executing file as program* in its Properties).
3. Run it. The AppImage carries its processing components, so it works offline from the first launch.

To get a menu entry and in-place updates, open it with [Gear Lever](https://github.com/mijorus/gearlever), [AppImageLauncher](https://github.com/TheAssassin/AppImageLauncher) or [AppImageUpdate](https://github.com/AppImageCommunity/AppImageUpdate).

Where an AppImage can't be mounted, use the `.tar.gz` of the same build: extract it and run `./vapourbox`. It downloads its processing components (~265 MB on x64, ~225 MB on ARM) on first launch.

</details>

## Hardware and add-ons

**GPU features.** RIFE frame interpolation and AI upscaling run on the graphics card through Vulkan: on any Apple Silicon Mac, and on Windows and Linux x64 PCs with a current graphics driver. They aren't available on Intel Macs or Linux on ARM yet. GPU deinterlacing and KNLMeans denoising use OpenCL instead; without it, deinterlacing falls back to the CPU, and NLMeans gives KNLMeans' result on the CPU. Whenever you choose a GPU feature your machine can't run, VapourBox says what's missing and how to fix it. Face Restoration and Colourisation run through the AI runtime instead: on the graphics card and Neural Engine on an Apple Silicon Mac (Core ML; CodeFormer and DDColor are prepared for the graphics card once, in the background when you choose them, and kept in a cache whose size **Settings → Add-ons** sets; DDColor once per render size, and its previews run on the CPU until it is ready), on any DirectX 12 graphics card on Windows (DirectML), and on the CPU on Intel Macs and Linux, which is several times slower. (On Intel Macs, Core ML could crash the job while preparing the model, so VapourBox doesn't use it there.) On Windows, RIFE and the AI runtime also need the Microsoft Visual C++ Redistributable. On Intel Macs, Face Restoration, Colourisation, DeepFilterNet and UVR-DeNoise-Lite need macOS 13 or later, and UVR-DeNoise-Lite runs at about 8 times real time there (a 2-hour soundtrack in about 15 minutes; 10 to 19 times on the Windows and Linux processors measured).

**Add-ons.** A few features use third-party downloads that aren't part of VapourBox: the Whisper engine and language models for subtitles, the models for AI upscaling (anime and live action) and for RIFE frame interpolation, DeepFilterNet for speech enhancement and UVR-DeNoise-Lite for soundtrack noise removal in Audio Restoration, the face restoration and colourisation models, and the AI runtime (Microsoft's ONNX Runtime) that AI model add-ons run on. VapourBox offers to download one the first time you need it, stating its source, size and licence, and **Settings → Add-ons** installs or removes them at any time. AnimeJaNai is free for **non-commercial use only** (CC BY-NC-SA 4.0); for paid work, use Real-ESRGAN or Real-CUGAN instead. Of the face restoration models, RestoreFormer++ (the default) is free for any use; GFPGAN and CodeFormer are for **non-commercial use only**. UVR-DeNoise-Lite's model states **no licence** (Ultimate Vocal Remover's code is MIT, its model files say nothing): it is offered only as an optional download, and whether your use of it is appropriate is for you to judge.

**Older processors.** Intel and AMD CPUs from before about 2013 (no AVX2) are supported on every platform. VapourBox checks the processor on first launch and installs a matching set of components, which runs some filters more slowly but never differently.

## Output formats

All of these are set in the **Output** stage at the end of the filter list. **Settings** keeps what belongs to your computer: General, Input, Add-ons and Changes.

| | |
|---|---|
| **Video** | H.264, H.265, AV1 (SVT-AV1, in MP4 or MKV, 8- or 10-bit 4:2:0; other formats are converted to fit, field by field), ProRes (Proxy to 4444 XQ), uncompressed 10-bit 4:2:2 (v210, for Premiere and Resolve: MOV is the container to choose), FFV1, HuffYUV or FFVHuff (lossless); hardware encoding via VideoToolbox, NVENC, Quick Sync or AMF. ProRes and v210 store their own colour format (10-bit 4:2:2, or 4:4:4 for ProRes 4444), converted field by field from an interlaced source. A picture left interlaced is flagged with its field order by ProRes, v210, FFV1, HuffYUV and FFVHuff in MOV and MKV (in AVI only FFV1 keeps it), and H.264 codes it as interlaced (in 4:2:0 only at a height that is a multiple of 4: a 720x486 picture is coded progressive, and the job log says how to keep the fields); H.265, AV1 and the hardware encoders cannot, and the job log says so |
| **Audio** | **Copy when possible** (each track the container can hold is copied as it is, any other converted), **Convert all**, or **No audio**. Converted tracks, and a restored one, use one codec: **Automatic** (lossless where the container holds it: FLAC in MKV, PCM in AVI and beside ProRes or v210, AAC in MP4 and MOV), or AAC, MP3, AC-3, Opus, FLAC or uncompressed PCM (Opus can't go into AVI or MOV, nor FLAC into MOV) |
| **Subtitles** | Every kept subtitle track, the source's and the generated one alike, goes **in the video**, into **.srt files** beside it (`Film.eng.srt`; text tracks only), **both**, or **none**. MP4 and MOV hold text tracks only, AVI none (its text tracks become .srt files). **Burn into the picture**: the generated subtitles, a source track in a chosen language (its forced track first), or a subtitle file |
| **Tracks** | Every audio and subtitle track is kept by default. **Track selection** (first in Audio & Subtitles) leaves out the ones you don't want, per video, and shows what happens to each: copied, converted (a TrueHD track MP4 can't hold is converted while the AAC beside it is copied), restored, burnt in or written as an .srt file. Any audio track can be copied or converted on its own. Matching videos in the queue (episodes of one series) take the same choice in one click. Generated subtitles (Subtitle generation) are added after the kept tracks, tagged with their language |
| **Containers** | MKV, MP4, MOV, AVI |
| **Reads** | `.dv` · `.mts` `.m2ts` · `.vob` `.m2v` `.mpg` `.mpeg` · `.mxf` · `.avi` `.mov` `.mp4` `.mkv` `.ts` `.wmv` `.webm` `.flv`, DVD discs and `VIDEO_TS` folders |
| **Source formats** | 4:1:1 (NTSC DV), 4:1:0, 4:4:0 (some JPEG/MJPEG cameras), 4:2:0/4:2:2/4:4:4 up to 16-bit, RGB, grayscale |
| **Colour format** | Match the source, or convert to 4:2:0 8-bit (plays everywhere), 4:2:0 10-bit (for GPU encoders), 4:2:2 8- or 10-bit, or 4:4:4 10-bit. Matching a 10-bit source makes a 10-bit file, which some players and browsers won't open. v210 is always 4:2:2 10-bit, whatever is chosen |
| **HDR** | HDR10, HLG and Dolby Vision (profiles 7, 8 and 9) are processed and saved as HDR, and shown tone-mapped in the preview. MP4, MOV and MKV files keep HDR10's mastering-display and light-level metadata, whichever encoder you choose. Dolby Vision's own dynamic metadata isn't kept, so the output plays as standard HDR. Dolby Vision Profile 5, used by some streaming services, can't be decoded and shows pink and green |
| **Aspect ratio** | Non-square pixels preserved, even through a resize; or convert to square pixels, force a display aspect, or letterbox to a target size |

## The filter pipeline

Most sources need only a few of these, and the presets pick them for you. Filters run in this fixed order, the same order the app lists them in, whichever are switched on.

| # | Filter | What it fixes |
|---|--------|---------------|
| 1 | **Deinterlace** | Combing on motion: QTGMC for interlaced video, IVTC for telecined film, Bwdif for speed |
| 2 | **Unblend (SRestore)** | Ghostly double images on every movement from a frame-rate conversion done by blending (film on PAL, PAL converted to NTSC): the clean frames are found and the original rate restored |
| 3 | **Edge Repair** | Dirty rows and columns at the edge of a tape capture, rebuilt instead of cropped |
| 4 | **Ghost Removal** | A faint shifted copy of the picture from an aerial or long cable |
| 5 | **Deflicker** | Brightness pulsing between frames, typical of scanned cine film |
| 6 | **DeScratch** | Vertical scratches on scanned film |
| 7 | **SpotLess** | Dust, dirt and single-frame specks |
| 8 | **Descale** | Soft, haloed line art in anime the studio upscaled; **Detect** finds the original resolution |
| 9 | **Noise Reduction** | Grain and video noise. Motion-compensated by default, with one **Strength** control (Light to Very strong) and BM3D, KNLMeans and more under advanced options |
| 10 | **Chroma Denoise** | Blotchy, smeared colour, common on VHS |
| 11 | **Dehalo** | Bright outlines and ringing around edges |
| 12 | **Deblock** | Blocking from heavy compression |
| 13 | **Deband** | Visible steps in gradients and skies |
| 14 | **Anti-Aliasing** | Stair-stepping on diagonal edges: daa, santiag, or SangNom (sharpest) |
| 15 | **Chroma Fixes** | Colour shifted off the picture, bleeding, rainbowing, dot crawl and leftover combing |
| 16 | **Colourisation** | Black-and-white footage, coloured by AI (DDColor or DeOldify Video, optional downloads); the brightness of every pixel is kept exactly |
| 17 | **Color Correction** | Brightness, contrast, saturation, levels, white balance, shadow detail and local contrast, set by hand or measured |
| 18 | **Stabilize** | Shake and weave from telecine, film scans or a handheld camera, and the frame-height "breathing" of pull-through film scanners (8mm, Super 8): measured from the footage, or read per frame from a factor file (`reel.pitch.txt` next to `reel.mp4` is picked up automatically; file format in [docs/PITCH_FACTOR_FILES.md](docs/PITCH_FACTOR_FILES.md)) |
| 19 | **Rotate / Flip** | Sideways, upside-down or mirrored footage |
| 20 | **Crop & Resize** | Black borders, tape blanking and head-switching noise (measured for you by **Detect borders**), scaling and upscaling (edge-directed or AI) with SD colour converted to BT.709 (for HD, or always), and borders to reach an exact frame size |
| 21 | **Face Restoration** | Blurry, low-resolution faces, redrawn by AI at the output resolution (optional download) |
| 22 | **Sharpen** | Soft pictures, sharpened after the resize so the result isn't softened again. One **Strength** control, Light to Very strong |
| 23 | **Film Grain** | Grain added back after denoising, so the picture doesn't look plastic |
| 24 | **Frame Rate** | PAL ↔ NTSC and other rate changes, or any custom rate, by motion interpolation, RIFE, or frame repetition |
| 25 | **Audio Restoration** | A dead channel, mono sound whose two channels are out of step, hum, rumble, clicks, clipping, hiss, sound out of sync or drifting, uneven loudness; noise under speech and music with UVR-DeNoise-Lite; speech enhancement with DeepFilterNet; sound that starts before the picture (broadcast captures) |
| 26 | **Subtitle generation** | Speech-to-text with Whisper AI, from the restored sound |

The order is designed so each step works on the right picture: damage and noise are removed first, the picture is framed and resized next, and only then sharpened and given grain. The frame rate is converted last, so every other filter works on real frames. Borders are added after everything else, so nothing touches them.

With Deinterlace off, an interlaced source stays interlaced, and the filters that work up and down the picture or across frames (SpotLess, Noise Reduction, Chroma Denoise, Dehalo, Deblock, Deband, Anti-Aliasing and Sharpen) work on each field on its own, so the two moments in every frame are never blended together.

Every filter explains in place what it does and when to use it. Where two filters work against each other — sharpening that brings back halos Dehalo removed, for instance — the app tells you.

## Details

<details>
<summary><b>DVDs and folders</b></summary>

**A disc:** click the disc icon in the toolbar, or **Open DVD**. Pick a title from the list (duration, resolution, chapters and audio tracks are shown) and **Add to Queue**; that title alone (its first angle, on a multi-angle disc) is extracted, analysed and queued like any other video. If the title's timestamps restart partway (common when a title spans several parts of the disc), it is joined into one continuous timeline as it is extracted. The same happens to any `.vob`, `.mpg` or `.ts` you add whose timestamps restart: VapourBox decodes it from a joined copy in the temporary files folder, which takes about as much space as the file and is deleted when you remove it from the queue. Checking for a restart means reading the whole file once, which on a network drive can take a minute or two for a full DVD: the video's details and first frame appear straight away, while the timeline, the in/out points and starting a job wait for the check, with its progress shown.

**A ripped disc:** drag in a folder containing `VIDEO_TS`, the `VIDEO_TS` folder itself, or a flat rip (the `VIDEO_TS.IFO` and `.VOB` files directly in a folder). The title picker opens automatically.

**A folder of videos:** drag it in, or use **Open Folder**. It's searched recursively and everything found is queued.

**Encrypted discs.** Most commercial DVDs use CSS encryption. VapourBox doesn't include **libdvdcss** to decrypt them, but uses it if you install it:

- **macOS:** `brew install libdvdcss` (or MacPorts: `sudo port install libdvdcss`)
- **Windows:** put `libdvdcss-2.dll` from [VideoLAN](https://www.videolan.org/developers/libdvdcss.html) next to `vapourbox.exe`
- **Linux:** `sudo apt install libdvdcss2` · `sudo dnf install libdvdcss` (RPM Fusion) · `sudo pacman -S libdvdcss`

> CSS decryption may be legally restricted where you live. VapourBox doesn't endorse or support it; libdvdcss is a third-party library that libdvdread loads if it's present.

</details>

<details>
<summary><b>Preview, timeline and trimming</b></summary>

- **Click** a thumbnail to jump there, or **drag** to scrub. The transport buttons step a frame at a time or jump to either end.
- **Original / Split / Processed** (B / S / P) above the preview show either frame whole or both side by side; in Split, drag the divider all the way to either edge.
- Zoom the preview with the **mouse wheel** or **pinch**; **double-click** resets it. **1:1** shows actual pixels, the way to judge fine detail, and **Fit** shows the whole frame.
- The **mouse wheel** or **pinch** also zooms the timeline around the cursor, and **Shift+wheel** or a **two-finger swipe** pans it.
- **Set In** / **Set Out** process only part of the source, handy for trying settings on a short section.
- **Preview** (or **Space**) plays the processed video, with sound, in a player window of its own: 1, 2, 5, 10 or 30 seconds from the playhead (pick the length from the menu beside the button). It is encoded with your settings as you watch, and starts playing as soon as enough is ready; you can seek within what has been encoded, switch between Original, Split and Processed (B / S / P), and mute it (M). The clip is a temporary file, deleted when you close the window.
- When one source frame becomes several output frames — a frame rate conversion, or double-rate deinterlacing — the frame buttons step through the output's frames one at a time. The readout shows the output frame number and where it falls in the source (fractional between source frames, e.g. `Src 12.4 · Dest 31`; hover it for the totals), and marks frames the conversion **generated**. They are exactly the frames the final video will contain.

</details>

<details>
<summary><b>Keyboard shortcuts</b></summary>

Every button with a shortcut shows it in its tooltip, and **?** lists them all. Shortcuts without ⌘/Ctrl are ignored while you're typing in a text box.

| Action | macOS | Windows / Linux |
|---|---|---|
| Previous / next frame | ← / → | ← / → |
| Back / forward 10 frames | ⇧← / ⇧→ | Shift+← / Shift+→ |
| Go to start / end | Home / End | Home / End |
| Set in / out point | I / O | I / O |
| Go to in / out point | ⇧I / ⇧O | Shift+I / Shift+O |
| Clear in and out points | ⌥X | Alt+X |
| Preview at actual pixels (1:1) / fit | ⌘1 / ⌘0 | Ctrl+1 / Ctrl+0 |
| Play a timed preview | Space | Space |
| Show original / split / processed | B / S / P | B / S / P |
| Zoom timeline in / out / to fit | = / - / \ | = / - / \ |
| Add videos | ⌘O | Ctrl+O |
| Start processing | ⌘↩ | Ctrl+Enter |
| Settings | ⌘, | Ctrl+, |

</details>

<details>
<summary><b>Presets</b></summary>

**For Your Source:** VHS Cleanup, SD Tape → HD (YouTube / TV), DV Camcorder Tape, PAL DVD / Broadcast, DVD IVTC, Anime DVD, 8mm / Super 8 Film Scan and Low-Light Phone / Camera Video. Pick the one that matches what you have.

**Quality Only:** Fast, Balanced and High Quality just deinterlace, with increasing effort, for a picture that's already clean.

Your own presets are saved alongside these, and can be **exported and imported** to share a setup that works for a particular camcorder or capture card. Because a preset can contain custom VapourSynth code and FFmpeg arguments, VapourBox shows you any it contains before importing, and lets you import the preset without them.

Your output settings (folder, filename pattern, codec, container, audio and the rest) are remembered between launches. Picking a preset that doesn't name an output folder keeps the folder you chose.

</details>

<details>
<summary><b>Advanced options</b></summary>

By default each filter shows a short, curated set of choices. **Settings → General → Show advanced options** (or the switch beside any filter's settings) reveals every method and parameter, including:

- all 70+ QTGMC parameters, and opt-in higher-precision deinterlacing (4:2:2 chroma, 16-bit processing);
- the less common denoisers: DFTTest, FFT3DFilter, TTempSmooth, FluxSmooth, STPresso, TemporalDegrain2, BM3D, KNLMeans (GPU), NLMeans (the same filter on the CPU) and a large-window median;
- specialist repairs: the vine dehalo, mpeg2stinx for the comb-like noise of film DVDs, and a fade-fix mode for IVTC (fades added after telecine);
- fine control of edge-directed upscaling (NNEDI3's neurons, quality and prescreener; EEDI3's weights);
- Descale's explicit native width and edge handling.

Turning advanced options off never changes what a filter does: a method a preset chose stays selected and visible.

</details>

<details>
<summary><b>Other settings</b></summary>

All under **Settings → General**:

- **Appearance:** Auto (follows the system), Light, Dark, Monokai or Pride.
- **Temporary Files:** where scratch files go. DVD extraction can need several GB, so move this off a small or slow drive if needed.
- **Existing Output Files:** ask (the default), always overwrite, or always write a new numbered file (`name (2).ext`).
- **Stalled Jobs:** a conversion that makes no progress for 10 minutes is stopped with an error instead of hanging. Raise the limit if long jobs on a slow network drive, or with very slow filters, are stopped while still working, or turn it off.

</details>

<details>
<summary><b>Cancelling a conversion</b></summary>

**Cancel** stops the queue, and the part of the video already encoded is kept and finished so it plays. The progress view stays open with **Show in Finder** (**Show in Explorer** on Windows), **Delete Partial File** and **Done**, so you can look at it before deciding. The same button is there while a video is being encoded.

</details>

<details>
<summary><b>Shutting down after an overnight queue</b></summary>

While a queue runs, tick **Shut down computer when the queue finishes** under the progress bar. When the last video is done, even if some failed, VapourBox counts down for 60 seconds (with **Cancel Shutdown** and **Shut Down Now**), then asks the system to shut down. The option only applies to the run it was ticked for.

A failed video's log is saved first, as `<output name>.error.log` next to where its output would have gone.

The shutdown is never forced, so an app with unsaved work can stop it. VapourBox checks when you tick the option that the shutdown will be allowed:

- **macOS** asks once for permission to control System Events. If you refuse, allow it later in **System Settings → Privacy & Security → Automation**.
- **Linux** needs systemd-logind and an account allowed to power off without a password (normally true for whoever is logged in at the desktop).

While a queue runs, or a DVD title imports, VapourBox also stops the computer from going to sleep on its own, so you don't need to change your power settings for an overnight run. The screen can still turn off, and closing a laptop's lid still puts it to sleep.

</details>

## Compared with other tools

[docs/FEATURE_MAP.md](docs/FEATURE_MAP.md) compares VapourBox, feature by feature, with HandBrake, FastFlix, StaxRip, Hybrid, Shutter Encoder, Topaz Video, Video2X and other AI enhancers, the community VHS restoration tools, and the archival tools (vrecord, DVRescue, QCTools) that work alongside it, including where VapourBox is behind.

## Feedback and bug reports

**Settings → General → "Report a bug or give feedback"** opens the issue tracker. Reports about specific problem sources are especially useful; several fixes came from them.

## Building from source

See [docs/BUILDING.md](docs/BUILDING.md) for build instructions, project structure and the development workflow, and [docs/ADDONS.md](docs/ADDONS.md) for how optional downloads (AI models and the AI runtime) are described, installed and tested. [docs/TWINS.md](docs/TWINS.md) lists the decisions both the worker and the app still make, and why each is kept.

The investigations behind feature decisions (measurements, screenshots and the reasoning, including ideas that weren't built) are written up in [docs/reports/](docs/reports/README.md).

## License

Free software under the [GNU General Public License](LICENSE), version 3 or (at your option) any later version. Full licence texts and third-party attributions are in [licenses/](licenses/).

## Author

Stuart Cameron — [stuart-cameron.com](https://stuart-cameron.com)

## Acknowledgments

VapourBox is a front end to other people's work. Thanks in particular to:

- **QTGMC** by Vit, originally based on TempGaussMC_beta2 by Didée — the deinterlacing algorithm
- **VIVTC** by Fredrik Mellbin — field matching and decimation for inverse telecine
- **VapourSynth** by Fredrik Mellbin — the video processing framework
- **havsfunc**, maintained by HolyWu — the script library QTGMC and many other filters come from
- **MVTools** — the motion estimation QTGMC is built on; VapourSynth port by dubhater, from the AviSynth plugin by Manao with later work by Fizick, Pinterf and the SVP team
- **NNEDI3** by Kevin Stone (tritical) — the edge-directed interpolator behind QTGMC, via **znedi3** by sekrit-twc and dubhater's **nnedi3**, whose NEON kernels make it fast on Apple Silicon and ARM Linux
- **akarin** by Akarin, now maintained by the Jaded Encoding Thaumaturgy project — the expression compiler that makes Apple Silicon and ARM Linux several times faster
- **fmtconv** by Firesledge (Laurent de Soras) — format conversion and resampling
- **zsmooth** by Austin Dworaczyk Wiltshire — chroma denoising (CCD, originally by Sergey Stolyarevsky for VirtualDub) and the RemoveGrain family
- **dubhater** — VapourSynth ports of MVTools, nnedi3, AWarpSharp2, TemporalMedian, FluxSmooth, Bifrost and `adjust`, and FillBorders, which Edge Repair uses
- **HolyWu** — VapourSynth ports of DFTTest, TTempSmooth, TCanny, CTMF, DCTFilter, Deblock, AddGrain, CAS, EEDI3 and NNEDI3CL, and of minamina's **LGhost** (Ghost Removal)
- **Bwdif** by Thomas Mundt and HolyWu, based on YADIF by Michael Niedermayer and James Darnley and the BBC's Weston 3-field algorithm — the fast deinterlacer
- **Fizick** (Alexander G. Balakhnin) — **DeScratch**, and **FFT3DFilter** (VapourSynth port by Yusuke Nakamura)
- **RemoveDirt** by Rainer Wittmann, with additional work by Ferenc Pintér — SpotLess's fast dirt-removal method
- **neo_f3kdb** by Xinyue Lu, forked from flash3kyuu_deband by SAPikachu — Deband
- **DeDot** by Fredrik Mellbin, a port of the AviSynth DeDot filter — rainbow and dot-crawl reduction in Chroma Fixes
- **zimg** by sekrit-twc — the scaling and format-conversion library behind VapourSynth's resizers
- **mawen1250** — Retinex, BM3D and mvsfunc
- **Edoardo Brunetti** (maintained by Jaded Encoding Thaumaturgy) — KNLMeansCL
- **Frechdachs** (maintained by Jaded Encoding Thaumaturgy) — descale
- **vszip** by Julek — CLAHE, the local-contrast lift in Color Correction, and NLMeans, the CPU non-local-means denoiser
- **SangNom** by james1201 and Victor Efimov — the SangNom anti-aliasing method
- **srestore** 2.7e, from havsfunc, ported into VapourBox's filter scripts for the Unblend pass
- **vs-jetpack** by the Jaded Encoding Thaumaturgy project — FixInterlacedFades, vine_dehalo and mpeg2stinx, ported into VapourBox's filter scripts
- **RIFE** by hzwer (with Megvii) — the frame interpolation network, an optional download, run through HolyWu's VapourSynth plugin (built on nihui's rife-ncnn-vulkan and Tencent's ncnn), with **MoltenVK** for Vulkan on macOS
- **Real-ESRGAN** by Xintao Wang and **Real-CUGAN** by bilibili — the anime upscaling networks, an optional download, run through AmusementClub's **vs-mlrt** (VSNCNN)
- **AnimeJaNai** by the-database — anime upscaling models, an optional download (CC BY-NC-SA 4.0, non-commercial use only)
- **RestoreFormer++** by Zhouxia Wang, Jiawei Zhang, Tianshui Chen, Wenping Wang and Ping Luo — the default face restoration model, with the **RetinaFace** detector by biubug6 (Pytorch_Retinaface), the **BiSeNet** face parser by zll (face-parsing.PyTorch) and **facexlib** by Xintao Wang, optional downloads (RestoreFormer++ in an add-on of its own, the detector and parser in the face detection add-on every face model needs)
- **GFPGAN** by THL A29 Limited, a Tencent company, and **CodeFormer** by S-Lab — alternative face restoration models, optional downloads for non-commercial use only
- **DDColor** by Xiaoyang Kang, Tao Yang, Wenqi Ouyang, Peiran Ren, Lingzhi Li and Xuansong Xie, and **DeOldify** by Jason Antic — the colourisation models, optional downloads
- **Real-ESRGAN** general and x4plus/x2plus models by Xintao Wang, and **2xLiveActionV1_SPAN** by jcj83429 — upscaling models for real-world footage, optional downloads (BSD-3-Clause; Apache-2.0)
- **whisper.cpp** by the ggml authors and OpenAI's **Whisper** models — speech recognition for subtitles, an optional download
- **ONNX Runtime** by Microsoft Corporation, with **NumPy** by the NumPy Developers and, on Windows, Microsoft's **DirectML** — the AI runtime add-on that runs the optional AI models, an optional download
- **DeepFilterNet** by Hendrik Schröter — speech enhancement for Audio Restoration, an optional download that VapourBox builds from its source so it writes 32-bit float sound (MIT or Apache-2.0)
- **UVR-DeNoise-Lite** from Ultimate Vocal Remover's model repository (TRvlvr/model_repo) — soundtrack noise removal for Audio Restoration, an optional download whose model states no licence; its signal path is ported from **Ultimate Vocal Remover** (Anjok07, Aufr33), built on **vocal-remover** by tsurumeso, as copied in **python-audio-separator** by karaokenerds (MIT)
- **cathar** by the cathar Authors — the adaptive de-hum behind Audio Restoration's tracking hum removal and the lag estimate behind its stereo alignment, ported into the worker (MIT or Apache-2.0)
- **libdvdread** by VideoLAN — DVD reading
- **FFmpeg** — encoding and decoding
- **mpv** (libmpv) by the mpv contributors, through **media_kit** by Hitesh Kumar Saini — the timed preview's player (libmpv LGPL-2.1-or-later as built on macOS and Windows, GPL-2.0-or-later from Ubuntu on Linux; media_kit MIT)
- **Hybrid** by Selur — the inspiration for this project

Full licence texts, copyright holders and every bundled component are listed in [`licenses/NOTICES.txt`](licenses/NOTICES.txt). If an attribution there is wrong, please [open an issue](https://github.com/StuartCameronCode/VapourBox/issues) and it will be fixed.

<details>
<summary><b>Pre-built binary sources</b></summary>

Components taken pre-built rather than compiled from source come unmodified from:

- **[yuygfgg/Macos_vapoursynth_plugins](https://github.com/yuygfgg/Macos_vapoursynth_plugins)** — neo_f3kdb, TTempSmooth, VIVTC and the FFTW libraries on Apple Silicon
- **[Stefan-Olt/vs-plugin-build](https://github.com/Stefan-Olt/vs-plugin-build)** — several of the Intel Mac build's plugins (MVTools, znedi3, EEDI3m, MiscFilters, RemoveGrain, AddGrain, CAS, Deblock and AWarpSharp2), TemporalMedian on both Macs, and RemoveDirt on both Macs and Linux x64
- **[ffmpeg.martin-riedl.de](https://ffmpeg.martin-riedl.de)** — static FFmpeg for Apple Silicon and Intel Macs
- **[BtbN/FFmpeg-Builds](https://github.com/BtbN/FFmpeg-Builds)** — static FFmpeg for Windows and Linux; the pinned build is kept unchanged on this project's [`ffmpeg-mirror-v1`](https://github.com/StuartCameronCode/VapourBox/releases/tag/ffmpeg-mirror-v1) release, because BtbN deletes its dated builds after a few weeks
- **[python-build-standalone](https://github.com/astral-sh/python-build-standalone)** — the relocatable Python used on macOS and Linux
- **[python.org](https://www.python.org/downloads/windows/)** — the embeddable Python used on Windows
- **[PyPI](https://pypi.org)** — the plugins their authors publish as wheels: akarin, Bifrost, bwdif, dedot, descale, SangNom and vszip (and on Windows also BM3D and KNLMeansCL). The Intel Mac build compiles dedot and vszip itself, and has no akarin
- **The plugins' own GitHub releases** — about half of the Windows plugins, the VapourSynth R78 wheel on Windows (its `vspipe.exe` is replaced, see below), and zsmooth
- **[ldesoras.fr](https://ldesoras.fr/)** — fmtconv on Windows
- **[fftw.org](https://www.fftw.org/install/windows.html)** — FFTW on Windows
- **[ShiftMediaProject/libdvdread](https://github.com/ShiftMediaProject/libdvdread)** — libdvdread on Windows
- **[media-kit/libmpv-darwin-build](https://github.com/media-kit/libmpv-darwin-build)** and **[media-kit/libmpv-win32-video-build](https://github.com/media-kit/libmpv-win32-video-build)** — libmpv for the timed preview's player on macOS and Windows; on Linux it is Ubuntu's, copied into the app
- **[Ubuntu's archive](https://snapshot.ubuntu.com)** — on Linux, the FFTW, Boost, libdvdread and OpenCL ICD loader libraries, at the versions of one pinned archive snapshot
- **[styler00dollar/VapourSynth-RIFE-ncnn-Vulkan](https://github.com/styler00dollar/VapourSynth-RIFE-ncnn-Vulkan)** — the RIFE plugin
- **[AmusementClub/vs-mlrt](https://github.com/AmusementClub/vs-mlrt)** — VSNCNN on Windows (macOS and Linux build it from source)
- **[Tencent/ncnn](https://github.com/Tencent/ncnn)** — the ncnn library VSNCNN is built against on macOS and Linux
- **[KhronosGroup/MoltenVK](https://github.com/KhronosGroup/MoltenVK)** — Vulkan on macOS
- **[Homebrew](https://brew.sh)** — the `whisper-cpp` build used for the macOS subtitle add-on

Some components are built from source with VapourBox's own patches, on every platform: VapourSynth's `vspipe` (an upstream fix backported), FFT3DFilter, DCTFilter, DFTTest (on Apple Silicon from [yuygfgg's sse2neon fork](https://github.com/yuygfgg/VapourSynth-DFTTest)), LGhost, CTMF, TCanny and Retinex, plus EEDI3m on Apple Silicon and Linux and fmtconv on macOS and Linux. On Windows these are compiled with Zig. The patches are in [`Scripts/patches/`](Scripts/patches/), each with the reason in its header.

Both Mac builds compile zimg and Boost from checksum-verified release tarballs. The Intel Mac build also compiles FFTW and its other support libraries to run on macOS 12, and is the one build without `akarin`, whose only macOS build needs macOS 14. Intel Macs don't need it: VapourSynth's own expression compiler covers them.

</details>
