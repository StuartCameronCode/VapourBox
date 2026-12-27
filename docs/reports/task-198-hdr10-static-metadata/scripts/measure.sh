#!/bin/bash
# HDR10 static metadata through each encoder and container (task #198).
#   measure.sh <ffmpeg dir> <work dir>  > ../data/measure.txt
# Pipes a 720p 10-bit PQ clip in as Y4M, as the worker does, with and without
# ffmpeg's -mastering_display / -content_light input options. About 15 s.
set -euo pipefail
FF="$1/ffmpeg"; FP="$1/ffprobe"; W="$2"; mkdir -p "$W"
HERE="$(cd "$(dirname "$0")" && pwd)"
export SVT_LOG=1
TAGS=(-colorspace bt2020nc -color_primaries bt2020 -color_trc smpte2084 -color_range tv)
MD='G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1)'
SVTMD='G(0.265,0.69)B(0.15,0.06)R(0.68,0.32)WP(0.3127,0.329)L(1000,0.0001)'
OPTS=(-mastering_display "$MD" -content_light 1000,400)
"$FF" -version | head -1 | cut -d- -f1
"$FF" -y -v error -f lavfi -i testsrc2=s=1280x720:r=24000/1001,format=yuv420p10le -frames:v 60 -strict -1 "$W/in.y4m"

show() { python3 "$HERE/side_data.py" "$FP" "$1"; }
frames() { "$FF" -v error -i "$1" -map 0:v -f framemd5 - | grep -v '^#' | shasum | cut -c1-12; }
packets() { "$FP" -v error -select_streams v:0 -show_entries packet=pts,dts,size,flags -of csv "$1" | shasum | cut -c1-12; }
# enc <output> <with|without> <encoder args...>
enc() {
  local out="$W/$1" on="$2"; shift 2
  if [ "$on" = with ]; then "$FF" -y -v error -f yuv4mpegpipe "${TAGS[@]}" "${OPTS[@]}" -i - "$@" "${TAGS[@]}" "$out" < "$W/in.y4m"
  else "$FF" -y -v error -f yuv4mpegpipe "${TAGS[@]}" -i - "$@" "${TAGS[@]}" "$out" < "$W/in.y4m"; fi
}

if [ "$(uname)" = Darwin ]; then
  echo; echo "== VideoToolbox HEVC"
  for c in mkv mp4 mov; do for on in without with; do
    enc "vt_$on.$c" "$on" -c:v hevc_videotoolbox -q:v 60
    show "$W/vt_$on.$c"; echo "    decoded frames $(frames "$W/vt_$on.$c")  packets $(packets "$W/vt_$on.$c")"
  done; done
  echo "-- the video stream alone"
  "$FF" -y -v error -i "$W/vt_with.mkv" -c copy -f hevc "$W/vt_with.hevc"; show "$W/vt_with.hevc"
  echo "-- AVFoundation"
  swiftc -suppress-warnings "$HERE/avfoundation.swift" -o "$W/avf"
  (cd "$W" && ./avf vt_without.mp4 vt_with.mp4 vt_without.mov vt_with.mov)
fi

echo; echo "== x265: its own options, against ffmpeg's (a keyframe every 12 frames)"
enc x265_own.mkv without -c:v libx265 -g 12 -x265-params "log-level=error:master-display=$MD:max-cll=1000,400"
enc x265_input.mkv with -c:v libx265 -g 12 -x265-params log-level=error
for n in own input; do show "$W/x265_$n.mkv"
  "$FF" -y -v error -i "$W/x265_$n.mkv" -c copy -f hevc "$W/x265_$n.hevc"; show "$W/x265_$n.hevc"
  echo "    stream without SEI $("$FF" -v error -i "$W/x265_$n.mkv" -c copy -bsf:v filter_units=remove_types=39 -f hevc - | shasum | cut -c1-12)"
  echo "    light level SEI, header copy included: $("$FF" -hide_banner -i "$W/x265_$n.mkv" -c copy -bsf:v trace_headers -f null - 2>&1 | grep -c max_content_light_level)"; done
echo; echo "== SVT-AV1: its own options, against ffmpeg's"
enc av1_own.mkv without -c:v libsvtav1 -preset 8 -svtav1-params "mastering-display=$SVTMD:content-light=1000,400"
enc av1_input.mkv with -c:v libsvtav1 -preset 8
for n in own input; do show "$W/av1_$n.mkv"
  echo "    stream $("$FF" -v error -i "$W/av1_$n.mkv" -c copy -f obu - | shasum | cut -c1-12)"; done

echo; echo "== Other encoders, with the options"
enc x264.mp4 with -c:v libx264; show "$W/x264.mp4"
enc prores.mov with -c:v prores_ks -profile:v 3 -pix_fmt yuv422p10le; show "$W/prores.mov"
enc ffv1.mkv with -c:v ffv1; show "$W/ffv1.mkv"
enc ffv1.avi with -c:v ffv1; show "$W/ffv1.avi"

echo; echo "== Values ffmpeg refuses (each would fail the whole encode)"
for bad in "-mastering_display G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(1,10000)" "-content_light 70000,1"; do
  read -r opt val <<< "$bad"
  "$FF" -v error -f yuv4mpegpipe "$opt" "$val" -i "$W/in.y4m" -frames:v 1 -f null - >/dev/null 2>&1 && echo "accepted: $bad" || echo "refused: $bad"
done
