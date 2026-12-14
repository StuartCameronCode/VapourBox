#!/bin/bash
# Cnr4 (or CCD: EXTRA="-a flt=CCD") at 96x66 4:2:0 10-bit over 30 frames, one
# digest per allocator fill (macOS: MallocPreScribble fills new blocks with
# 0xAA, MallocScribble fills freed ones with 0x55; X=1 is no fill). Rows:
#   field-flagged 96x66 | progressive | 96x68 | field-flagged through
#   plugin_formats.pad_around(height_step=CHROMA, field_based_only=True)
# A digest that changes with the fill means the plugin read memory nothing
# wrote. On Linux use MALLOC_PERTURB_=85 / 170 instead of the Malloc* pairs.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../../../.." && pwd)"
. "$HERE/env.sh"
TPL="$REPO/worker/templates"
EXTRA="${EXTRA:-}"
cd "$HERE"
for args in "$EXTRA" "$EXTRA -a fb=0" "$EXTRA -a h=68" "$EXTRA -a pad=1 -a tpl=$TPL"; do
  line="${args/$TPL/<templates>}:"
  for fill in "X=1" "MallocPreScribble=1" "MallocScribble=1 MallocPreScribble=1"; do
    line="$line $(env $fill "$VSPIPE" $args -i cnr4_hash.vpy 2>&1 | grep -oE 'HASH [0-9a-f]+|Error.*' | head -1)"
  done
  echo "$line"
done
