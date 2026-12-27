"""One line: a file's HDR10 side data on the stream (container) and on frame 0."""
import json, os, subprocess, sys

ffprobe, path = sys.argv[1:3]
j = json.loads(subprocess.run(
    [ffprobe, "-v", "error", "-select_streams", "v:0", "-read_intervals", "%+#12",
     "-show_streams", "-show_frames", "-of", "json", path],
    capture_output=True, text=True, check=True).stdout)


def num(v):
    n, _, d = str(v).partition("/")
    return f"{float(n) / float(d or 1):g}"


def hdr(entry):
    out = []
    for d in entry.get("side_data_list", []):
        if d["side_data_type"] == "Mastering display metadata":
            out.append(f"display red {num(d['red_x'])},{num(d['red_y'])} "
                       f"L {num(d['max_luminance'])}/{num(d['min_luminance'])}")
        elif d["side_data_type"] == "Content light level metadata":
            out.append(f"light {d['max_content']},{d['max_average']}")
    return "; ".join(sorted(out)) or "none"


s = j["streams"][0]
print(f"{os.path.basename(path)} ({s['codec_name']}): container [{hdr(s)}]  frame 0 [{hdr(j['frames'][0])}]")
