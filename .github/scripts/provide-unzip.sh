#!/usr/bin/env bash
# Make sure `unzip` is on PATH before subosito/flutter-action runs on a
# Windows runner (task #172).
#
# Runner image 20261207 has no unzip (Git for Windows stopped shipping it),
# and flutter-action's setup.sh unpacks the Flutter SDK zip with it. When the
# image has none, this puts .github/scripts/windows-unzip (an unzip that runs
# Windows' own tar.exe) on PATH for the job's later steps. When it has one,
# nothing changes.
#
# It also prints what the image has, so each run's log records it.
#
# Usage (a `shell: bash` step after checkout, before Setup Flutter):
#   bash .github/scripts/provide-unzip.sh
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
shim_dir="$here/windows-unzip"

echo "Image: ${ImageOS:-unknown} ${ImageVersion:-unknown}"
for tool in unzip tar 7z; do
  if path="$(command -v "$tool" 2> /dev/null)"; then
    echo "$tool: $path"
  else
    echo "$tool: not on PATH"
  fi
done
if [ -d "/c/Program Files/7-Zip" ]; then
  echo "7-Zip: C:/Program Files/7-Zip present"
else
  echo "7-Zip: C:/Program Files/7-Zip absent"
fi

if command -v unzip > /dev/null 2>&1; then
  echo "unzip is on PATH already; nothing to do."
  exit 0
fi

if ! command -v cygpath > /dev/null 2>&1; then
  echo "::error::no unzip on PATH and this is not Git Bash on Windows; provide-unzip.sh only covers Windows runners (task #172)"
  exit 1
fi

tar_exe="$(cygpath --sysdir)/tar.exe"
if [ ! -f "$tar_exe" ]; then
  echo "::error::no unzip and no $tar_exe on this image; the unzip shim needs Windows' tar.exe (task #172)"
  exit 1
fi
echo "tar.exe: $("$tar_exe" --version | head -n 1)"

# The shim must refuse arguments it doesn't handle (a quick check that it runs).
if bash "$shim_dir/unzip" > /dev/null 2>&1; then
  echo "::error::the unzip shim accepted no arguments; it should refuse them (task #172)"
  exit 1
fi

cygpath -w "$shim_dir" >> "$GITHUB_PATH"
echo "No unzip on this image: added $(cygpath -w "$shim_dir") to PATH (unzip via tar.exe, task #172)."
