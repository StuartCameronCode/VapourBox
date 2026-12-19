#!/bin/bash
# Builds the per-field probe's fixtures into $SCRATCH/fx (issue #330).
#
#   film_ref.yuv   - 120 frames of Tests/TestResources/small_clip.mp4
#                    (frames 1400-1519), taken as 50 Hz field-time samples and
#                    scaled to 720x576: the progressive ground truth.
#   film_clean.yuv - the same woven into 60 TFF interlaced frames (25i), each
#                    field the matching rows of one 50p frame. This is the
#                    truth an interlaced output is scored against.
# The noisy inputs are made in probe.py (grain.Add, fixed seed).
# Same recipe as docs/reports/2026-11-deblock-order's "film" fixture.
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE/../../../.."
S="${SCRATCH:?set SCRATCH to your scratch directory}"
FF="deps/macos-arm64/ffmpeg/ffmpeg -v error -y"
mkdir -p "$S/fx"
$FF -i Tests/TestResources/small_clip.mp4 \
    -vf "select=between(n\,1400\,1519),setpts=N/50/TB,scale=720:576:flags=spline,format=yuv420p" \
    -fps_mode passthrough -f rawvideo "$S/fx/film_ref.yuv"
$FF -f rawvideo -pix_fmt yuv420p -s 720x576 -framerate 50 -i "$S/fx/film_ref.yuv" \
    -vf interlace=scan=tff:lowpass=0 -fps_mode passthrough -f rawvideo "$S/fx/film_clean.yuv"
ls -la "$S/fx"
