# Face Refinement Worklist

Find the clips on a video track that already use **AI Face Refinement**. The worklist takes you to each clip in Color and shows the matching layer, node number, and custom node label.

Tested with **DaVinci Resolve Studio 21.2.1.7** in English on Apple Silicon macOS. The manual worklist runs inside Resolve and uses its bundled Lua and UI Manager. It needs no extra macOS permissions or third-party dependencies.

![The manual Face Refinement Worklist after scanning three clips on V1](docs/worklist.jpg)

## Install and update

From your local copy of this repository, run `bash face-refinement/install.sh`. Open **Workspace → Scripts → Face Refinement Worklist**. Relaunch Resolve if the entry hasn't appeared.

To update, run `bash face-refinement/install.sh uninstall` from the version you originally installed, then run `bash face-refinement/install.sh` from the new version. The installer preserves modified copies so you can review them before replacing them. Use the same uninstall command to remove the worklist.

## Track review

1. Choose a video track and click **Scan track**. The report lists clips in timeline order. Other effects and custom node labels are fine. Clips with no Face Refinement effect, multiple matches, or a disabled matching node are skipped.
2. Click **Open next clip**. The worklist goes to the midpoint or the nearest frame that an enabled higher track doesn't cover. Click the reported Color node and confirm **AI Face Refinement** in Effects Settings.
3. For an untracked clip, click **Detect Faces in Frame**. If there's exactly one intended face, click **Track Forward then Reverse**. Inspect the track at the beginning, middle, and end.
4. Click **Mark verified**, **Skip clip**, or **Mark failed and pause**. Closing the window prints the report to **Workspace → Console**. To resume, rescan the track and enter the first unfinished row under **Start at report row**.

## Troubleshooting

- **A different node is selected.** Click the layer and node listed by the worklist. Resolve can keep a different node active when the clip changes.
- **The whole clip is covered.** The worklist pauses. Open the intended clip manually and confirm it in Color before continuing.
- **Tracking state is uncertain.** Skip the clip or mark it failed. The manual worklist leaves detection, tracking, and existing-track checks with the editor.
- **Retime, freeze frame, or group grade.** Review retimed and frozen footage manually. The worklist scans clip grades. Fractional clip ranges are skipped.

## Development

From `face-refinement/`, run `lua tests/worklist-tests.lua`, `lua tests/mock-tests.lua`, and `bash -n install.sh`.

The [integration notes](docs/integration.md) cover Resolve APIs, experimental macOS permissions, and how to reproduce persisted tracking verification. The standalone fallback remains a development prototype.
