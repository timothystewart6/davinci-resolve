#!/bin/bash
set -euo pipefail
src="$(cd "$(dirname "$0")" && pwd)"
dest="$HOME/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/Utility"
mkdir -p "$dest"
for file in 'Inspect Face Refinement.lua' 'Inventory Face Refinement.lua'; do
    if [ -e "$dest/$file" ] && ! cmp -s "$src/$file" "$dest/$file"; then
        printf 'Refusing to overwrite existing script: %s\n' "$dest/$file" >&2
        exit 1
    fi
done
for file in 'Inspect Face Refinement.lua' 'Inventory Face Refinement.lua'; do
    cp "$src/$file" "$dest/$file"
done
printf 'Installed read-only scripts in:\n%s\nRestart Resolve to refresh the menu.\n' "$dest"
