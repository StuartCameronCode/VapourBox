import vapoursynth as vs, functools, time
core=vs.core
for (w,h) in ((720,576),(1920,1080)):
  for fmt in (vs.YUV420P8, vs.YUV422P10):
    c=core.std.BlankClip(width=w,height=h,format=fmt,length=1500,keep=True)
    bits=c.format.bits_per_sample; peak=(1<<bits)-1; neutral=1<<(bits-1); s=.5
    st=core.std.PlaneStats(core.std.PlaneStats(c,plane=1,prop='_AwbU'),plane=2,prop='_AwbV')
    a=core.akarin.Expr(st,['',f'x {neutral} x._AwbUAverage {peak} * - {s} * +',f'x {neutral} x._AwbVAverage {peak} * - {s} * +'])
    su,sv=core.std.PlaneStats(c,plane=1),core.std.PlaneStats(c,plane=2)
    def ap(E,n,f):
        d=[(neutral-x.props['PlaneStatsAverage']*peak)*s+n*1e-5 for x in f]
        return E(c,['','x {:.6f} +'.format(d[0]),'x {:.6f} +'.format(d[1])])
    b=core.std.FrameEval(c,functools.partial(ap,core.std.Expr),prop_src=[su,sv])
    for k,v in (('akarin one expr',a),('std per frame',b)):
        t=time.perf_counter(); [None for _ in v.frames(close=True)]; print(w,h,c.format.name,k,round(1500/(time.perf_counter()-t)),'fps',flush=True)
