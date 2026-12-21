"""The smallest plane FFT3DFilter mirrors correctly, per block size/overlap,
and what goes wrong below it (task #192). Follows FramePlaneToCoverbuf and the
cover size of R2; the template's version is plugin_formats._fft3d_min_plane.
"""


def rows_read(n, block, overlap):
    """(lowest cover row the far mirror reads, first picture row)."""
    step = block - overlap
    blocks = int((n - overlap + step - 1) / step) + 2
    mirrored = blocks * step + overlap - n - step
    return n + step - 2 - (mirrored - 1), step


def table(block, overlap):
    out, unwritten = [], []
    for n in range(1, 4 * block):
        lowest, first = rows_read(n, block, overlap)
        if lowest < 0:
            out.append(n)
        elif lowest < first:
            unwritten.append(n)
    return out, unwritten


for b, o, who in ((32, 10, 'Noise Reduction (plugin defaults)'), (48, 16, 'TemporalDegrain2 post pass'),
                  (32, 8, 'TemporalDegrain2'), (32, 16, 'TemporalDegrain2'), (16, 8, 'TemporalDegrain2'),
                  (16, 4, 'TemporalDegrain2'), (64, 16, 'TemporalDegrain2'), (12, 4, 'small')):
    out, unwritten = table(b, o)
    print(f'{b}/{o} {who}: before the buffer {out}; rows not written yet {unwritten}; '
          f'safe from {max(out + unwritten) + 1}')
