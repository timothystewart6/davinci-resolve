#!/bin/bash
set -euo pipefail
src="$(cd "$(dirname "$0")" && pwd)"
dest="$HOME/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/Utility"
file='Face Refinement Worklist.lua'
target="$dest/$file"
case "${1:-install}" in
    install)
        if [ -L "$target" ] || { [ -e "$target" ] && ! cmp -s "$src/$file" "$target"; }; then
            printf 'Refusing to overwrite an existing copy at %s\n' "$target" >&2
            exit 1
        fi
        if [ ! -e "$target" ]; then
            mkdir -p "$dest"
            cp -n "$src/$file" "$target"
            cmp -s "$src/$file" "$target"
        fi
        printf 'Installed %s\nRelaunch Resolve to refresh Workspace > Scripts.\n' "$target"
        ;;
    uninstall)
        if [ -L "$target" ] || { [ -e "$target" ] && ! cmp -s "$src/$file" "$target"; }; then
            printf 'Refusing to remove a different copy at %s\n' "$target" >&2
            exit 1
        fi
        if [ -e "$target" ]; then rm "$target"; fi
        printf 'Uninstalled %s\nRelaunch Resolve to refresh Workspace > Scripts.\n' "$target"
        ;;
    *) printf 'Usage: %s [install|uninstall]\n' "$0" >&2; exit 2 ;;
esac
