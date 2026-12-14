# Cnr4's luma step (Bilinear 96x66 -> 48x33 on the field-flagged luma of a
# moving 10-bit picture) over 200 frames, with a pseudo-random 16-bit clip
# requested beside each frame so the heap holds junk when zimg's output frame
# is allocated. Prints the largest value in the unwritten 33rd row: above 1023
# is not a 10-bit sample, and Cnr4 would look it up as (value >> 2) in its
# 256-entry table. Run: . ./env.sh; "$VSPIPE" -i luma_probe.vpy
import vapoursynth as vs
core = vs.core
L = 200
c = core.std.BlankClip(width=96, height=66, format=vs.YUV420P10, length=L)
c = core.akarin.Expr(c, ['X Y + N + 7 * 1023 %', 'X 3 * N + 511 %', 'Y 5 * N + 511 %'])
c = core.std.SetFieldBased(c, 2)
y = core.std.ShufflePlanes(c, 0, vs.GRAY).resize.Bilinear(48, 33)
j = core.std.BlankClip(width=48, height=33, format=vs.GRAY16, length=L)
j = core.akarin.Expr(j, 'X 977 * Y 131 * + N 7919 * + 65535 %')
y = core.std.ModifyFrame(y, [y, j], selector=lambda n, f: f[0])
y = core.std.PlaneStats(core.std.Crop(y, top=32))
big = 0; vals = []
for n in range(L):
    p = y.get_frame(n).props
    vals.append(p['PlaneStatsMax'])
print('last-row max over frames:', max(vals), 'frames with max>1023:', sum(v > 1023 for v in vals), 'distinct maxes:', len(set(vals)))
y.set_output()
