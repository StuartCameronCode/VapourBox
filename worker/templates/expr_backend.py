"""Which expression engine the templates use: akarin's LLVM JIT or VapourSynth's
own std.Expr. The one place that decides (test_280); every `_expr()` helper and
havsfunc's patch 7 follow it.

VapourSynth's std.Expr JIT is x86-only, so ARM needs akarin or every expression
is walked once per pixel. x86 has both.

**Windows does not use akarin** (task #192). akarin 1.5.0 takes the memory for
its compiled code from the process heap there and marks the pages executable;
the heap still owns them and can set them back to read/write, and the next call
into the routine is an access violation (0xC0000005, no Python error). One
Combined job in a few hundred died that way, and any job with an expression can:
havsfunc's own go through akarin too. std.Expr cannot hit it. (mvsfunc calls
akarin directly in PlaneStatistics and PlaneCompare; nothing we run calls
either.) Upstream:
Jaded-Encoding-Thaumaturgy/akarin-vapoursynth-plugin issue 74 (Linux had the
same fault, their issue 38, fixed in 1.5.0). Remove the Windows case only once
the bundle's akarin allocates its code with VirtualAlloc there, checked with
docs/reports/task-192-windows-access-violations' replay.
"""
import sys


def uses_akarin():
    """Whether this platform may run akarin's compiled expressions at all."""
    return sys.platform != 'win32'


def akarin(core):
    """core.akarin, or None where it must not be used (Windows) or the bundle
    has none (macOS x64). Expr, PropExpr and the rest come from the same
    answer: an expression that reads frame properties needs akarin's Expr."""
    return getattr(core, 'akarin', None) if uses_akarin() else None


def route_havsfunc(haf):
    """Give havsfunc the real core back where akarin must not be used.

    havsfunc's patch 7 rebinds its module global `core` to a proxy
    (`_ExprCore`) that sends std.Expr to akarin whenever the plugin is loaded.
    havsfunc reads `core` at call time, so this covers every call after it.
    A no-op anywhere else, and on a havsfunc without the proxy."""
    if not uses_akarin() and type(haf.core).__name__ == '_ExprCore':
        haf.core = haf.core._core
