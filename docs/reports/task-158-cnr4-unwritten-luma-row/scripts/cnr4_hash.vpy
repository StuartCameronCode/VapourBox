import vapoursynth as vs, hashlib, sys
# Run by hashes.sh. -a fb=0|2 (field flag), -a h=66|68, -a pad=1 -a tpl=<templates dir>,
# -a flt=Cnr4|CCD. Prints HASH <first 16 hex digits of the output's sha256>.
core = vs.core
fb = int(globals().get('fb', '2'))
h = int(globals().get('h', '66'))
pad = globals().get('pad', '0') == '1'
flt = globals().get('flt', 'Cnr4')
F = (lambda x: core.zsmooth.CCD(x, scale=1.0)) if flt == 'CCD' else (lambda x: core.zsmooth.Cnr4(x))
L = 30
c = core.std.BlankClip(width=96, height=h, format=vs.YUV420P10, length=L)
c = core.akarin.Expr(c, ['X Y + N + 7 * 1023 %', 'X 3 * N + 511 %', 'Y 5 * N + 511 %'])
c = core.std.SetFieldBased(c, fb)
c = core.misc.SCDetect(c)
if pad:
    sys.path.insert(0, globals()['tpl'])
    import plugin_formats as _pf
    _pf.core = core
    c = _pf.pad_around(c, F, height_step=_pf.CHROMA, field_based_only=True)
else:
    c = F(c)
m = hashlib.sha256()
for n in range(L):
    f = c.get_frame(n)
    for p in range(3):
        m.update(bytes(f[p]))
print('HASH', m.hexdigest()[:16])
c.set_output()
