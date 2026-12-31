#!/bin/bash
set -euo pipefail
tag="ipa-$VERSION-$BUILD"
if gh release view "$tag" > /dev/null 2>&1; then
    if [ "$FORCE" != true ]; then
        echo "$tag is published: a new version (app/AppARM64.xcconfig) or [ipa] in a commit's message publishes one"
        exit 0
    fi
    gh release delete "$tag" --cleanup-tag --yes
fi
sha=${GITHUB_SHA::8}
printf '%s (%s)\n\nUnsigned: sign it with your own developer account to install it.\n' \
    "$(git log -1 --format=%s "$GITHUB_SHA")" "$sha" > "$RUNNER_TEMP/notes.md"
python3 app/altsource.py "$RUNNER_TEMP/ipa/iSH-ARM64-unsigned.ipa" "$GH_REPO" "$tag" \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$RUNNER_TEMP/ipa/source.json"
gh release create "$tag" --target "$GITHUB_SHA" --latest \
    --title "iSH-ARM64 $VERSION ($BUILD)" --notes-file "$RUNNER_TEMP/notes.md" \
    "$RUNNER_TEMP/ipa/iSH-ARM64-unsigned.ipa" "$RUNNER_TEMP/ipa/iSH-ARM64-dSYMs.zip" \
    "$RUNNER_TEMP/ipa/source.json"
# the newest five ipa releases kept, the rest removed with their tags
gh release list --limit 100 --json tagName,createdAt \
    --jq '[.[] | select(.tagName | startswith("ipa-"))] | sort_by(.createdAt) | reverse | .[5:] | .[].tagName' |
while read -r old; do
    gh release delete "$old" --cleanup-tag --yes
done
