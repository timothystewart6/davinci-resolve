# Batch Face Refinement

Batch track clips that already use **AI Face Refinement** in Color. The macOS app skips verified tracks, keeps partial tracks for review, and moves on once Resolve finishes tracking. The manual worklist takes you to each eligible clip and shows its matching layer, node number, and custom label.

## Requirements

- **DaVinci Resolve Studio** in English. Tested on Apple Silicon with Resolve Studio **21.2.1.7** and **21.2.2.9**. The latest screenshots use Resolve Studio 21.2.2.9 on macOS 27.3.
- **Exactly one enabled Color node with AI Face Refinement per clip.** Apply the effect in the clip's Color graph before scanning. Other Color nodes and effects are fine. The scan skips clips that lack a matching node, have multiple matching nodes, or have a single matching node that's disabled.
- **Manual worklist** uses Resolve's built-in scripting and UI Manager.
- **Batch app** requires the Xcode command-line tools, a persistent Keychain code-signing identity, Tesseract, FFmpeg, and macOS Accessibility and Screen Recording permissions. It uses Resolve Studio's bundled Python.

## Get the source

Download and extract the [source ZIP from the main branch](https://github.com/timothystewart6/davinci-resolve/archive/refs/heads/main.zip), or clone the repository. The ZIP contains the installer and source. Run the commands below from the directory that contains `face-refinement/`.

```sh
git clone https://github.com/timothystewart6/davinci-resolve.git
cd davinci-resolve
```

## Install and update the manual worklist

The manual Color worklist uses Resolve's bundled Lua and UI Manager. You can install it directly on macOS without a build, a signing identity, or extra macOS permissions.

```sh
bash face-refinement/install.sh
```

Open **Workspace → Scripts → Face Refinement Worklist** in Resolve. Relaunch Resolve if the entry hasn't appeared.

To update, first run `bash face-refinement/install.sh uninstall` from the source version you originally installed. Then fetch the latest source and run the install command again. To remove the worklist, run the uninstall command and relaunch Resolve.

If the installer reports a different copy, check `~/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/Utility/Face Refinement Worklist.lua`. Move the existing copy somewhere safe before installing the new one.

## Build the native macOS app locally

Install the Xcode command-line tools with `xcode-select --install` if needed. On a standard Apple Silicon Homebrew installation, run `brew install tesseract ffmpeg`. The app looks for `tesseract`, `ffmpeg`, and `ffprobe` in `/opt/homebrew/bin`, `/usr/local/bin`, and `/usr/bin`.

In Keychain Access, use **Certificate Assistant → Create a Certificate** to create a persistent local identity if needed. Choose **Self Signed Root** and **Code Signing**, and keep its private key in your login keychain. From the repository root, replace the placeholder below with that identity's name or fingerprint. The output app path must be new.

```sh
mkdir -p "$HOME/Applications"
FACE_REFINEMENT_SIGNING_IDENTITY='<Keychain identity name or fingerprint>' \
  bash face-refinement/macos/build-probe.sh "$HOME/Applications/Batch Face Refinement.app"
open "$HOME/Applications/Batch Face Refinement.app"
```

Open the app from your Applications folder for future sessions. In **Advanced options**, request **Accessibility** and **Screen Recording**. Allow the app under **System Settings → Privacy & Security** and relaunch it if macOS asks. Use **Check permissions** to confirm both grants.

To update, get the latest source and build to a different filename, such as `$HOME/Applications/Batch Face Refinement New.app`, using the same signing identity. Quit Batch Face Refinement after any active batch finishes or stops. Move the old bundle aside, then rename the new one to **Batch Face Refinement.app** at the original path. Reopen it and check both permissions.

To uninstall, quit the app and move its bundle to the Trash. Remove the manual worklist separately if you installed it. [Manual uninstall](#install-and-update-the-manual-worklist) · [Signing details](docs/integration.md#macos-permissions-and-signing)

## Batch tracking

![Batch Face Refinement after verifying four existing tracks on the demo timeline](docs/batch.jpg)

![DaVinci Resolve's facial landmark overlay on the demo clip with Gaussian Blur enabled](docs/face-tracking.jpg)

The native app scans the selected track automatically. Choose a track, review the clips, and click **Start Batch Tracking**. The batch checks the stored track on each clip before clicking Detect. Complete tracks show as **Previously tracked**. The app keeps partial tracks for review and continues to the next clip.

If the first reference frame doesn't show one clear face, the app retries Detect and samples later frames on the same clip, then checks earlier frames. It uses a limited number of samples so one difficult clip can't hold the whole track indefinitely. A clip with no confirmed face or unverifiable controls goes in the end-of-batch **Report** with its timecode and the reason it was left for review.

When the app confirms one face in Resolve's Color viewer and starts the tracking pass, the status changes from **Looking for one clear face** to **Tracking**. **Tracked** means the app has also verified that Resolve stored the track.

Resolve detects and tracks the face. The batch app uses Apple Vision on your Mac to confirm a face in the Color viewer when needed and compare face samples during gap repair. Those images are processed locally.

- **Pause After Clip** pauses at a clip boundary. **Stop After Clip** prevents further tracking and lets an active track finish verification. Start again to run the remaining ready clips.
- **Retry Failed** checks eligible failures again. Start with the affected clip's Color settings if the report says it couldn't identify the node or controls.
- **Advanced options** contains permission controls and diagnostics. The selected track is remembered. The ETA appears after at least two clips have been tracked during the run.

Before starting, enable **View → Viewer Overlay → Open FX Overlay**, open the Color clip graph and Effects Settings, and leave **Show Overlay** enabled on the effect. Use distinct, readable Color node labels when the effect's settings aren't already open. Keep Resolve in the foreground during tracking. Switch to the batch window to pause or stop at a safe point.

If another app comes to the foreground between clips or before the next tracking input, the batch waits. Click **Continue in Resolve** or bring Resolve to the foreground. The app rechecks the interrupted clip and uses a fresh window capture before sending input.

Native automation was tested with one Color layer. It skips unsupported speed settings, frame-rate mismatches, disabled tracks, and ambiguous nodes. Review complex retimes manually. The app recognizes the forward-and-reverse control from the shapes in Resolve's Color panel. A fresh build needs no local calibration.

### Repair an interrupted track

If Resolve loses the face and leaves missing frames, the app marks the clip **Needs repair** and keeps the partial track once it verifies that the pass has settled. Verification can take about three minutes, with extra time for longer clips while Resolve is busy. If the project window is still busy when the app pauses, wait for Resolve to respond, then use **Resume Batch** to check the queued clip again. Open **Report** when the batch finishes to find clips with gaps and jump to their repair controls.

1. Wait for Resolve to stop tracking. In Color, select the Face Refinement node listed in the repair panel.
2. Pick a missing source range. **Go to Gap** jumps to its first frame. **Step Back** and **Step Forward** move to the next visible frame in that direction, including frames without tracking. They pass over frames hidden by an enabled higher track. Use **Open Clip** to return from a timeline gap or another clip. **Before Gap** and **After Gap** reach the frame on either side of the missing range.
   **Find Face and Track Backward** uses a tracked section before the gap to look for one visually matching face later in the selected range. Keep Resolve in the foreground while it looks and tracks. The app pauses after the reverse pass so you can check the overlay and review the remaining gaps. Use the manual controls when the match or Resolve's tracking controls can't be confirmed.
3. Correct the face in Color as needed. Use Resolve's forward or reverse tracking controls to work into the gap from a frame with a usable face.
4. Click **Verify Repair** to refresh the coverage. If the face is out of view for the selected range, click **Mark [range] Intentionally Untracked**. Use **Resume Batch** if you still have ready clips. **Skip Clip** sets aside the entire clip for later.

An accepted range is stored as a yellow **Face Refinement · Intentionally untracked** marker on the Resolve timeline. Save the Resolve project to keep it. The batch checks the marker and current tracking coverage before showing **Tracked with accepted gaps**. Delete that marker in Resolve to review the range again. If a marker already starts on the same frame, move it before accepting the range.

The repair controls move the playhead and read tracking data. Face selection and corrections happen in Resolve. Resolve's own tracking controls can update landmarks on frames that were already tracked, so review the overlay on both sides of a gap after backtracking. Coverage verification checks for saved landmarks at each frame.

## Track review

1. Choose a video track and click **Scan track**. The report lists clips in timeline order. Other effects and custom node labels are fine. Clips with no Face Refinement effect, multiple matches, or a disabled matching node are skipped.
2. Click **Open next clip**. The worklist goes to the midpoint or the nearest frame that an enabled higher track doesn't cover. Click the reported Color node and confirm **AI Face Refinement** in Effects Settings.
3. For an untracked clip, click **Detect Faces in Frame**. If there's exactly one intended face, click **Track Forward then Reverse**. Inspect the track at the beginning, middle, and end.
4. Click **Mark verified**, **Skip clip**, or **Mark failed and pause**. Closing the window prints the report to **Workspace → Console**. To resume, rescan the track and enter the first unfinished row under **Start at report row**.

## Troubleshooting

- **A different node is selected.** Click the layer and node listed by the worklist. Resolve can keep a different node active when the clip changes.
- **The whole clip is covered.** The worklist pauses. Open the intended clip manually and confirm it in Color before continuing.
- **Tracking state is uncertain.** Skip the clip or mark it failed. The manual worklist leaves detection, tracking, and existing-track checks with the editor.
- **The native app stops before tracking.** Confirm that Resolve is in the foreground, the Color graph is in **Clip** mode, and the effect settings show **AI Face Refinement**. Make sure the full tracking-control row is visible. If the app still can't verify the controls, track the clip in Color and rescan to pick up the saved result.
- **Retime, freeze frame, or group grade.** Review retimed and frozen footage manually. The worklist scans clip grades. Fractional clip ranges are skipped.

## Development

Run the Lua, Python, and shell checks listed in the [repository guide](../AGENTS.md#checks) from `face-refinement/`. The Python tests use Python 3.14 or later.

The [integration notes](docs/integration.md) cover Resolve APIs, signing, and tests for tracking coverage and recovery.
