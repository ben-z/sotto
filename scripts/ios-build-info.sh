#!/bin/bash
set -euo pipefail
repo="$(cd "${SRCROOT:?}/.." && pwd)"
version="$(cat "${SCRIPT_INPUT_FILE_0:?}")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo 'VERSION must be major.minor.patch' >&2; exit 1; }
revision="$(git -C "$repo" rev-parse --short=12 HEAD)"
status="$(git -C "$repo" status --porcelain --untracked-files=normal)"
if [[ -n "$status" ]]; then
    revision+="-dirty"
fi
plist="${SCRIPT_OUTPUT_FILE_0:?}"
mkdir -p "$(dirname "$plist")"
cp "${SCRIPT_INPUT_FILE_1:?}" "$plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $version" "$plist"
/usr/libexec/PlistBuddy -c "Add :SottoGitRevision string $revision" "$plist"
