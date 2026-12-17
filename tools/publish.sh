#!/usr/bin/env bash
# Publish the committed state of this repo to the Steam Workshop (like a push).
#   tools/publish.sh            update the Workshop item with HEAD
#   tools/publish.sh --dry-run  build the .gma and show the change notes, do not upload
#   tools/publish.sh --icon     also replace the Workshop icon with workshop/icon.jpg (512x512 baseline JPEG)
# Needs: Steam running and logged in as the item's owner; Garry's Mod installed.
# After a successful upload HEAD is tagged workshop-<UTC date-time>. The change
# notes are the newest CHANGELOG.md section if it is new since the last
# publication, else the commit subjects since then.
set -euo pipefail

ITEM_ID=3845412807
FIRST=820bf67    # the commit first published by hand (2026-11-24, before the tags)
GMOD_BIN="${GMOD_BIN:-D:/Steam/steamapps/common/GarrysMod/bin}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
DRY=0; ICON=()
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY=1 ;;
        --icon) ICON=(-icon "$REPO/workshop/icon.jpg") ;;
        *) echo "Unknown option: $arg" >&2; exit 2 ;;
    esac
done

cd "$REPO"
if [ ${#ICON[@]} -gt 0 ] && [ ! -f workshop/icon.jpg ]; then
    echo "No workshop/icon.jpg (512x512 baseline JPEG)." >&2; exit 1
fi
if [ -n "$(git status --porcelain -- lua addon.json)" ]; then
    echo "Uncommitted changes in lua/ or addon.json: only committed code is published." >&2
    git status --short -- lua addon.json >&2
fi

# What is new since the last publication
LAST="$(git describe --tags --match 'workshop-*' --abbrev=0 2>/dev/null || echo "$FIRST")"
NOTES="$(git log -n 30 --no-merges --format='- %s' "$LAST..HEAD" -- lua)"
[ -z "$NOTES" ] && { echo "Nothing new in lua/ since $LAST."; exit 0; }
# The newest CHANGELOG.md section, unless it was there at the last publication
section() { tr -d '\r' | awk '/^## /{n++} n==1'; }
CL="$(git show HEAD:CHANGELOG.md 2>/dev/null | section || true)"
OLD="$(git show "$LAST:CHANGELOG.md" 2>/dev/null | section || true)"
HEADING="$(git rev-parse --short HEAD)"
if [ -n "$CL" ] && [ "$CL" != "$OLD" ]; then
    HEADING="$(echo "$CL" | head -1 | sed 's/^## *//') ($HEADING)"
    # Markdown -> Steam BBCode: **bold** -> [b]bold[/b], no backticks
    NOTES="$(echo "$CL" | tail -n +2 | sed '/^$/d' | sed -E 's/\*\*([^*]+)\*\*/[b]\1[\/b]/g; s/`//g')"
fi
CHANGES="$HEADING
$NOTES"

# Snapshot of HEAD -> .gma
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/addon"
git archive HEAD | tar -x -C "$TMP/addon"
GMA="$TMP/save.gma"
"$GMOD_BIN/gmad.exe" create -folder "$TMP/addon" -out "$GMA" | tail -2
[ -s "$GMA" ] || { echo "gmad did not build the .gma." >&2; exit 1; }

echo "---- change notes ----"
echo "$CHANGES"
echo "----------------------"
if [ $DRY = 1 ]; then echo "Dry run: not uploaded."; exit 0; fi

"$GMOD_BIN/gmpublish.exe" update -addon "$GMA" -id "$ITEM_ID" "${ICON[@]}" -changes "$CHANGES"
TAG="workshop-$(date -u +%Y%m%d-%H%M)"
git tag "$TAG"
echo "Published $(git rev-parse --short HEAD) as $TAG. Push the tag: git push origin $TAG"
