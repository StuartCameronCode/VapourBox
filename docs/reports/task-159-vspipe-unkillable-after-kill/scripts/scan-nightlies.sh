#!/usr/bin/env bash
# Task #159: which nightly jobs had a vspipe that outlived its kill.
# Usage: scan-nightlies.sh OUT_DIR RUN_ID...
# Downloads every macOS x64 and Windows job log of the given nightly.yml runs
# into OUT_DIR and lists the jobs whose log says a killed vspipe was still
# there ("could not end the process" from the worker, "still there after"
# from the test twin runVspipe), with the line.
set -euo pipefail
out=$1; shift
mkdir -p "$out"
for r in "$@"; do
  gh api "repos/{owner}/{repo}/actions/runs/$r/jobs?per_page=100" \
    --jq '.jobs[]|"\(.id)\t\(.name)\t\(.conclusion)"' | sed "s/^/$r\t/"
done | grep -v 'linux\|arm64' > "$out/jobs.tsv"
while IFS=$'\t' read -r run job name concl; do
  [ -s "$out/$job.log" ] || gh api --allow-escape-sequences \
    "repos/{owner}/{repo}/actions/jobs/$job/logs" > "$out/$job.log"
done < "$out/jobs.tsv"
while IFS=$'\t' read -r run job name concl; do
  hit=$(grep -m1 -i -E 'could not end the process|still there after' "$out/$job.log" | cut -c1-400 || true)
  [ -n "$hit" ] && printf '%s\t%s\t%s\t%s\t%s\n' "$run" "$job" "$name" "$concl" "$hit"
done < "$out/jobs.tsv"
echo "jobs scanned: $(wc -l < "$out/jobs.tsv")" >&2
