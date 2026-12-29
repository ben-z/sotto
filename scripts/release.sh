#!/bin/zsh
# Creates verified release files locally. Publishing is a separate workflow step.
set -euo pipefail
cd "${0:A:h:h}"
mode="${1:---notarized}"
[[ $# -le 1 && ( "$mode" == --adhoc || "$mode" == --notarized ) ]] || { print -u2 'Usage: release.sh [--adhoc|--notarized]'; exit 1; }
if [[ "$mode" == --adhoc ]]; then
    export SOTTO_SIGNING_IDENTITY=-
else
    : "${SOTTO_SIGNING_IDENTITY:?Missing Developer ID Application signing identity}"
    : "${APPLE_ID:?Missing Apple ID for notarization}"
    : "${APPLE_TEAM_ID:?Missing Apple team ID}"
    : "${APPLE_APP_PASSWORD:?Missing Apple app-specific password}"
    [[ "$SOTTO_SIGNING_IDENTITY" == 'Developer ID Application: '* ]] || { print -u2 'Release requires a Developer ID Application certificate'; exit 1; }
fi
version=$(cat VERSION)
[[ "${RELEASE_TAG:-v$version}" == "v$version" ]] || { print -u2 'Release tag does not match VERSION'; exit 1; }

out="$PWD/.build/distribution"
app="$out/Sotto.app"
SOTTO_APP_PATH="$app" SOTTO_UNIVERSAL=1 scripts/build.sh
python3 scripts/check-bundle.py "$app" --universal

if [[ "$mode" == --notarized ]]; then
    upload="$out/notarization.zip"
    result="$out/notarization.json"
    ditto -c -k --keepParent "$app" "$upload"
    xcrun notarytool submit "$upload" --apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" \
        --password "$APPLE_APP_PASSWORD" --wait --output-format json > "$result"
    notarization_status=$(plutil -extract status raw -expect string "$result")
    if [[ "$notarization_status" != Accepted ]]; then
        print -u2 'Notarization failed'
        cat "$result" >&2
        exit 1
    fi
    xcrun stapler staple "$app"
    xcrun stapler validate "$app"
    spctl --assess --type execute --verbose=2 "$app"
fi

archive="$out/Sotto-$version-macOS-universal.zip"
ditto -c -k --keepParent "$app" "$archive"
temporary=$(mktemp -d)
trap 'rm -rf -- "${temporary:?}"' EXIT
ditto -x -k "$archive" "$temporary"
python3 scripts/check-bundle.py "$temporary/Sotto.app" --universal
(cd "$out" && shasum -a 256 "${archive:t}" > "${archive:t}.sha256")
print "Release files: $archive"
