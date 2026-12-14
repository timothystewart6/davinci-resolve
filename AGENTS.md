# Repository guide

This repository contains independent DaVinci Resolve utilities. Keep each utility's source, installation instructions, tests, and screenshots in its own folder. Link new utilities from the root README. Add shared tooling when multiple utilities need it.

## Face Refinement

- Work with AI Face Refinement in the Color page. Use Resolve's effect identifier to find its node. Node labels are useful for navigation when they are readable and unique.
- Prefer the native Resolve APIs. Keep the Lua worklist usable on its own. Keep the macOS interface separate from the batch engine and preserve its guards around project, timeline, clip, and UI identity before sending input.
- Test changes that interact with Resolve on a disposable project or duplicate timeline. Verify stored tracking from fresh exports when making persistence claims. Record the exact Resolve version, results, and limits in `face-refinement/docs/integration.md`.
- Keep test media, Resolve projects, exported grades and stills, local recognition samples, signing credentials, and generated app bundles out of Git. Keep any screenshots intended for documentation free of private project data.

## Checks

Run these commands from `face-refinement/`. The standalone checks use Lua and Python 3.14 or later.

```sh
lua tests/worklist-tests.lua
lua tests/mock-tests.lua
luac -p macos/batch-bridge.lua
python3 -B tests/verify-track-tests.py
python3 -B tests/recovery-tests.py
bash -n install.sh
bash -n macos/build-probe.sh
```

For Swift changes, build and verify a signed bundle with the local signing identity. Keep that build separate from the installed app until it passes verification.
