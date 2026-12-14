# Face Refinement automation

Targets DaVinci Resolve Studio 21 on macOS/Apple Silicon. This is a discovery prototype, not a working batch tracker. No MCP or third-party runtime dependencies are needed for the native scripts. The Face Refinement action IDs, dispatch, completion, and persisted results must be verified in Resolve.

## First run (read-only)

Clone this repository locally. On the Fusion page, select an existing Face Refinement node on a short clip. Open Workspace > Console, select Lua, and run the following, adjusting the path to your checkout:

```lua
assert(loadfile(os.getenv('HOME') .. '/davinci-resolve/face-refinement/Inspect Face Refinement.lua'))()
```

The report is printed in the console and saved to `~/resolve-face-refinement-probe.txt` (overwrites the previous report). It contains node identity, input IDs, names, control types, and composition frame ranges. No tracking is initiated.

Alternatively, run `bash install.sh` from `face-refinement/`. The installer installs the two read-only scripts, refuses to overwrite changed scripts, and does not install the experimental action test. Restart Resolve if the menu has not refreshed, then open Workspace > Scripts.

The inventory script defaults to V1. Change `TRACK_INDEX` and, after inspecting a real node, set `EXACT_REG_ID` before running it. It reads existing Fusion compositions in timeline order. It never activates a clip or runs an effect. Name matching is provisional until the exact registry ID is known.

## Experimental action test (changes tracking data)

Only after inspecting the real input list, use a disposable project or duplicate timeline with one short, single-face clip. Save other work. Position the playhead on a clear face, select the Face Refinement node, and replace the three placeholders below with exact values from the probe:

```lua
local run = assert(loadfile(os.getenv('HOME') .. '/davinci-resolve/face-refinement/test-action.lua'))(); run('EXACT_REGISTRY_ID', 'EXACT_INPUT_ID', 'EXACT_DISPLAY_NAME')
```

First test Detect Faces in Frame. If it visibly succeeds, test Track Forward then Reverse separately. Do not rerun or continue while an action is running. Do not infer success from SetInput returning or from a false rendering flag. Verify the selected face and tracking overlay at the beginning, middle, and end. Switch clips and reopen the tracked clip to verify persistence.

The API recipe comes from experiments with other trackers in standalone Fusion Studio 21.2 on Windows, not Face Refinement in Resolve on macOS. It may do nothing, cause a modal dialog, or hang Resolve. There is deliberately no automated wait loop, blind retry, or batch write mode. The test refuses controls without a button-like input control type. If the OpenFX control is not exposed that way, investigate rather than bypassing the guard. The test changes the active viewer and invokes a real action.

## Implementation gates

1. Record the exact Resolve version, registry ID, detection and full-track control IDs, control types, and face-selection behavior. If no relevant controls appear, inspect the local OFX and accessibility interfaces rather than guessing IDs.
2. Confirm each action produces a visible result. Establish whether invocation blocks or runs asynchronously and which completion and failure signals correlate with persisted tracking. `COMPB_Rendering` alone is insufficient.
3. Qualify activation of intended timeline items and existing compositions, including overlapping higher tracks. Verify active composition identity before each action. Determine the clip-visible frame range, not merely the source range. Initially reject retimed clips, freeze frames, and ambiguous compositions.
4. Implement serial execution for one explicit video track. Process clips in chronological order, only existing matching nodes, and only unambiguous one-face detections. Stop on uncertain state or a hung job, allow safe cancellation, and never overwrite a grade or replace a graph. Log every result. Skip existing tracking only when persisted tracking is verifiable, or use an explicit resume ledger tied to project, timeline, clip, node, source, and trim identity.
5. Validate two short clips, including trimmed clips, reopen/save persistence, a missing node, a missing face, multiple faces, and interrupted tracking. Compare manual and scripted tracking before expanding scope.
6. Add track selection, progress UI, and installation. If native dispatch fails, consider a minimal macOS Accessibility helper for unsupported action buttons and reliable completion observation. Never use fixed sleeps as the sole completion signal.

## Local checks

From this directory, run `lua tests/mock-tests.lua` (or `texlua tests/mock-tests.lua`) and `bash -n install.sh`. Mocks cover inspection, inventory ordering and filtering, and guarded action dispatch. They cannot qualify Resolve integration or actual tracking.

## References

- Installed Resolve scripting reference: `/Library/Application Support/Blackmagic Design/DaVinci Resolve/Developer/Scripting/README.txt` (verify the local filename).
- [Resolve 21 API mirror](https://wheheohu.github.io/bmd_doc/ResolveAPI/21.1.0/intro)
- [Fusion tracker experiments](https://github.com/bigsbypuglise/fusion-studio-mcp/blob/main/FUSION_API_NOTES.md)
- [Face Refinement reference](https://www.imaster.org/docs/davinci-resolve-21-manual/part-12-resolve-fx-overview/ch.-162-resolve-fx-refine)
