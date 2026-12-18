# Integration notes

Tested locally on Apple Silicon with Resolve Studio **21.2.1.7** and **21.2.2.9**. The installed scripting references are under `Developer/Scripting/README.md` and `DaVinciResolveScript.pyi` in Resolve's application support directory.

- In a disposable 24 fps timeline, the two V1 clips occupied timeline frame ranges `[86400,86441)` and `[86441,86488)`. The Lua script skipped the first clip, which initially had no effect, and opened the second at `01:00:02:16`. `GetCurrentVideoItem():GetUniqueId()` matched the candidate. The live API returned a `__flags` key in list tables, so the script walks their numeric entries.
- `TimelineItem:GetNodeGraph(layer)` and `Graph:GetToolsInNode(index)` exposed the applied effect as `OFX: Face Refinement`. The Color graph API inspected in this build exposes neither selection of the active node nor Face Refinement push buttons, face count, per-frame coverage, or completion. The Accessibility tree showed the Effects Settings tab but omitted the visible Detect and tracking controls. The Fusion tool registry also lacked Face Refinement.
- The Color UI detected one face at `01:00:02:16`. Clicking **Track Forward then Reverse** changed the overlay from a detection rectangle to tracked facial landmarks. After saving, closing, reopening the test project, and switching clips, the landmarks were visible on the first and last frames of the tracked clip at `01:00:01:17` and `01:00:03:15`.
- Exported Color still grades for the same clip had a 419-byte first DRX body after detection, 12,743 bytes after tracking, and 12,767 bytes after reopening. This is an observation about one test clip. The payload changed across the reopen and still exports include other grade data, so the worklist doesn't use payload size or equality as a tracking test.
- Launched the installed Lua window through Workspace → Scripts and verified track scanning, counts, midpoint navigation, and operator confirmation. After adding a Face Refinement node to the first lab clip, both V1 candidates opened sequentially at `01:00:00:20` and `01:00:02:16`. A later test with a V2 clip over the second midpoint confirmed that the inventories stayed separate and activation stopped at the overlap. The live API could still report V1 as the current item at that midpoint, so the script checks for higher-track coverage independently.
- Tested a two-node clip with Face Refinement on node 01 labeled `Skin Pass` and Gaussian Blur on node 02 labeled `Face Refinement`. With node 02 selected, switched clips and returned through the installed worklist. It reported layer 1, node 01, `Skin Pass` while Color's Settings panel still showed Gaussian Blur. This reproduces the need to click the reported node. The local Color menu offered Previous and Next Node, which are relative to the current selection. Lua has no verified way to read that selection or jump to a node by index.

The worklist release uses operator confirmation for tracking. The later experiment below evaluates independent dispatch and persisted verification.


## macOS fallback experiment

On Resolve Studio 21.2.1.7 with macOS 27.2.1, the disposable mixed-grade clip used Face Refinement on node 01 labeled `Skin Pass` and Gaussian Blur on node 02 labeled `Face Refinement`. After using the native Color menu to select node 02, the experiment used macOS desktop automation to capture the Resolve window. Tesseract located the unique `Skin Pass` label, and a click below its text bounds selected node 01. A cropped, enlarged Effects Settings image produced an exact OCR match for `Detect Faces In Frame` next to the Face Refinement header. Clicking that match produced one green face box. The Track Forward then Reverse icon was identified visually and clicked once.

The disposable clip appeared on the timeline at `[86400, 86441)` after trimming its source. Its Color still export before Detect contained no serialized detections. After Track, the Face Refinement node's `detectionsSerialized` parameter contained 41 distinct landmark records at source frames 3 through 43 inclusive. The same coverage survived saving, closing, and reopening the project. The Gaussian Blur node was excluded by the effect identifier. This qualifies one tracked clip through the development interface. It doesn't qualify independent UI driving, automated face-count checks, or three-clip unattended execution.

### Read-only check of an exported grade

In Resolve Studio 21.2.1.7, grab a Color still for the disposable clip and export it as DRX. Run `macos/verify-track.py` using Resolve's bundled Python or Python 3.14 or later. It reads the exact build's encoded per-node tracking data. It rejects an incorrect node, multiple Face Refinement effects, malformed records, or incomplete requested coverage. Supply an inclusive range of source frames.

```sh
python3 macos/verify-track.py before.drx --node 1 --untracked
python3 macos/verify-track.py after.drx --node 1 --source-range 3 43
python3 macos/verify-track.py reopened.drx --node 1 --source-range 3 43
```

The verifier reads the file without changing the project. The gallery exports used to obtain the files were made only in the disposable project. The verifier checks the grade structure and Face Refinement serialization version independently of the Resolve build number. An unsupported format fails verification.

### macOS permissions and signing

Build the probe using a persistent Code Signing identity in Keychain. Use the same certificate and bundle identifier for rebuilds. The build script rejects ad hoc signing. The local qualification used a dedicated self-signed Code Signing certificate in the login keychain. Its private key stayed in Keychain after import. This is a development configuration. For distribution, use the appropriate Apple-issued identity and notarization. [Apple's code signing requirements](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements/)

```sh
FACE_REFINEMENT_SIGNING_IDENTITY='<Keychain identity name or fingerprint>' \
  FACE_REFINEMENT_BUILD_NUMBER=1 \
  bash macos/build-probe.sh '/absolute/path/Face Refinement Probe (Signed).app'
```

Open **Face Refinement Probe (Signed)** and grant it Accessibility and Screen Recording once. Build the next version to a new path, then quit the probe and replace the installed bundle. The signed bundle uses a separate identifier from the original ad hoc probe. Builds 1 and 2 had different code hashes and the same certificate-backed designated requirement. Build 2 retained both grants after replacing build 1 at the same path. Build 3 also ran with those grants.

The earlier probe's **Inspect Resolve** reported 2,000 Accessibility elements, zero actionable Detect or Track buttons, and a 3840 × 2160 Resolve window capture. The separate three-clip runner used Tesseract, FFmpeg, and Resolve's bundled Python. It sent input only to the verified disposable Resolve window and kept stills and captures in private scratch space while running. Use **View → Viewer Overlay → Open FX Overlay** in the test project, and leave **Show Overlay** enabled on each node. The qualification build used `FACE_REFINEMENT_LAB_GLYPH` to bundle a local 19 × 19 grayscale sample of the verified tracking glyph. Keep the calibration outside Git. The manual worklist runs without the signed app.

### Three-clip qualification fixture

In the disposable project, create a timeline named `Unattended Batch Lab` with three short V1 items at the source frame rate. Apply the clean test grade containing only Face Refinement on node 01 and an unrelated Gaussian Blur on node 02. Give the first nodes visible labels `Skin 1`, `Skin 2`, and `Skin 3`. These short labels fit at the default Color graph zoom. The image recognizer refuses unreadable or ambiguous labels. The lab fixture used source ranges 3–31, 4–35, and 9–44 inclusive at 24 fps. Baseline DRX exports verified no persisted track on any of the three clip nodes. In the imported grades, Resolve assigned internal node IDs 3 and 4 while retaining Color indices 1 and 2. The verifier checks the Color index.

### Three-clip results

In one uninterrupted development-driver run, the disposable clips were processed in V1 order. The driver computed click targets using the Resolve screenshots, confirmed the effect header and Detect label, required one new face box, matched the two-arrow tracking glyph against an observed private reference, and checked the full clip grade before advancing. No manual interaction occurred between the three clips. After saving, closing, and reopening the project, a fresh export per clip verified the results again.

| Clip | Source frames, inclusive | Verified before advancing | Verified after reopen |
| --- | --- | --- | --- |
| 1 | 3–31 | 29 | 29 |
| 2 | 4–35 | 32 | 32 |
| 3 | 9–44 | 36 | 36 |

Earlier attempts stopped before tracking when Resolve had the Qualifier viewer overlay active and when OCR and detection edge segmentation were uncertain. The final development run used **View → Viewer Overlay → Open FX Overlay** and the effect's **Show Overlay** setting. The detector also rejects a frame without a new box and the wrong Effects Settings panel.

The original probe used ad hoc signing. macOS showed its grants as enabled while the access log recorded a code-requirement mismatch for the rebuilt binary. The certificate-backed identifier above fixed that. Early signed runs showed that Resolve can temporarily focus its tracking progress window and that a project load can lag behind Close Project. The worker now waits without sending input during progress and uses separate save, close, and load operations.

On 2026-12-14, signed build 3 completed a fresh standalone three-clip run without the development desktop driver. The app verified the tracks after reopening the project and reported completion. Resolve was then quit through its application menu and relaunched as a new process. Opening the same disposable project and exporting fresh grades still yielded 29, 32, and 36 records for the ranges in the table. One export initially returned false while the relaunched viewer was settling. A new export after the same clip was ready passed. No tracking action was reissued. The lab probe remains separate from the installed manual worklist.


### Reference frame selection

The development worklist merges cover from all enabled higher tracks and picks the nearest uncovered whole frame to the midpoint. It still verifies Resolve's current item after seeking. In the two-track lab, it navigated to `01:00:03:02` when V2 covered the second V1 clip's midpoint. Fully covered clips are rejected, and fractional boundaries on higher clips are rounded outward.

### Interface direction

The supplied concept already covers the intended track picker, clip list, progress view, advanced disclosure, and batch controls. Fusion UI Manager is sufficient for the compact, dependency-free manual worklist. A standalone SwiftUI interface can own the macOS permission identity and run a worker alongside Resolve. The Lua discovery and navigation remain separate from the interface. Add batch controls once the worker can report verified outcomes and safely stop between clips.


## Active-timeline batch verification

The signed native app resolves the active project and timeline by their IDs and scans one selected video track at a time. It uses the manual worklist's Color discovery and reference-frame navigation and rechecks the clip ID, timeline and source bounds, node index and label, and track before input. The app holds the snapshot for the queue. It exports one temporary Color still as needed and deletes only the still it grabbed. The app never saves or closes the active project as part of an editor batch.

The duplicate timeline `Editor Batch Review` used unrelated Gaussian Blur nodes alongside Face Refinement. The UI listed four interviews on V1 and two cutaways on V2 when switching tracks. V1 processed three existing clips as **Previously tracked** and tracked a fourth, `Beauty 1`, with full source coverage from frames 5 through 42. A V2 run tracked its initial two clips independently. For the stop test, two fresh clips were appended to V2 only. The app skipped the two verified tracks and started `Stop A`. **Stop After Clip** was requested after the worker dispatched tracking. The UI reported **Stopped safely** at three of four. Fresh exports independently confirmed 41 frame records on `Stop A` and no persisted track on `Stop B`. The test ran on the duplicate, while the source timeline retained its three original clips.

The Batch UI screenshot shows the stopped state. Image recognition in these earlier tests used the local lab glyph calibration, a readable node label when selection needed to change, and Resolve's English Color interface. The older uncalibrated path depended on a tooltip that wasn't consistently visible in the captured window. A failed screen, identity, dialog, frame range, or verification check prevents blind retries or advancement to another clip.

## Interrupted tracking recovery

On 2026-12-14, the signed app was tested on a separate two-clip disposable timeline in Resolve Studio 21.2.1.7. Each clip had one Face Refinement node and a separate Gaussian Blur node. To reproduce the partial result, open the first clip at its midpoint and use Detect followed by **Track Forward** only. The first clip covered source frames 7–45 at 24 fps. Its partial export had a gap at source frames 7–25.

The batch paused at **Needs repair**, listed the gap, and left the second clip ready. **Verify Repair** rejected the partial grade. **Go to Gap** reached source frame 7 at `01:00:00:00`. **Step Forward** and **Step Back** moved to frame 8 and back to frame 7. **After Gap** jumped to frame 26 at `01:00:00:19`. From there, **Track Reverse** in Resolve filled the gap. **Verify Repair** accepted 39 frames and made batch continuation available.

The first continuation attempt without a glyph calibration stopped on the second clip when the recognizer couldn't verify the tracking tooltip. With the local calibration, a fresh standalone run skipped the repaired first clip and completed the second. After saving, closing, and reopening the disposable project, new DRX exports verified 39 records on source frames 7–45 and 37 records on source frames 9–45. On the repaired clip, the only Face Refinement parameter differences from the clean imported grade were `colorModelSerialized`, `detectionsSerialized`, and `doTracking`. The other Face Refinement parameters and plug-in fields compared equal.

The first live test used a deliberate forward-only track to create a reproducible gap. The Python regression test simulates incomplete coverage after the batch dispatches tracking and confirms that it pauses before opening another clip. Frame verification confirms landmark records exist. Face identity and landmark quality require overlay review.

### Face exits and reenters the frame

The signed build 8 test used a duplicate of the disposable recovery timeline in Resolve Studio 21.2.1.7. On a separate V2 track, a 118-frame clip at 24 fps showed one face. The test media moved the original shot offscreen and back, with the image fully absent during the middle of the clip. A second untracked clip on V2 served as a check that the queue held its position.

The initial automatic input attempts stopped on focus, overlay, and input-obstruction checks. With **Open FX Overlay** active, using Detect and **Track Forward then Reverse** directly in Color produced records on frames 0–63. The batch then opened this partial track, reported missing source frames 64–117, and left the next clip ready. **Go to Gap** reached frame 64. After jumping to the reappearance and checking the face, Detect and **Track Reverse** from source frame 117 produced records on frames 91–117. **Verify Repair** reported the remaining gap at frames 64–90 and kept batch continuation disabled. An independent export verified the second clip still had zero records.

After saving, quitting Resolve, relaunching it in a new process, and reopening the same project and duplicate timeline, a fresh export showed the same 91 records and gap. The landmark records and Face Refinement parameters matched the post-repair export byte for byte. Resolve's reverse pass retained all 64 earlier frame records and changed the landmark coordinates in 60 of them. The only Face Refinement parameter changed by that pass was `detectionsSerialized`. The controls used during repair kept the appearance settings intact.

### Intentionally untracked ranges

The signed build 10 test reopened the same duplicate on V2. **Mark 64–90 Intentionally Untracked** wrote a 27-frame yellow timeline marker and showed **Tracked with accepted gaps**. **Resume Batch** advanced to the following clip and tracked all 37 of its frames. The accepted clip stayed in the worklist and kept its tracking on 0–63 and 91–117.

The worker checks an accepted range against fresh DRX data. The marker's position, duration, and custom data must match the exact missing range on the same project, timeline, clip, track, node, and clip bounds. A different marker at the same start is preserved. A completely untracked clip cannot be accepted this way.

After saving and fully restarting Resolve, a fresh export confirmed the two tracked sections, the accepted marker, and the 37 records on the next clip. All 91 landmark records and Face Refinement parameters of the accepted clip matched the export from before acceptance. A fresh batch scan and verification on the reopened project recognized the accepted range and the following clip's existing track.

### Finding the face again

**Find Face and Track Backward** operates on one gap at a time. It compares two rendered, tracked reference frames before the gap with samples in the missing range. It requires a single face in each reference and two nearby matching frames before using a late frame as the reverse-tracking starting point. macOS Vision compares face crops locally. Strong pose changes, multiple faces, or short reappearances between sampled frames may require manual repair.

The app checks for one new face box in Resolve and confirms the left-pointing tracking control before sending reverse input. This uses the verified English Color panel and the expected pair of direction glyphs. The app then checks saved landmarks and waits for review. The app leaves the next clip and the acceptance markers alone. Resolve's reverse pass can update earlier landmark positions.

The signed build 16 test used the same duplicate timeline and a fresh V3 copy of the face-exit clip. A forward-then-reverse pass started in Resolve produced the initial 0–63 track. From the repair panel, the app compared tracked source frames 55 and 59 with source frames 114 and 117, selected 117, and ran Detect and Track Reverse without manual tracking input. It paused on the remaining 64–90 gap with **Resume Batch** disabled. An independent export confirmed tracks on 0–63 and 91–117 and zero records on the next V3 clip. The project was saved with the gap pending review. The earlier accepted V2 test was kept intact.

Trials during other desktop activity stopped before input when Resolve lost focus. The live retry completed while Resolve stayed in the foreground. Regression tests also check the rejection of multiple faces and a glyph pointing in the wrong direction.

The V3 follow-up accepted source frames 64–90 and resumed the batch from the repair panel. The next clip, `Holdback`, completed on source frames 9–45. After quitting Resolve and reopening the duplicate timeline in a new process, a fresh export confirmed the 27-frame acceptance marker and both tracks. The Face Refinement data on each clip matched its export from before the restart byte for byte. On `Face Return`, the data also matched the export from before the gap was accepted. A fresh run classified the first clip as **Tracked with accepted gaps**, the next as **Previously tracked**, and completed the queue.

### Fresh build without calibration

The forward-and-reverse action now checks the two opposed arrows in the Face Refinement tracking row and verifies the separate left and right tracking controls on either side. It uses the same screenshot that confirmed the single green face box. The old tooltip and optional local glyph sample have been removed from the runtime and build.

A fresh signed build with no calibration file processed three initially untracked V1 clips on a disposable timeline in Resolve Studio 21.2.1.7. Each clip had a different Face Refinement node label and a separate Gaussian Blur node. With Resolve in the foreground, the app processed all three from a single **Start Batch Tracking** action. The initial attempts while other desktop windows obscured Resolve stopped at the normal input guard.

| Clip | Source frames, inclusive | Records after the batch | Records after a full Resolve restart |
| --- | --- | --- | --- |
| Soft Skin | 3–31 | 29 | 29 |
| Interview | 4–35 | 32 | 32 |
| Beauty Pass | 9–44 | 36 | 36 |

Both sets of counts came from fresh Color DRX exports. Regression tests also reject a single arrow and two arrows pointing in the same direction.

### Detect-only grades

A Resolve Studio 21.2.1.7 export can store a valid reference face in `detectionsSerialized` with zero frame records. The batch treats that specific layout as untracked. A still with one timestamped landmark record remains partial and stops for review. Unsupported reference layouts still fail verification.

This was checked against two real Color exports and synthetic regression fixtures. The first export had a reference face only and the second had a reference face plus one tracked frame. The verifier classified them as untracked and partial respectively. The production timeline was left unchanged.

### Alternate references on untracked clips

If Detect can't confirm a single face at the chosen reference frame, the batch can try two other frames within the same clip. Each seek still checks the selected clip and upper-track coverage. A single changed green edge can confirm a face box only when both sides and its matching horizontal edge are visible. A new red detection edge still requires review.

A locally bounded Resolve Studio 21.2.1.7 run tested three initially untracked clips. The first tracked all 120 frames. The second paused on the original face-box check and tracked all 115 frames after the alternate-reference and rectangle changes. The third produced an ambiguous detection and kept all 19 frames untracked. Fresh DRX exports confirmed those counts.

### Foreground changes during a batch

On Resolve Studio 21.2.1.7, a read-only test on two verified clips switched focus to Finder after checking the first clip. The batch showed its foreground pause, kept the second clip ready, and completed after Resolve returned to the foreground. Both clips were reported as previously tracked. No tracking input was sent.

Tests simulate a foreground change after the batch has located the tracking button. The next attempt reopens the same clip, rechecks coverage, and locates the control on a fresh image. A stop request while waiting returns before opening another clip.

### Longer Color handoff test

A bounded seven-clip run on Resolve Studio 21.2.1.7 exercised consecutive V4 clips with no tracking records at baseline. A preceding clip with one record was excluded from the queue and still had one record afterward. Color stayed open between clips. When focus moved away, the app waited and resumed the same clip after Resolve was brought forward.

Fresh DRX exports showed two fully tracked clips with 273 and 245 records, four clips still untracked after ambiguous face detections, and a partial clip with 127 of 383 records. The ambiguous clips were deferred manually within the bounded test. The final clip had a guard call return without a reply. The next run recognized the partial track and preserved it. An independent read-only pass successfully opened and exported the eight clips in order.

The packaged fix keeps Color open across seeks, waits briefly for a missing project window to return, and retries a read-only guard that returns no reply. It stops on an explicit clip or timecode mismatch. Regression tests cover both the missing-reply retry and explicit errors reported by the Color worklist.

The Detect retry keeps the initial screenshot as the comparison baseline for up to three clicks at the same playhead position. It locates the control again and verifies the same clip and timecode before each retry. A mocked ambiguous result confirms the retry limit and verifies that the engine stays on the same frame until it exhausts those attempts.

A bounded follow-up on Resolve Studio 21.2.1.7 processed two clips that had previously stopped on face ambiguity. Both had no stored tracking before the run. New exports showed 231 of 231 and 41 of 41 tracked frames. Both passed detection on the first attempt in that run, so live recovery after a failed Detect click remains unobserved.

### Unattended detection and clip deferral

The reference search retries Detect on the original frame, samples later frames through the end of the clip, then samples earlier ones. It checks clip identity and upper-track coverage before sending input. Each candidate must produce one green face box in the Color viewer. If the difference between the two captures is inconclusive, the verifier requires a complete green rectangle and one overlapping face in the current Color viewer capture. A visibly red face box rejects the candidate. The fallback uses local Apple Vision and doesn't export a separate Gallery still.

A signed build 26 test on Resolve Studio 21.2.1.7 used a six-clip disposable timeline. Fresh DRX exports confirmed all six started with zero tracking records. The app passed the five-frame blank clip as **Failed** without sending Track, then automatically tracked the following two clips. An attempt on the late-face fixture paused when the Resolve scripting bridge failed to reply within 20 seconds.

After disabling a separate heavy blur on the disposable late-face clip, **Retry Failed** searched past the opening black frames and started tracking. The app kept the partial track and marked it **Needs repair**. **Resume Batch** then tracked the remaining ready clip with the partial track still pending. The report listed the blank and late-face clips. Fresh exports verified four complete tracks with 29, 32, 36, and 29 records. The late-face clip had records on source frames 50–97 and none on 0–49, and the blank clip still had zero. These exports were checked in the same Resolve session. Automated tests cover candidate ordering, Detect retry limits, and continued processing after an unconfirmed face or stable partial track.

### Visible face box during retries

Build 27 replayed a reported picture-in-picture false skip from Resolve Studio 21.2.1.7. Comparing the same viewer image before and after Detect produced no changed green edges. The updated fallback accepted its stationary green rectangle with one overlapping face. Nine other captures with a visible box from the same session passed the fallback. A saved blank frame failed face confirmation. Regression tests also cover partial redraws and reject a second red box. These checks replayed captures locally and sent no tracking input.

An eight-clip V4 run used the signed build 27 executable and engine on a duplicate timeline. Four complete existing tracks and two partial tracks received zero Detect or Track input. Fresh exports verified the same counts of 41, 455, 61, and 206 records for the complete tracks, and 13 and 127 for the partial tracks. The two untracked clips finished with all 436 and 257 frame records. The reported screenshot corresponded to the 436-frame clip. It passed after the app accepted a stationary green box at a later sample.

Build 27 also advanced past three earlier green-only frames on that clip. At each seek, the pre-Detect capture still showed the previous frame. Comparing two different frames yielded red pixel changes and bypassed the green-box fallback. Build 28 uses the current capture for that case and requires both the green box and the overlapping face, with no visible red box. Replaying the three actual capture pairs accepted all three and continued to reject the capture with a visible red box. The replay called the batch worker and local Vision with native input disabled.

In a separate single-clip live run on a fresh duplicate, build 28 sent Track at the first of those green-only frames, after two alternate samples. Build 27 had sent Track after five alternate samples. A fresh DRX export for build 28 showed 141 of 436 frames, and the app marked the clip **Needs repair**. The different reference frame changed the native tracking outcome. Starting Track successfully and verifying complete saved coverage remain separate checks.

### Resolve Studio 21.2.2.9 update

Build 28 rejected the updated Resolve build before listing video tracks. Build 29 discovered all five video tracks and listed 149 clips on V4 through the bundled worker. It accepted new DRX exports marked `DbAppVer="21.2.2.0009"` using the existing Face Refinement 3.0 format checks.

On a duplicate timeline, the batch worker inspected nine consecutive V4 clips with screen capture and input disabled. Fresh exports verified seven complete tracks with 41, 455, 61, 206, 436, 257, and 374 records. The other two clips retained partial coverage of 13 of 327 and 127 of 383 frames. The queue reached **Batch complete**. An additional clip failed the reference-frame guard once in a separate export pass. Three later seeks to that clip held the expected timecode through all checks. The original timeline, page, and playhead were restored.

Regression tests exercise a read-only guard timeout followed by a valid response, an incomplete scan followed by a complete scan, and immediate failure on a reported mismatch or timed-out Gallery export. This update test did not start new tracking or reopen Resolve to check saved results.

### Repair navigation and disabled video tracks

On Resolve Studio 21.2.2.9, the bridge intermittently read the previous playhead immediately after a seek into a missing source range. Build 30 waits up to one second for both the requested timecode and the intended clip after a single seek. A mismatched clip or timecode still blocks further input.

On a duplicate timeline, the signed build's worker stepped forward six frames from tracked coverage into a missing range, then back one frame. With the playhead in a V4 timeline gap, Step Forward left the playhead in place and Open Clip returned to the repair clip. Scanning disabled V4 marked its clips skipped. Disabling V4 after scanning paused the batch and kept the queued clip ready. After re-enabling V4, a fresh DRX export confirmed that coverage was unchanged. The original timeline and playhead were restored. The test sent no tracking input.

### Full V4 run on Resolve Studio 21.2.2.9

The duplicate timeline had 154 V4 items, including 131 eligible clips. Build 30 stopped during reference search on eligible clip 70. Resolve showed a green and a red rectangle in the picture-in-picture viewer. When independent face confirmation timed out, the observation loop converted the clip-level failure into a batch-wide error.

Build 31 preserved the clip-level failure, tried later references on the same clip, and started native tracking on its 838-frame range. The app reached its three-minute observation limit while Resolve still had no accessible focused project window. Once Resolve responded again, a fresh export verified all 838 records.

Build 32 extends observation for longer clips while Resolve's project window remains busy. If the window still can't be verified at the end, the batch keeps the clip ready to resume and sends no further input. Regression tests cover the face-confirmation timeout, the longer busy window, and retention of the queued clip. The shared visibility check also lets the repair controls step across a span covered by a higher track in either direction. It still confirms the destination clip before reporting success.

Build 32 verified the 838-frame track and advanced through clip 71. The operator requested a stop during clip 72. The worker exited with a broken pipe, and a fresh export from the duplicate confirmed partial coverage of 82 of 162 frames on that clip. The rest of the queue remains unverified.

### Documentation demo

The screenshots use Resolve Studio 21.2.2.9 on Apple Silicon with macOS 27.3. Build 32 processed all four V1 clips on the disposable demo timeline and reported **Batch complete** with four **Tracked** results. The Color viewer screenshot shows the tracking overlay with the separate Gaussian Blur node enabled. The manual worklist screenshot shows the same four clips after a fresh scan.
