# Gate, written 2026-12-01 before any Phase A result was read (task #152)

Detector rules under test (starting values):
1. exact zeros (or NaN) in one channel; 2. len >= 1 ms; 3. len <= min(40 ms, 2048 samples);
4. interior; 5. RMS of the 10 ms before AND after >= -50 dBFS.

PROCEED to building the step only if BOTH hold:
(a) at least one realistically produced capture failure, rendered as the worker renders sound
    (dropped audio packets through `aresample=first_pts=0`; damaged DV through FFmpeg's decoder),
    yields zero runs that pass rules 1-5;
(b) the digital-silence sources (edited gaps after a fade or between quiet passages, gated speech,
    each as PCM, AC-3 and MP2) yield no accepted run, except gaps cut hard into and out of
    programme-level sound, which are indistinguishable from a glitch and meant to be filled.
Otherwise: not adopted; ship the report only.
No real DV / capture-card files were available (user, 2026-12-01), so how often real captures
contain zero runs is not measured; (a) tests the mechanisms instead.
