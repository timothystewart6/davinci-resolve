# Face Refinement Worklist

A Lua utility for existing **AI Face Refinement** nodes on the **Color** page in DaVinci Resolve Studio 21.2.1. It walks one video track in timeline order, shows the existing node's layer and index, and verifies which clip Resolve opened at the midpoint. You select the node, run the effect's detection and tracking controls, and verify the result in Color.

## Install or remove

From the repository root, run `bash face-refinement/install.sh`. Relaunch Resolve and open **Workspace → Scripts → Face Refinement Worklist**. The script uses Resolve's bundled Lua and UI Manager. The installer checks for an existing copy before writing.

Run `bash face-refinement/install.sh uninstall` to remove the matching script. Relaunch Resolve to refresh the menu. The original Fusion discovery files remain available for historical reference. The current installer handles only the Color worklist.

## Use the worklist

1. Open a timeline, choose a video track, and click **Scan track**. The report shows each clip, its status, and the matching layer, node number, and current label when available. The scan matches the applied Face Refinement effect across all clip nodes. Other effects and custom labels are fine. The scan skips clips with no matching node, multiple Face Refinement nodes, or a disabled matching node.
2. Click **Open next clip**. Click the indicated node in the Color graph, even if Resolve already has a different node selected. Confirm the intended clip, the **AI Face Refinement** settings, and the overlay state before using the controls. An existing or uncertain track should be skipped.
3. For a clip you know is untracked, click **Detect Faces in Frame**. If exactly one suitable face is selected, click **Track Forward then Reverse**. Skip missing or ambiguous faces. Let Resolve finish, then scrub the beginning, midpoint, and end to inspect the overlay. Enter **Mark verified** only after verifying the track. Use **Mark failed and pause** when tracking fails or the state is uncertain.
4. To stop, close the worklist. It prints the final report to Workspace → Console. To resume, scan the same track and enter the first unfinished row under **Start at report row**. Confirm the row still refers to the intended clip. Earlier outcomes remain in the previous report.

The script only moves the playhead and opens Color. It reports a failure and pauses if an enabled higher track covers the midpoint or if Resolve activates a different clip. The midpoint comes from the item's visible timeline range. Fractional ranges are skipped. Retime and freeze-frame tracking behavior needs operator review. A disabled effect on an enabled node also needs operator review. The worklist scans clip grades. Match labels are qualified on an English-language installation.

## Integration evidence

Tested locally on an Apple Silicon Mac with Resolve Studio **21.2.1.7**. The installed documentation is under `Developer/Scripting/README.md` and `DaVinciResolveScript.pyi` in Resolve's application support directory.

- In a disposable 24 fps timeline, the two V1 clips occupied timeline frame ranges `[86400,86441)` and `[86441,86488)`. The Lua script skipped the first clip, which initially had no effect, and opened the second at `01:00:02:16`. `GetCurrentVideoItem():GetUniqueId()` matched the candidate. The live API returned a `__flags` key in list tables, so the script walks their numeric entries.
- `TimelineItem:GetNodeGraph(layer)` and `Graph:GetToolsInNode(index)` exposed the applied effect as `OFX: Face Refinement`. The Color graph API inspected in this build exposes neither selection of the active node nor Face Refinement push buttons, face count, per-frame coverage, or completion. The Accessibility tree showed the Effects Settings tab but omitted the visible Detect and tracking controls. The Fusion tool registry also lacked Face Refinement.
- The Color UI detected one face at `01:00:02:16`. Clicking **Track Forward then Reverse** changed the overlay from a detection rectangle to tracked facial landmarks. After saving, closing, reopening the test project, and switching clips, the landmarks were visible on the first and last frames of the tracked clip at `01:00:01:17` and `01:00:03:15`.
- Exported Color still grades for the same clip had a 419-byte first DRX body after detection, 12,743 bytes after tracking, and 12,767 bytes after reopening. This is an observation about one test clip. The payload changed across the reopen and still exports include other grade data, so the worklist doesn't use payload size or equality as a tracking test.
- Launched the installed Lua window through Workspace → Scripts and verified track scanning, counts, midpoint navigation, and operator confirmation. After adding a Face Refinement node to the first lab clip, both V1 candidates opened sequentially at `01:00:00:20` and `01:00:02:16`. A later test with a V2 clip over the second midpoint confirmed that the inventories stayed separate and activation stopped at the overlap. The live API could still report V1 as the current item at that midpoint, so the script checks for higher-track coverage independently.
- Tested a two-node clip with Face Refinement on node 01 labeled `Skin Pass` and Gaussian Blur on node 02 labeled `Face Refinement`. With node 02 selected, switched clips and returned through the installed worklist. It reported layer 1, node 01, `Skin Pass` while Color's Settings panel still showed Gaussian Blur. This reproduces the need to click the reported node. The local Color menu offered Previous and Next Node, which are relative to the current selection. Lua has no verified way to read that selection or jump to a node by index.

Automatic action dispatch, automatic track verification, and unattended batch tracking remain open. Native controls or a reliably identifiable UI target and a separate persisted tracking signal would be needed before automating those operations. A macOS preflight from the development shell reported no Screen Recording or Accessibility permission for an external helper. The live tracking test covered one clip with one visible face. No-face and multiple-face behavior, interrupted tracking, and retimed and frozen footage weren't qualified for automation.

## Local checks

From `face-refinement/`, run:

```sh
lua tests/worklist-tests.lua
lua tests/mock-tests.lua
bash -n install.sh
```

The original mocks exercise the archived Fusion experiment only. For the worklist, `worklist-tests.lua` exercises Color discovery, timeline timecodes, clip activation guards, and report generation.

[DaVinci Resolve reference on Face Refinement](https://docs.imaster.org/davinci-resolve-21-manual/part-12-resolve-fx-overview/ch.-162-resolve-fx-refine)
