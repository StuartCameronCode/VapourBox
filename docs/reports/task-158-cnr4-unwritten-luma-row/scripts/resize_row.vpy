# zimg on its own: the 33rd row of Bilinear 96x66 -> 48x33 on a field-flagged
# GRAY10 plane (Cnr4's luma step). A source of 512 everywhere: anything else in
# row 32 was never written. Run: . ./env.sh; MallocPreScribble=1 "$VSPIPE" -i resize_row.vpy
import vapoursynth as vs
core = vs.core
# Cnr4's own luma step: GRAY plane of a 96x66 field-flagged clip, Bilinear to 48x33.
c = core.std.BlankClip(width=96, height=66, format=vs.GRAY10, color=[512], length=8)
c = core.std.SetFieldBased(c, 2)
r = core.resize.Bilinear(c, 48, 33)
for n in range(4):
    f = r.get_frame(n)
    a = f[0]
    last = [a[32, x] for x in range(48)]
    prev = [a[31, x] for x in range(48)]
    print(n, 'row31 max', max(prev), 'row32 min/max', min(last), max(last))
r.set_output()
