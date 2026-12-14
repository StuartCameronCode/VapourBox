// The Core ML model cache in `worker/templates/ai_runtime.py` (tasks #171,
// #173): which options a session is created with, where its cache goes (an
// entry per render size), the lock, rebuilding a broken cache, pruning, the
// size limit across models (and what it evicted), the free-space guard,
// whether an entry is ready, which face models ask for it, and when DDColor
// uses it. Runs the helper under the bundle's Python with
// onnxruntime replaced by a stub that records each InferenceSession and
// writes what ONNX Runtime would into the cache directory (an entry with
// model.txt), so it needs no add-on and runs on every platform. Core ML is
// only ever used on Apple Silicon; elsewhere (Windows has no fcntl) the cache
// must degrade to a plain session. The real compile and load are measured by
// integration_face_restore_test.dart (heavy, macOS arm64) and
// docs/reports/task-171-codeformer-apple-silicon.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vapourbox/services/coreml_cache_service.dart';

import 'support/worker_harness.dart';

const _script = r'''
import json, os, platform, shutil, sys, types
sys.path.insert(0, sys.argv[1])
work = sys.argv[2]
import ai_runtime

calls = []
fail = {"cached": 0, "always_cached": False}

class Session:
    def __init__(self, model, sess_options=None, providers=None):
        opts = {}
        for p in providers:
            if isinstance(p, tuple):
                opts[p[0]] = p[1]
        calls.append({"providers": [p[0] if isinstance(p, tuple) else p for p in providers], "options": opts})
        cache = opts.get("CoreMLExecutionProvider", {}).get("ModelCacheDirectory")
        if cache:
            if fail["always_cached"] or fail["cached"] > 0:
                fail["cached"] -= 1
                raise RuntimeError("A valid manifest does not exist")
            entry = os.path.join(cache, "1234")
            os.makedirs(entry, exist_ok=True)
            with open(os.path.join(entry, "model.txt"), "w") as f:
                f.write(model)
            with open(os.path.join(entry, "weights.bin"), "wb") as f:
                f.write(b"x" * int(os.environ.get("STUB_ENTRY_BYTES", "1000")))
        self._providers = [p[0] if isinstance(p, tuple) else p for p in providers]
    def get_providers(self):
        return self._providers
    def get_inputs(self):
        return []

stub = types.SimpleNamespace(
    get_available_providers=lambda: ["CoreMLExecutionProvider", "CPUExecutionProvider"],
    InferenceSession=Session,
    SessionOptions=lambda: types.SimpleNamespace(log_severity_level=0, add_free_dimension_override_by_name=lambda *a: None),
    ExecutionMode=types.SimpleNamespace(ORT_SEQUENTIAL=0),
)
ai_runtime._ort = stub
sys.platform = "darwin"
platform.machine = lambda: "arm64"
for k in ("VAPOURBOX_COREML_CACHE_DIR", "VAPOURBOX_COREML_CACHE_MAX_MB", "VAPOURBOX_AI_FORCE_CPU"):
    os.environ.pop(k, None)

def fresh():
    ai_runtime._sessions.clear()
    ai_runtime._coreml_cache_status.clear()
    calls.clear()

model = os.path.join(work, "addons", "face-codeformer", "face-codeformer-v0.1.0.onnx")
os.makedirs(os.path.dirname(model))
with open(model, "wb") as f:
    f.write(b"onnx")
root = os.path.join(work, "cache")
out = {"hasFcntl": True}
try:
    import fcntl
except ImportError:
    out["hasFcntl"] = False

def coreml_opts():
    return calls[-1]["options"].get("CoreMLExecutionProvider")

# Plain: exactly PROVIDER_OPTIONS.
fresh(); ai_runtime.session(model)
out["plain"] = coreml_opts()

# Units and an explicit cache directory: built, then loaded by a new process.
fresh(); r = ai_runtime.Runner(model, coreml_units="CPUAndGPU", coreml_cache=root)
out["first"] = {"options": coreml_opts(), "cache": r.coreml_cache, "note": r.coreml_cache_note(),
                "dir": ai_runtime.coreml_cache_dir(model, root, "CPUAndGPU"),
                "listing": sorted(os.listdir(root)) if os.path.isdir(root) else []}
fresh(); r = ai_runtime.Runner(model, coreml_units="CPUAndGPU", coreml_cache=root)
out["second"] = {"cache": r.coreml_cache, "note": r.coreml_cache_note()}

# coreml_cache=True follows the app's setting.
fresh(); ai_runtime.session(model, coreml_cache=True)
out["trueUnset"] = {"options": coreml_opts(), "status": ai_runtime.last_coreml_cache}
os.environ["VAPOURBOX_COREML_CACHE_DIR"] = root
fresh(); ai_runtime.session(model, coreml_units="CPUAndGPU", coreml_cache=True)
out["trueSet"] = {"options": coreml_opts(), "status": ai_runtime.last_coreml_cache}

# Forced to the CPU, or an Intel Mac: no Core ML, no cache, no directory.
other = os.path.join(work, "cache-cpu")
os.environ["VAPOURBOX_AI_FORCE_CPU"] = "1"
fresh(); r = ai_runtime.Runner(model, coreml_units="CPUAndGPU", coreml_cache=other)
out["forceCpu"] = {"providers": calls[-1]["providers"], "options": calls[-1]["options"], "cache": r.coreml_cache,
                   "made": os.path.exists(other)}
del os.environ["VAPOURBOX_AI_FORCE_CPU"]
platform.machine = lambda: "x86_64"
fresh(); r = ai_runtime.Runner(model, coreml_units="CPUAndGPU", coreml_cache=other)
out["intelMac"] = {"providers": calls[-1]["providers"], "cache": r.coreml_cache, "made": os.path.exists(other)}
platform.machine = lambda: "arm64"

# A cache that fails to load is deleted and built again; one that never
# works leaves a session made without it.
fail["cached"] = 1
fresh(); ai_runtime.session(model, coreml_units="CPUAndGPU", coreml_cache=root)
out["rebuilt"] = {"status": ai_runtime.last_coreml_cache, "sessions": len(calls)}
fail["always_cached"] = True
fresh(); ai_runtime.session(model, coreml_units="CPUAndGPU", coreml_cache=root)
out["unavailable"] = {"status": ai_runtime.last_coreml_cache, "options": coreml_opts(),
                      "provider": calls[-1]["providers"][0]}
fail["always_cached"] = False; fail["cached"] = 0

# Pruning: an older identity of the same model, and an entry compiled from
# another path inside this identity's directory.
shutil.rmtree(root, ignore_errors=True)  # never made without fcntl (Windows)
own = ai_runtime.coreml_cache_dir(model, root, "CPUAndGPU")
stale = os.path.join(root, "face-codeformer-v0.1.0-1-2-CPUAndGPU")
os.makedirs(stale); open(stale + ".lock", "w").close()
unrelated = os.path.join(root, "colorize-ddcolor-5-6-CPUAndGPU")
os.makedirs(unrelated)
moved = os.path.join(own, "999")
os.makedirs(moved)
with open(os.path.join(moved, "model.txt"), "w") as f:
    f.write("/elsewhere/face-codeformer-v0.1.0.onnx")
fresh(); ai_runtime.session(model, coreml_units="CPUAndGPU", coreml_cache=root)
out["prune"] = {"stale": os.path.exists(stale), "staleLock": os.path.exists(stale + ".lock"),
                "unrelated": os.path.exists(unrelated), "moved": os.path.exists(moved),
                "state": ai_runtime.last_coreml_cache["state"]}

# The size limit is shared: building a model evicts others, least recently
# used first; a model larger than the limit is not kept.
shutil.rmtree(root, ignore_errors=True); os.makedirs(root)
def other_entry(name, nbytes, mtime):
    d = os.path.join(root, name)
    os.makedirs(os.path.join(d, "1"))
    with open(os.path.join(d, "1", "w.bin"), "wb") as f:
        f.write(b"y" * nbytes)
    os.utime(d, (mtime, mtime))
    return d
old = other_entry("colorize-ddcolor-1-1-CPUAndGPU", 600 * 1024, 1000)
recent = other_entry("colorize-deoldify-1-1-CPUAndGPU", 600 * 1024, 2000)
os.environ["VAPOURBOX_COREML_CACHE_MAX_MB"] = "1"
os.environ["STUB_ENTRY_BYTES"] = str(300 * 1024)
fresh(); ai_runtime.session(model, coreml_units="CPUAndGPU", coreml_cache=root)
out["evict"] = {"old": os.path.exists(old), "recent": os.path.exists(recent), "own": os.path.exists(own),
                "state": ai_runtime.last_coreml_cache["state"]}
os.environ["STUB_ENTRY_BYTES"] = str(2 * 1024 * 1024)
shutil.rmtree(own, ignore_errors=True)
fresh(); r = ai_runtime.Runner(model, coreml_units="CPUAndGPU", coreml_cache=root)
out["tooLarge"] = {"state": r.coreml_cache["state"], "own": os.path.exists(own), "note": r.coreml_cache_note(),
                   "recent": os.path.exists(recent)}
del os.environ["VAPOURBOX_COREML_CACHE_MAX_MB"]
# What eviction removed is reported, and named in the log line.
shutil.rmtree(root, ignore_errors=True); os.makedirs(root)
old = other_entry("colorize-ddcolor-tiny-9-9-CPUAndGPU-512x512", 900 * 1024, 1000)
os.environ["VAPOURBOX_COREML_CACHE_MAX_MB"] = "1"
os.environ["STUB_ENTRY_BYTES"] = str(300 * 1024)
fresh(); r = ai_runtime.Runner(model, coreml_units="CPUAndGPU", coreml_cache=root)
out["evicted"] = {"status": r.coreml_cache, "note": r.coreml_cache_note(), "old": os.path.exists(old)}
del os.environ["VAPOURBOX_COREML_CACHE_MAX_MB"]
os.environ["STUB_ENTRY_BYTES"] = "1000"

# An entry per render size (task #173): dims in the name, without dims the
# name task #171 gave; another size of the same file stays, another identity
# of it goes.
shutil.rmtree(root, ignore_errors=True)
dd = os.path.join(work, "addons", "colorize-ddcolor", "colorize-ddcolor-tiny.onnx")
os.makedirs(os.path.dirname(dd))
with open(dd, "wb") as f:
    f.write(b"ddcolor")
d512 = ai_runtime.coreml_cache_dir(dd, root, "CPUAndGPU", {"height": 512, "width": 512})
d384 = ai_runtime.coreml_cache_dir(dd, root, "CPUAndGPU", {"height": 384, "width": 384})
os.makedirs(root)
stale_dd = os.path.join(root, "colorize-ddcolor-tiny-1-2-CPUAndGPU-512x512")
os.makedirs(stale_dd)
fresh(); ai_runtime.session(dd, dims={"height": 512, "width": 512}, coreml_units="CPUAndGPU", coreml_cache=root)
first = coreml_opts()
fresh(); ai_runtime.session(dd, dims={"height": 384, "width": 384}, coreml_units="CPUAndGPU", coreml_cache=root)
out["dims"] = {"d512": d512, "d384": d384, "first": first, "second": coreml_opts(),
               "plain": ai_runtime.coreml_cache_dir(dd, root, "CPUAndGPU"),
               "other": ai_runtime.coreml_dims_tag({"batch": 2}),
               "both": os.path.isdir(d512) and os.path.isdir(d384), "stale": os.path.exists(stale_dd),
               "label": ai_runtime.coreml_entry_label(os.path.basename(d512)),
               "labelPlain": ai_runtime.coreml_entry_label("face-codeformer-v0.1.0-4-5-CPUAndGPU")}

# Readiness: built and not locked; never while another process builds it,
# without the app's cache, or where Core ML is not used.
os.environ["VAPOURBOX_COREML_CACHE_DIR"] = root
dims = {"height": 512, "width": 512}
ready = {"built": ai_runtime.coreml_cache_ready(dd, "CPUAndGPU", dims),
         "otherSize": ai_runtime.coreml_cache_ready(dd, "CPUAndGPU", {"height": 640, "width": 640}),
         "otherUnits": ai_runtime.coreml_cache_ready(dd, None, dims)}
if out["hasFcntl"]:
    import fcntl
    with open(d512 + ".lock", "a") as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        ready["building"] = ai_runtime.coreml_cache_ready(dd, "CPUAndGPU", dims)
        fcntl.flock(held, fcntl.LOCK_UN)
os.environ["VAPOURBOX_AI_FORCE_CPU"] = "1"
ready["forceCpu"] = ai_runtime.coreml_cache_ready(dd, "CPUAndGPU", dims)
del os.environ["VAPOURBOX_AI_FORCE_CPU"]
os.environ["VAPOURBOX_COREML_CACHE_DIR"] = ""
ready["cacheOff"] = ai_runtime.coreml_cache_ready(dd, "CPUAndGPU", dims)
os.environ["VAPOURBOX_COREML_CACHE_DIR"] = root
out["ready"] = ready

# Too little free disk: no build, the session made without the cache; a
# built entry still loads.
real_free = ai_runtime._free_bytes
ai_runtime._free_bytes = lambda path: 1024 ** 3
fresh(); r = ai_runtime.Runner(dd, dims={"height": 256, "width": 256}, coreml_units="CPUAndGPU", coreml_cache=root)
out["noSpace"] = {"status": r.coreml_cache, "note": r.coreml_cache_note(), "options": coreml_opts(),
                  "made": os.path.isdir(ai_runtime.coreml_cache_dir(dd, root, "CPUAndGPU", {"height": 256, "width": 256}))}
fresh(); r = ai_runtime.Runner(dd, dims=dims, coreml_units="CPUAndGPU", coreml_cache=root)
out["noSpaceLoaded"] = r.coreml_cache["state"]
ai_runtime._free_bytes = real_free
os.environ.pop("VAPOURBOX_COREML_CACHE_DIR")

# face_restore asks for the cache for CodeFormer only. numpy is not in the
# bundle; the module only builds constants with it at import.
class Anything:
    def __getattr__(self, name): return self
    def __call__(self, *a, **k): return self
    def __getitem__(self, k): return self
    def __mul__(self, o): return self
    __rmul__ = __add__ = __radd__ = __sub__ = __rsub__ = __truediv__ = __rtruediv__ = __neg__ = __mul__
sys.modules.setdefault("numpy", Anything())
import face_restore
made = []
class Recorder:
    def __init__(self, model, **kw):
        made.append(kw)
ai_runtime.Runner = Recorder
for name in face_restore.MODELS:
    face_restore.restorer_runner(name, model)
out["faceRestore"] = dict(zip(face_restore.MODELS, [{k: v for k, v in kw.items() if k != "lock"} for kw in made]))

# Colourisation: DDColor asks for the cache on the CPU and GPU; a preview
# runs it on Core ML only when its entry is ready, an encode always.
import colorize
out["colorizeSettings"] = colorize.COREML_SETTINGS
cz = {}
for ready_now in (False, True):
    ai_runtime.coreml_cache_ready = lambda m, u, d, r=ready_now: r
    os.environ["VAPOURBOX_COREML_CACHE_DIR"] = root
    for preview in (False, True):
        made.clear()
        _, why = colorize.colorize_runner("ddcolor", dd, 512, preview=preview)
        cz["%s-%s" % ("ready" if ready_now else "cold", "preview" if preview else "encode")] = dict(made[-1], why=why)
made.clear()
colorize.colorize_runner("deoldify", dd, 336, preview=True)
cz["deoldify-preview"] = dict(made[-1])
out["colorize"] = cz
out["renderSquare"] = [colorize.render_square("ddcolor", 500), colorize.render_square("deoldify", 340)]
print(json.dumps(out))
''';

void main() {
  late Map<String, dynamic> out;
  late Directory work;

  setUpAll(() async {
    await WorkerHarness.ensureReady();
    work = await Directory.systemTemp.createTemp('vb_coreml_cache_');
    final script = File(p.join(work.path, 'probe.py'));
    await script.writeAsString(_script);
    final r = await Process.run(
      WorkerHarness.pythonPath,
      [script.path, p.join(WorkerHarness.repoRoot, 'worker', 'templates'), work.path],
      environment: WorkerHarness.workerEnv,
    );
    expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
    out = jsonDecode((r.stdout as String).trim().split('\n').last) as Map<String, dynamic>;
  });

  tearDownAll(() async {
    if (await work.exists()) await work.delete(recursive: true);
  });

  bool locks() => out['hasFcntl'] as bool;

  test('a session that asks for nothing keeps PROVIDER_OPTIONS exactly', () {
    expect(out['plain'], {'ModelFormat': 'MLProgram', 'MLComputeUnits': 'ALL'});
  });

  test('units and a cache directory named for the file: built, then loaded', () {
    final first = out['first'] as Map<String, dynamic>;
    final dir = first['dir'] as String;
    expect(p.basename(dir), matches(RegExp(r'^face-codeformer-v0\.1\.0-4-\d+-CPUAndGPU$')));
    if (!locks()) {
      // Windows: no lock, so no cache; the session is made as before.
      expect(first['cache']['state'], 'unavailable');
      expect(first['options']['ModelCacheDirectory'], isNull);
      return;
    }
    expect(first['options'], {
      'ModelFormat': 'MLProgram',
      'MLComputeUnits': 'CPUAndGPU',
      'ModelCacheDirectory': dir,
    });
    expect(first['cache']['state'], 'built');
    expect(first['note'], contains('cached for next time'));
    expect(first['listing'], [p.basename(dir), '${p.basename(dir)}.lock']);
    expect(out['second']['cache']['state'], 'loaded');
    expect(out['second']['note'], contains('loaded from its cache'));
    // A load reports the entry's size too (the app learns sizes from either,
    // task #173), but evicts nothing.
    expect(out['second']['cache']['bytes'], first['cache']['bytes']);
    expect(first['cache']['bytes'], greaterThan(0));
    expect((out['second']['cache'] as Map).containsKey('evicted'), isFalse);
  });

  test('coreml_cache=True is the app\'s setting: nothing without VAPOURBOX_COREML_CACHE_DIR', () {
    expect(out['trueUnset']['options'], {'ModelFormat': 'MLProgram', 'MLComputeUnits': 'ALL'});
    expect(out['trueUnset']['status'], isNull);
    if (!locks()) return;
    expect(out['trueSet']['options']['ModelCacheDirectory'],
        startsWith(p.join(work.path, 'cache')));
  });

  test('no cache and no directory where Core ML is not used', () {
    expect(out['forceCpu']['providers'], ['CPUExecutionProvider']);
    expect(out['forceCpu']['options'], isEmpty);
    expect(out['forceCpu']['cache'], isNull);
    expect(out['forceCpu']['made'], isFalse);
    expect(out['intelMac']['providers'], ['CPUExecutionProvider']);
    expect(out['intelMac']['cache'], isNull);
    expect(out['intelMac']['made'], isFalse);
  });

  test('a broken cache is rebuilt; one that never loads leaves a session without it', () {
    if (!locks()) return;
    expect(out['rebuilt']['status']['state'], 'rebuilt');
    expect(out['rebuilt']['sessions'], 2);
    expect(out['unavailable']['status']['state'], 'unavailable');
    expect(out['unavailable']['options']['ModelCacheDirectory'], isNull);
    expect(out['unavailable']['options']['MLComputeUnits'], 'CPUAndGPU');
    expect(out['unavailable']['provider'], 'CoreMLExecutionProvider');
  });

  test('an older install\'s entry and one compiled from another path are removed; others stay', () {
    if (!locks()) return;
    expect(out['prune'], {
      'stale': false,
      'staleLock': false,
      'unrelated': true,
      'moved': false,
      'state': 'built',
    });
  });

  test('the size limit is shared: the least recently used model goes first', () {
    if (!locks()) return;
    expect(out['evict'], {'old': false, 'recent': true, 'own': true, 'state': 'built'});
    expect(out['tooLarge']['state'], 'too-large');
    expect(out['tooLarge']['own'], isFalse);
    expect(out['tooLarge']['note'], contains('size limit'));
  });

  test('what eviction removed is reported and named in the log line', () {
    if (!locks()) return;
    final e = out['evicted'] as Map<String, dynamic>;
    expect(e['old'], isFalse);
    expect(e['status']['state'], 'built');
    expect(e['status']['bytes'], greaterThan(0));
    expect((e['status']['evicted'] as List).single['name'], 'colorize-ddcolor-tiny-9-9-CPUAndGPU-512x512');
    expect(e['note'], contains('removed colorize-ddcolor-tiny at 512x512'));
  });

  test('an entry per render size: other sizes stay, an older identity goes', () {
    final d = out['dims'] as Map<String, dynamic>;
    expect(p.basename(d['d512'] as String), matches(RegExp(r'^colorize-ddcolor-tiny-7-\d+-CPUAndGPU-512x512$')));
    expect(p.basename(d['d384'] as String), endsWith('-CPUAndGPU-384x384'));
    // Without dims, task #171's name (CodeFormer's entries stay valid).
    expect(p.basename(d['plain'] as String), matches(RegExp(r'^colorize-ddcolor-tiny-7-\d+-CPUAndGPU$')));
    expect(d['other'], '-batch2');
    expect(d['label'], 'colorize-ddcolor-tiny at 512x512');
    expect(d['labelPlain'], 'face-codeformer-v0.1.0');
    if (!locks()) return;
    expect(d['first']['ModelCacheDirectory'], d['d512']);
    expect(d['second']['ModelCacheDirectory'], d['d384']);
    expect(d['both'], isTrue);
    expect(d['stale'], isFalse);
  });

  test('an entry is ready only when built, for its size and units, and not being built', () {
    final r = out['ready'] as Map<String, dynamic>;
    expect(r['otherSize'], isFalse);
    expect(r['otherUnits'], isFalse);
    expect(r['forceCpu'], isFalse);
    expect(r['cacheOff'], isFalse);
    if (!locks()) {
      expect(r['built'], isFalse);
      return;
    }
    expect(r['built'], isTrue);
    expect(r['building'], isFalse);
  });

  test('too little free disk: nothing is built, a built entry still loads', () {
    if (!locks()) return;
    final n = out['noSpace'] as Map<String, dynamic>;
    expect(n['status']['state'], 'no-space');
    expect(n['note'], contains('only 1.0 GB free'));
    expect(n['options']['ModelCacheDirectory'], isNull);
    expect(n['options']['MLComputeUnits'], 'CPUAndGPU');
    expect(n['made'], isFalse);
    expect(out['noSpaceLoaded'], 'loaded');
  });

  test('DDColor: an encode uses the cache; a preview uses Core ML only from a ready entry', () {
    final c = out['colorize'] as Map<String, dynamic>;
    const dims = {'height': 512, 'width': 512};
    for (final k in ['cold-encode', 'ready-encode', 'ready-preview']) {
      expect(c[k], {'force_cpu': false, 'dims': dims, 'coreml_units': 'CPUAndGPU', 'coreml_cache': true, 'why': null},
          reason: k);
    }
    expect(c['cold-preview']['force_cpu'], isTrue);
    expect(c['cold-preview']['why'], contains('not in the Core ML model cache yet'));
    expect(c['deoldify-preview'],
        {'force_cpu': false, 'dims': {'height': 336, 'width': 336}, 'coreml_units': null, 'coreml_cache': null});
    expect(out['renderSquare'], [480, 336]);
  });

  test('face restoration caches CodeFormer only, on the CPU and GPU', () {
    expect(out['faceRestore'], {
      'restoreformer': {'coreml_units': null, 'coreml_cache': null},
      'gfpgan': {'coreml_units': null, 'coreml_cache': null},
      'codeformer': {'coreml_units': 'CPUAndGPU', 'coreml_cache': true},
    });
  });

  test('the app builds in advance exactly the add-ons whose model the passes cache', () {
    final faces = (out['faceRestore'] as Map<String, dynamic>)
        .entries
        .where((e) => (e.value as Map)['coreml_cache'] == true)
        .map((e) => 'face-${e.key}');
    final colour = (out['colorizeSettings'] as Map<String, dynamic>)
        .entries
        .where((e) => (e.value as Map)['coreml_cache'] == true)
        .map((e) => 'colorize-${e.key}');
    // The modules' model names are the Dart enums' values, lower-cased.
    expect({...faces, ...colour}, coreMlCachedAddonIds);
    expect(colour.toSet(), coreMlPerRenderSizeAddonIds);
  });
}
