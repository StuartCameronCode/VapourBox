#!/bin/bash
# The Windows nightly survey: for each nightly.yml run in a date range, each
# Windows job's leg, the runner's CPU (the harness banner's cpuModel=), and
# whether its log has a vspipe access violation (exit -1073741819), with the
# test it failed. Needs gh, authenticated for the repository; the logs go to
# $SCRATCH (default: a new temporary directory), never into the repo.
#   ./nightly_survey.sh 2026-11-28 2026-12-13
set -eu
FROM="${1:?from date}"; TO="${2:?to date}"
SCRATCH="${SCRATCH:-$(mktemp -d)}"
REPO="${GH_REPO:-StuartCameronCode/VapourBox}"
gh run list -R "$REPO" -w nightly.yml -L 60 --json databaseId,createdAt \
  -q ".[] | select(.createdAt >= \"${FROM}\" and .createdAt <= \"${TO}T23:59:59Z\") | \"\(.databaseId) \(.createdAt[0:10])\"" |
while read -r run date; do
  gh run view "$run" -R "$REPO" --json jobs -q '.jobs[] | select(.name | startswith("windows")) | "\(.databaseId)\t\(.name)"' |
  while IFS=$'\t' read -r job name; do
    log="$SCRATCH/$run.$job.log"
    [ -s "$log" ] || gh run view "$run" -R "$REPO" --log --job "$job" > "$log" 2>/dev/null || true
    cpu=$(grep -o 'cpuModel=[^,;]*' "$log" | head -1 | sed 's/cpuModel=//')
    failed=$(grep -B30 -m1 -- '-1073741819' "$log" | grep -oE 'test/[a-z_]+\.dart: [^│]*\(failed\)' | tail -1 || true)
    echo -e "$date\t$run\t$name\t${cpu:-(no tests ran)}\t${failed:-}"
  done
done | sort
