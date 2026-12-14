"""
ONNX Runtime for VapourSynth scripts, from the ai-runtime add-on.

The ai-runtime add-on (app/assets/addons/ai-runtime.json) unpacks ONNX Runtime
and NumPy wheels into <addons>/ai-runtime/site-packages/. Passes that run a
model the VSNCNN plugin can't (per-crop inference, models with more than one
input, anything needing NumPy around the network) use them through this
module, which ships beside pipe_source.py in the templates directory.

    import ai_runtime
    ai_runtime.setup(r"<addons>/ai-runtime")          # the {{#AI_RUNTIME}} block
    sess = ai_runtime.session(r"<addons>/my-model/model.onnx")
    clip = ai_runtime.map_frames(clip, lambda x: sess.run(None, {"input": x})[0],
                                 width=clip.width * 2, height=clip.height * 2)

setup() puts the add-on's packages on sys.path itself rather than relying on
PYTHONPATH, because Windows' embeddable Python ignores PYTHONPATH (its ._pth
file fixes sys.path), and registers onnxruntime's DLL directory there.

Execution providers are chosen in this order, from those the installed wheel
offers: TensorRT, CUDA (neither is in today's wheels; a future NVIDIA add-on
can add them by passing its own directory to setup() first), DirectML
(Windows), Core ML (macOS on Apple Silicon), then the CPU.
VAPOURBOX_AI_FORCE_CPU=1, or force_cpu=True, uses the CPU only. A session
that fails to create on a GPU provider is retried on the CPU, and the reason
is kept in last_fallback.

Intel Macs never use Core ML (task #94): there Core ML runs on the GPU
through Metal Performance Shaders, which compiles its kernels at the first
prediction and, when a compile fails, aborts the whole process (SIGABRT in
MPSLibrary, "Compilation failed"). No Python exception is raised, so neither
fallback above can catch it. cpu_reason() says why, for the probe and the
passes' logs. VAPOURBOX_AI_COREML_ON_INTEL=1 offers Core ML there again; it is
a switch for measuring, not for users.

A pass can ask for a Core ML model cache (task #171): session(...,
coreml_cache=True) stores the model Core ML compiles on disk, so the next
process loads it instead of compiling again (CodeFormer: 40-45 s a process
on an M1, 0.6 s from the cache with coreml_units="CPUAndGPU"; with "ALL" a
cached load still re-specialises for the Neural Engine, 13-15 s). ONNX
Runtime keys its cache by the model's path, not its contents, and two
processes compiling into one empty cache at once break it, so the cache sits
in a directory named for the file's size and modification time, the compute
units and any `dims` (a session per render size compiles a model of its own,
and ONNX Runtime's key ignores the overrides: task #173), created under an
exclusive file lock; a cache that fails to load is deleted and rebuilt, and
without one the session is made as before. Ignored wherever Core ML is not
used. The cache is the app's setting (Settings -> Add-ons):
VAPOURBOX_COREML_CACHE_DIR names its directory (unset or empty: no cache)
and VAPOURBOX_COREML_CACHE_MAX_MB caps its size across every model, the
least recently used entry going first (the session's status names what went:
`evicted`). Nothing is built with less than COREML_CACHE_MIN_FREE_BYTES free
on the cache's disk (`no-space`). coreml_cache_ready() says whether an entry
can be loaded now, for a pass that uses Core ML only from a ready cache
(DDColor's previews).

`vapourbox-worker --probe-ai-runtime` calls self_test() through vspipe.
"""

import base64
import os
import platform
import re
import shutil
import sys
import threading
import time

ADDON_ID = "ai-runtime"
FORCE_CPU_ENV = "VAPOURBOX_AI_FORCE_CPU"
COREML_ON_INTEL_ENV = "VAPOURBOX_AI_COREML_ON_INTEL"
COREML_CACHE_DIR_ENV = "VAPOURBOX_COREML_CACHE_DIR"
COREML_CACHE_MAX_MB_ENV = "VAPOURBOX_COREML_CACHE_MAX_MB"
# The least free space on the cache's disk for a model to be compiled into
# the cache: the largest entry measured (CodeFormer's or one DDColor render
# size's, ~0.9 GB, tasks #171 / #173) and a 2 GB margin, so a compile never
# fills the disk. Below it the session is made without the cache.
COREML_CACHE_MIN_FREE_BYTES = 3 * 1024 ** 3

# What cpu_reason() says on an Intel Mac.
INTEL_MAC_CPU_REASON = (
    "Core ML is not used on Intel Macs: Metal Performance Shaders can abort the "
    "process while compiling a model's kernels (task #94)"
)

COREML_PROVIDER = "CoreMLExecutionProvider"

# Most-preferred first. Only those the installed onnxruntime reports as
# available are used; the CPU is always last.
GPU_PROVIDERS = [
    "TensorrtExecutionProvider",
    "CUDAExecutionProvider",
    "DmlExecutionProvider",
    "CoreMLExecutionProvider",
]
CPU_PROVIDER = "CPUExecutionProvider"

# Options per provider. Core ML's MLProgram format supports more operators
# than the older NeuralNetwork format and runs on the GPU and Neural Engine.
PROVIDER_OPTIONS = {
    "CoreMLExecutionProvider": {"ModelFormat": "MLProgram", "MLComputeUnits": "ALL"},
}

# y = x * 2 + 1 over a float32 (1, 3, h, w) tensor, IR 8 / opset 13. Built by
# Scripts/models/make_ai_runtime_selftest.py; the same bytes are committed as
# Tests/TestResources/ai_runtime_selftest.onnx (a test asserts they agree).
_SELFTEST_MODEL_B64 = (
    "CAgSCXZhcG91cmJveDqWAQoRCgF4CgN0d28SAngyIgNNdWwKEQoCeDIKA29uZRIBeSIDQWRkEhJ2YXBvdXJib3hfc2VsZnRlc3Qq"
    "DRABIgQAAABAQgN0d28qDRABIgQAAIA/QgNvbmVaHQoBeBIYChYIARISCgIIAQoCCAMKAxIBaAoDEgF3Yh0KAXkSGAoWCAESEgoC"
    "CAEKAggDCgMSAWgKAxIBd0IECgAQDQ=="
)

_lock = threading.Lock()
_sessions = {}
_dll_dirs = []
_ort = None

# Why the last session() call fell back to the CPU, or None.
last_fallback = None

# What the last session() call did with its Core ML model cache, or None when
# it asked for none (or Core ML was not used): {"state": "built" | "loaded" |
# "rebuilt" | "unavailable", "seconds": session creation time, "error": why a
# cached load failed or the cache could not be used}.
last_coreml_cache = None
_coreml_cache_status = {}


def setup(*addon_dirs):
    """Make the add-on's packages importable. Pass the ai-runtime add-on's
    directory (and, first, any add-on that should take precedence). Safe to
    call more than once."""
    for addon_dir in reversed(addon_dirs):
        site = os.path.join(addon_dir, "site-packages")
        if not os.path.isdir(site):
            raise RuntimeError(
                "The AI runtime add-on is not installed (no %s). Install it in "
                "Settings -> Add-ons." % site
            )
        if site not in sys.path:
            sys.path.insert(0, site)
        capi = os.path.join(site, "onnxruntime", "capi")
        if os.name == "nt" and os.path.isdir(capi) and hasattr(os, "add_dll_directory"):
            # onnxruntime_pybind11_state.pyd links onnxruntime.dll and
            # DirectML.dll beside it. Keep the handle: closing it removes the
            # directory from the search path again.
            _dll_dirs.append(os.add_dll_directory(capi))


def ort():
    """The onnxruntime module (after setup())."""
    global _ort
    if _ort is None:
        import onnxruntime  # noqa: deferred until setup() has run

        _ort = onnxruntime
    return _ort


def _env_flag(name):
    return os.environ.get(name, "").strip().lower() in ("1", "true", "yes")


def force_cpu_requested():
    return _env_flag(FORCE_CPU_ENV)


def is_intel_mac():
    """macOS in an x86_64 process: an Intel Mac, or the x64 bundle under
    Rosetta (where the CPU provider is fine too)."""
    return sys.platform == "darwin" and platform.machine() == "x86_64"


def coreml_supported():
    """Whether Core ML may be offered here (see the module docstring)."""
    return not is_intel_mac() or _env_flag(COREML_ON_INTEL_ENV)


def cpu_reason():
    """Why this machine leaves Core ML out, or None."""
    return None if coreml_supported() else INTEL_MAC_CPU_REASON


def available_providers():
    return list(ort().get_available_providers())


def preferred_providers(force_cpu=False):
    """The providers a session should try, most preferred first."""
    if force_cpu or force_cpu_requested():
        return [CPU_PROVIDER]
    available = set(available_providers())
    if not coreml_supported():
        available.discard("CoreMLExecutionProvider")
    return [p for p in GPU_PROVIDERS if p in available] + [CPU_PROVIDER]


def _session_options(providers, dims=None):
    rt = ort()
    opts = rt.SessionOptions()
    opts.log_severity_level = 3  # errors only: Core ML warns per unsupported node
    if "DmlExecutionProvider" in providers:
        # DirectML requires both (onnxruntime's DirectML documentation).
        opts.enable_mem_pattern = False
        opts.execution_mode = rt.ExecutionMode.ORT_SEQUENTIAL
    for name, value in sorted((dims or {}).items()):
        opts.add_free_dimension_override_by_name(name, int(value))
    return opts


def _with_options(providers, coreml=None):
    """Each provider with its options: PROVIDER_OPTIONS, and `coreml`'s on
    top for Core ML."""
    out = []
    for p in providers:
        opts = dict(PROVIDER_OPTIONS.get(p, {}))
        if p == COREML_PROVIDER and coreml:
            opts.update(coreml)
        out.append((p, opts) if opts else p)
    return out


def _create(model, providers, dims=None, coreml=None, strict=False):
    """An InferenceSession with PROVIDER_OPTIONS and `coreml`'s overrides.
    Unless `strict`, a failure is retried with the providers' defaults (an
    older runtime that doesn't know an option). A session with a Core ML
    model cache is always strict: a cache that fails to load must be seen,
    not turn into a session without it (task #171)."""
    rt = ort()
    with_options = _with_options(providers, coreml)
    try:
        return rt.InferenceSession(model, sess_options=_session_options(providers, dims), providers=with_options)
    except Exception:
        if strict or with_options == providers:
            raise
        # An older runtime that doesn't know an option: the provider's defaults.
        return rt.InferenceSession(model, sess_options=_session_options(providers, dims), providers=providers)


def coreml_cache_root():
    """The Core ML model cache's directory (the app's setting), or None when
    the cache is off."""
    root = os.environ.get(COREML_CACHE_DIR_ENV, "").strip()
    return root or None


def coreml_cache_limit():
    """The cache's size limit in bytes across every model, or None for none."""
    try:
        mb = int(os.environ.get(COREML_CACHE_MAX_MB_ENV, "").strip())
    except ValueError:
        return None
    return mb * 1024 * 1024 if mb > 0 else None


def _tree_size(path):
    total = 0
    for dirpath, _dirs, files in os.walk(path):
        for f in files:
            try:
                total += os.lstat(os.path.join(dirpath, f)).st_size
            except OSError:
                pass
    return total


def _evict_coreml_cache(cache, limit):
    """Keep the cache under `limit` bytes: delete other entries, least
    recently used first (an entry's directory is touched whenever it is
    loaded), skipping any another process holds. Returns (fits, evicted):
    fits is False when `cache` alone is over the limit (the caller deletes
    it); evicted lists each deleted entry as {"name", "bytes"}."""
    evicted = []
    if limit is None:
        return True, evicted
    root = os.path.dirname(cache)
    entries = []
    for name in os.listdir(root):
        path = os.path.join(root, name)
        try:
            if os.path.isdir(path):
                entries.append((os.path.getmtime(path), path, _tree_size(path)))
        except OSError:
            continue  # removed meanwhile (another process evicting or clearing)
    own = sum(size for _, path, size in entries if path == cache)
    if own > limit:
        return False, evicted
    total = sum(size for _, _, size in entries)
    import fcntl

    for _, path, size in sorted(entries):
        if total <= limit:
            break
        if path == cache:
            continue
        try:
            with open(path + ".lock", "a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                shutil.rmtree(path, ignore_errors=True)
            os.remove(path + ".lock")
        except OSError:
            continue  # in use by another process: leave it
        total -= size
        evicted.append({"name": os.path.basename(path), "bytes": size})
    return True, evicted


def coreml_dims_tag(dims):
    """The part of an entry's name that says which `dims` it was compiled
    for: "" for none (so an entry without dims keeps task #171's name),
    "-512x512" for {"height": 512, "width": 512}, otherwise
    "-<name><value>" per dimension in name order."""
    if not dims:
        return ""
    if sorted(dims) == ["height", "width"]:
        return "-%dx%d" % (int(dims["height"]), int(dims["width"]))
    return "".join("-%s%d" % (re.sub(r"[^A-Za-z]", "", n), int(dims[n])) for n in sorted(dims))


def coreml_cache_dir(model, cache_root, units, dims=None):
    """The directory a model's compiled Core ML model is cached in: named for
    the file's stem, size and modification time, the compute units and the
    `dims` the session fixes (coreml_dims_tag), since ONNX Runtime keys its
    cache by path only: a replaced file, or the same file at another render
    size, would otherwise load the wrong compiled model (task #173)."""
    st = os.stat(model)
    stem = os.path.splitext(os.path.basename(model))[0]
    return os.path.join(cache_root, "%s-%d-%d-%s%s" % (stem, st.st_size, st.st_mtime_ns, units,
                                                        coreml_dims_tag(dims)))


def _entry_pattern(stem):
    """An entry (or its lock) of the model file `stem`: groups size, mtime."""
    return re.compile(re.escape(stem) + r"-(\d+)-(\d+)-[A-Za-z]+(?:-[A-Za-z]*\d+(?:x\d+)?)*(?:\.lock)?$")


def coreml_entry_label(name):
    """A cache entry's directory name as a person reads it: the model file's
    stem, and the render size when it has one ("colorize-ddcolor-tiny at
    512x512")."""
    m = re.match(r"^(.*?)-\d+-\d+-[A-Za-z]+((?:-[A-Za-z]*\d+(?:x\d+)?)*)$", name)
    if not m:
        return name
    return m.group(1) + (" at " + m.group(2)[1:].replace("-", " ") if m.group(2) else "")


def _prune_coreml_cache(cache, model):
    """Remove what `cache` replaces: the same model's directories for another
    file identity (an older install), and entries inside it compiled from
    another path (ONNX Runtime writes the path to each entry's model.txt).
    The same file's entries for other compute units or dims stay (the size
    limit bounds them)."""
    root, name = os.path.split(cache)
    stem = os.path.splitext(os.path.basename(model))[0]
    pattern = _entry_pattern(stem)
    own = pattern.match(name)
    for other in os.listdir(root):
        m = pattern.match(other)
        if other in (name, name + ".lock") or not m:
            continue
        if own and m.groups() == own.groups():
            continue  # the same file, other units or dims
        path = os.path.join(root, other)
        if os.path.isdir(path):
            shutil.rmtree(path, ignore_errors=True)
        else:
            try:
                os.remove(path)
            except OSError:
                pass
    if not os.path.isdir(cache):
        return
    for entry in os.listdir(cache):
        path = os.path.join(cache, entry)
        try:
            with open(os.path.join(path, "model.txt")) as f:
                if f.read().strip() == model:
                    continue
        except OSError:
            pass
        shutil.rmtree(path, ignore_errors=True)


def _coreml_cache_warm(cache):
    """Whether `cache` holds a compiled model (ONNX Runtime writes model.txt
    into each entry)."""
    if not os.path.isdir(cache):
        return False
    return any(os.path.isfile(os.path.join(cache, e, "model.txt")) for e in os.listdir(cache))


def _create_cached(model, providers, dims, coreml, cache):
    """_create() with Core ML's model cache in `cache`, under an exclusive
    lock on `cache`.lock: a second process waits for the first one's compile
    and then loads it (two compiling into one empty cache broke it, task
    #171). A cache that fails to load is deleted and built again; if that
    fails too, or no lock can be had, or the disk has less than
    COREML_CACHE_MIN_FREE_BYTES free for a build, the session is made
    without a cache. Returns (session, status): {"state", "seconds",
    "error", "bytes" (the entry's size, after a build or a load: the app
    learns sizes from either) and after a build "evicted" (what the size limit
    removed to make room)}."""
    t0 = time.perf_counter()
    try:
        import fcntl

        os.makedirs(os.path.dirname(cache), exist_ok=True)
        lock = open(cache + ".lock", "a")
    except (ImportError, OSError) as e:
        sess = _create(model, providers, dims, coreml)
        return sess, {"state": "unavailable", "seconds": time.perf_counter() - t0, "error": str(e)}
    with lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            try:
                _prune_coreml_cache(cache, model)
                warm = _coreml_cache_warm(cache)
            except OSError:
                warm = False  # housekeeping only: never let it fail the session
            cached = dict(coreml or {}, ModelCacheDirectory=cache)
            free = None if warm else _free_bytes(os.path.dirname(cache))
            if free is not None and free < COREML_CACHE_MIN_FREE_BYTES:
                sess = _create(model, providers, dims, coreml)
                return sess, {"state": "no-space", "seconds": time.perf_counter() - t0,
                              "error": "only %.1f GB free on the disk" % (free / 1024 ** 3), "free": free}
            try:
                sess = _create(model, providers, dims, cached, strict=True)
                state, error = ("loaded" if warm else "built"), None
                if warm:
                    try:
                        os.utime(cache)  # most recently used, for eviction
                    except OSError:
                        pass
            except Exception as e:
                error = str(e)
                shutil.rmtree(cache, ignore_errors=True)
                try:
                    sess = _create(model, providers, dims, cached, strict=True)
                    state = "rebuilt"
                except Exception:
                    shutil.rmtree(cache, ignore_errors=True)
                    sess = _create(model, providers, dims, coreml)
                    state = "unavailable"
            fits, evicted, size = True, None, None
            if state == "loaded":
                try:
                    size = _tree_size(cache)
                except OSError:
                    pass
            if state in ("built", "rebuilt"):
                evicted = []
                try:
                    size = _tree_size(cache)
                    fits, evicted = _evict_coreml_cache(cache, coreml_cache_limit())
                except OSError:
                    pass  # eviction is housekeeping; the next build tries again
            if not fits:
                # The session is made; only the stored copy goes.
                shutil.rmtree(cache, ignore_errors=True)
                state, error = "too-large", "larger than the cache's size limit"
        finally:
            fcntl.flock(lock, fcntl.LOCK_UN)
    status = {"state": state, "seconds": time.perf_counter() - t0, "error": error}
    if size is not None:
        status["bytes"] = size
    if evicted is not None:
        status["evicted"] = evicted
    return sess, status


def _free_bytes(path):
    """Free space on the disk holding `path`, or None when it can't be read."""
    try:
        return shutil.disk_usage(path).free
    except OSError:
        return None


def coreml_cache_ready(model, coreml_units=None, dims=None):
    """Whether a session for `model` (a path) with these Core ML compute units
    and `dims` would load its compiled model from the app's cache now: Core
    ML is used here, the cache is on, the entry holds a compiled model, and
    no process is building it (its lock can be shared). Never builds or
    waits. A pass whose compile is too long for a short run (DDColor's
    previews, task #173) uses Core ML only when this is True."""
    root = coreml_cache_root()
    if not root or not isinstance(model, str) or COREML_PROVIDER not in preferred_providers():
        return False
    try:
        import fcntl

        units = coreml_units or PROVIDER_OPTIONS[COREML_PROVIDER]["MLComputeUnits"]
        cache = coreml_cache_dir(model, root, units, dims)
        if not _coreml_cache_warm(cache):
            return False
        with open(cache + ".lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
            ready = _coreml_cache_warm(cache)
            fcntl.flock(lock, fcntl.LOCK_UN)
        return ready
    except (ImportError, OSError):
        return False


def session(model, force_cpu=False, providers=None, dims=None, coreml_units=None, coreml_cache=None):
    """An InferenceSession for `model` (a path, or the model's bytes), on the
    preferred providers unless `providers` is given. Cached per model,
    provider list and `dims`, so a pass calling this from a frame callback
    creates it once. Falls back to the CPU if a GPU provider can't create it.

    `dims` ({"height": 512, "width": 512}) fixes a model's named dynamic
    dimensions for this session (ONNX Runtime's free-dimension overrides):
    one exported file serves several input sizes, and each session still has
    the static shapes Core ML needs to take the whole graph.

    `coreml_units` sets Core ML's MLComputeUnits for this session and
    `coreml_cache` caches its compiled model (see the module docstring): True
    for the app's cache (coreml_cache_root(); nothing when that is off), or a
    directory. Both apply only where Core ML is among the providers, and the
    cache only to a model given as a path. last_coreml_cache says what the
    cache did."""
    global last_fallback, last_coreml_cache
    chosen = list(providers) if providers else preferred_providers(force_cpu)
    coreml, cache = None, None
    if COREML_PROVIDER in chosen:
        if coreml_units:
            coreml = {"MLComputeUnits": coreml_units}
        if coreml_cache is True:
            coreml_cache = coreml_cache_root()
        if coreml_cache and isinstance(model, str):
            units = (coreml or PROVIDER_OPTIONS[COREML_PROVIDER])["MLComputeUnits"]
            cache = coreml_cache_dir(model, coreml_cache, units, dims)
    key = (model if isinstance(model, str) else hash(bytes(model)), tuple(chosen),
           tuple(sorted((dims or {}).items())), tuple(sorted((coreml or {}).items())), cache)
    with _lock:
        cached = _sessions.get(key)
        if cached is not None:
            last_coreml_cache = _coreml_cache_status.get(key)
            return cached
        last_coreml_cache = None
        try:
            if cache:
                sess, status = _create_cached(model, chosen, dims, coreml, cache)
                _coreml_cache_status[key] = last_coreml_cache = status
            else:
                sess = _create(model, chosen, dims, coreml)
            last_fallback = None
        except Exception as e:
            if chosen == [CPU_PROVIDER]:
                raise
            last_fallback = "%s: %s" % (chosen[0], e)
            sess = _create(model, [CPU_PROVIDER], dims)
        _sessions[key] = sess
        return sess


def session_provider(sess):
    """The provider a session prefers (its first registered one)."""
    return sess.get_providers()[0]


def frame_to_nchw(frame):
    """A planar RGBS VideoFrame as a float32 (1, 3, height, width) array."""
    import numpy as np

    return np.stack([np.asarray(frame[p]) for p in range(3)])[None].astype(np.float32, copy=False)


def nchw_to_frame(array, frame):
    """Write a (1, 3, height, width) array into a writable copy of `frame`
    (planar RGBS, of the array's size) and return the copy."""
    import numpy as np

    out = frame.copy()
    data = np.asarray(array, dtype=np.float32)
    if data.ndim == 4:
        data = data[0]
    for p in range(3):
        np.copyto(np.asarray(out[p]), data[p])
    return out


def map_frames(clip, fn, width=None, height=None):
    """Apply `fn` (a float32 (1, 3, h, w) array -> a (1, 3, height, width)
    array) to every frame of a planar RGBS clip. The output is `width` x
    `height` (default: the input's) and keeps each source frame's properties."""
    import vapoursynth as vs

    core = vs.core
    if clip.format is None or clip.format.id != vs.RGBS:
        raise ValueError("ai_runtime.map_frames needs a constant-format RGBS clip")
    width = width or clip.width
    height = height or clip.height
    template = clip
    if (width, height) != (clip.width, clip.height):
        template = core.std.BlankClip(clip, width=width, height=height, keep=True)

    def _apply(n, f):
        src, dst = f[0], f[1]
        out = nchw_to_frame(fn(frame_to_nchw(src)), dst)
        for k in list(out.props.keys()):
            del out.props[k]
        out.props.update(src.props)
        return out

    return core.std.ModifyFrame(template, [clip, template], _apply)


def selftest_model():
    """The self-test model's bytes."""
    return base64.b64decode(_SELFTEST_MODEL_B64)


def frame_test(force_cpu=False):
    """Run the self-test model over a VapourSynth frame through map_frames
    (the path a pass takes: RGBS frame -> NumPy -> session -> frame) and check
    the pixels. Returns the three output plane values."""
    import numpy as np
    import vapoursynth as vs

    sess = session(selftest_model(), force_cpu=force_cpu)
    name = sess.get_inputs()[0].name
    clip = vs.core.std.BlankClip(width=24, height=16, format=vs.RGBS, color=[0.25, 0.5, 0.75], length=1)
    clip = map_frames(clip, lambda x: sess.run(None, {name: x})[0], width=24, height=16)
    frame = clip.get_frame(0)
    got = [float(np.asarray(frame[p]).mean()) for p in range(3)]
    want = [1.5, 2.0, 2.5]
    if max(abs(a - b) for a, b in zip(got, want)) > 1e-2:
        raise RuntimeError("the self-test model gave the wrong pixels through VapourSynth: %r" % got)
    return got


def self_test(force_cpu=False):
    """Create a session for the self-test model on the preferred provider,
    run it, and check the answer. Returns a dict for the probe:
    {version, providers (available), requested, provider, fallback,
    cpuReason, maxError}.
    Raises if the session can't be created or the answer is wrong."""
    import numpy as np

    rt = ort()
    requested = preferred_providers(force_cpu)
    sess = session(selftest_model(), force_cpu=force_cpu)
    x = np.linspace(0.0, 1.0, 3 * 16 * 16, dtype=np.float32).reshape(1, 3, 16, 16)
    y = sess.run(None, {sess.get_inputs()[0].name: x})[0]
    err = float(np.abs(y - (x * 2.0 + 1.0)).max())
    if not err < 1e-2:
        raise RuntimeError("the self-test model computed the wrong answer (max error %g)" % err)
    return {
        "version": rt.__version__,
        "providers": available_providers(),
        "requested": requested,
        "provider": session_provider(sess),
        "sessionProviders": list(sess.get_providers()),
        "fallback": last_fallback,
        "cpuReason": None if force_cpu or force_cpu_requested() else cpu_reason(),
        "maxError": err,
    }


# ----------------------------------------------------------------------------
# Helpers for passes that run a model on part of a frame (face restoration,
# and anything else that crops, warps or masks around a network). They keep a
# pass a pure function of its input frames, which VapourSynth needs: it asks
# for frames in parallel and out of order, so nothing may depend on the order
# frames were computed in.
# ----------------------------------------------------------------------------


def zimg_args(colorspace, direction):
    """Keyword arguments naming `colorspace` to a `core.resize` call.

    `colorspace` is what the worker substitutes (`ZimgColorspace::py_literal`,
    task #88): a zimg matrix name ("709"), or a dict with the transfer and
    primaries zimg needs for `chromancl` / `ictcp`. `direction` is "in" (YUV
    to RGB: `matrix_in_s`), "out" (RGB to YUV: `matrix_s`) or "both" (YUV to
    YUV in the same colour space). The transfer and primaries go on both
    sides of every call: R78's resize copies an unset output colour space
    from the input, not the other way round, so an RGB clip converted with
    only `transfer_s` fails.
    """
    if isinstance(colorspace, str):
        colorspace = {"matrix": colorspace}
    args = {}
    if direction in ("in", "both"):
        args["matrix_in_s"] = colorspace["matrix"]
    if direction in ("out", "both"):
        args["matrix_s"] = colorspace["matrix"]
    if colorspace.get("transfer"):
        args["transfer_in_s"] = args["transfer_s"] = colorspace["transfer"]
    if colorspace.get("primaries"):
        args["primaries_in_s"] = args["primaries_s"] = colorspace["primaries"]
    return args


def to_rgbs(clip, matrix, range_):
    """`clip` (YUV, GRAY or RGB, any depth) as planar float RGB, using the
    source's colour space (`zimg_args`: a zimg matrix name such as "709", or
    a dict) and range ("limited" / "full") for YUV."""
    import vapoursynth as vs

    core = vs.core
    family = clip.format.color_family
    if family == vs.YUV:
        # A field-flagged clip is converted per field, which zimg refuses for a
        # 4:2:0 frame 2 mod 4 high (720x486, "Resize error 1027"): padded to
        # whole field chroma rows (task #87). Imported here so the runtime's
        # self-test, which loads only this module, needs nothing more.
        import plugin_formats

        return plugin_formats.pad_around(
            clip, lambda c: core.resize.Spline36(c, format=vs.RGBS, range_in_s=range_, **zimg_args(matrix, "in")),
            height_step=plugin_formats.CHROMA, field_based_only=True, label="AI runtime")
    if family == vs.GRAY:
        gray = core.resize.Point(clip, format=vs.GRAYS, range_in_s=range_)
        return core.std.ShufflePlanes(gray, [0, 0, 0], vs.RGB)
    return core.resize.Point(clip, format=vs.RGBS)


def from_rgbs(rgbs, fmt, matrix, range_):
    """The inverse of to_rgbs: back to `fmt` (a VideoFormat), dithered. A GRAY
    source takes the green plane, as the AI upscaling block does."""
    import vapoursynth as vs

    core = vs.core
    if fmt.color_family == vs.YUV:
        import plugin_formats  # padded as in to_rgbs, to whole field chroma rows of fmt

        return plugin_formats.pad_around(
            rgbs, lambda c: core.resize.Spline36(c, format=fmt.id, range_s=range_,
                                                 dither_type="error_diffusion", **zimg_args(matrix, "out")),
            height_step=2 << fmt.subsampling_h, field_based_only=True, label="AI runtime")
    if fmt.color_family == vs.GRAY:
        return core.resize.Point(core.std.ShufflePlanes(rgbs, 1, vs.GRAY), format=fmt.id, range_s=range_,
                                 dither_type="error_diffusion")
    return core.resize.Point(rgbs, format=fmt.id, dither_type="error_diffusion")


def shifted(clip, offset):
    """`clip` moved by `offset` frames, clamped at both ends: frame n of the
    result is frame clamp(n + offset) of `clip`. Passing these to
    std.ModifyFrame alongside the clip gives a callback its neighbours'
    frames without calling get_frame() from inside a frame request."""
    n = clip.num_frames
    if offset == 0 or n < 2:
        return clip
    offset = max(-(n - 1), min(n - 1, offset))
    if offset > 0:
        return clip[offset:] + clip[-1] * offset
    return clip[0] * (-offset) + clip[: n + offset]


class FrameMemo:
    """A bounded cache of a pure per-frame computation, computed once even
    when several frame requests (several nodes reading the same result, or
    neighbours sharing a detection) ask for the same key at the same time.
    Losing an entry only costs recomputing it, which gives the same answer."""

    def __init__(self, capacity=64):
        import collections

        self._capacity = capacity
        self._lock = threading.Lock()
        self._done = collections.OrderedDict()
        self._pending = {}

    def get(self, key, compute):
        with self._lock:
            if key in self._done:
                self._done.move_to_end(key)
                return self._done[key]
            event = self._pending.get(key)
            owner = event is None
            if owner:
                event = self._pending[key] = threading.Event()
        if not owner:
            event.wait()
            with self._lock:
                if key in self._done:
                    return self._done[key]
            return compute()  # evicted already (or the owner failed): recompute
        try:
            value = compute()
            with self._lock:
                self._done[key] = value
                while len(self._done) > self._capacity:
                    self._done.popitem(last=False)
            return value
        finally:
            with self._lock:
                self._pending.pop(key, None)
            event.set()


def _evicted_note(evicted):
    """"; removed <entries> (<size>) to make room" for a log line, or ""."""
    if not evicted:
        return ""
    names = ", ".join(coreml_entry_label(e["name"]) for e in evicted)
    total = sum(e["bytes"] for e in evicted)
    return "; removed %s (%.1f GB) from the cache to make room" % (names, total / 1024 ** 3)


class Runner:
    """One model's session for a pass that calls it from frame requests.

    Runs are serialised: VapourSynth asks for several frames at once, and on
    a GPU provider concurrent runs each allocate their own working memory
    without running any faster (Core ML ran out of GPU memory on a 16 GB Mac
    with two jobs' worth). A run that fails on a GPU provider (out of memory,
    an unsupported shape at run time) is retried on the CPU, which this
    runner then keeps using; `fallback` says why. It runs like an
    InferenceSession (`run(output_names, feeds)`, `get_inputs()`), so code
    written against a session takes either.

    The retry covers only failures that raise. Metal Performance Shaders
    aborting the process while it compiles a kernel (Core ML on an Intel
    Mac) cannot be caught here, which is why Intel Macs are never offered
    Core ML (task #94)."""

    def __init__(self, model, force_cpu=False, lock=None, dims=None, coreml_units=None, coreml_cache=None):
        """`lock`: share one between the runners of a pass to serialise all
        of its models' runs, not just each model's. `dims`: fixed sizes for
        the model's named dynamic dimensions (see session()).
        `coreml_units` / `coreml_cache`: Core ML's compute units and model
        cache for this model (see session())."""
        self.model = model
        self.dims = dims
        self.session = session(model, force_cpu=force_cpu, dims=dims, coreml_units=coreml_units,
                               coreml_cache=coreml_cache)
        self.fallback = last_fallback
        self.coreml_cache = last_coreml_cache if self.provider == COREML_PROVIDER else None
        self._reason = None if force_cpu or force_cpu_requested() else cpu_reason()
        self._lock = lock or threading.Lock()

    @property
    def provider(self):
        return session_provider(self.session)

    def provider_note(self):
        """" (why)" after the provider in a pass's log line: the run-time
        fallback, or why this machine runs on the CPU; "" otherwise."""
        if self.fallback:
            return " (%s)" % self.fallback
        if self.provider == CPU_PROVIDER and self._reason:
            return " (%s)" % self._reason
        return ""

    def coreml_cache_note(self):
        """", <what the Core ML model cache did>" for a pass's log line, or
        "" without one."""
        c = self.coreml_cache
        if not c:
            return ""
        secs = c["seconds"]
        if c["state"] == "loaded":
            return ", Core ML model loaded from its cache in %.1f s" % secs
        if c["state"] in ("built", "rebuilt"):
            return ", Core ML model compiled in %.0f s and cached for next time%s" % (
                secs, _evicted_note(c.get("evicted")))
        if c["state"] == "too-large":
            return (", Core ML model compiled in %.0f s; not cached: it is larger than the cache's "
                    "size limit (Settings -> Add-ons)" % secs)
        if c["state"] == "no-space":
            return ", Core ML model compiled in %.0f s; not cached: %s" % (secs, c.get("error"))
        return ", Core ML model compiled in %.0f s; it could not be cached (%s)" % (secs, c.get("error"))

    def get_inputs(self):
        return self.session.get_inputs()

    def run(self, output_names, feeds):
        with self._lock:
            try:
                return self.session.run(output_names, feeds)
            except Exception as e:
                if self.provider == CPU_PROVIDER:
                    raise
                self.fallback = "%s failed at run time: %s" % (self.provider, e)
                self.session = session(self.model, force_cpu=True, dims=self.dims)
                return self.session.run(output_names, feeds)
