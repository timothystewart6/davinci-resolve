"""Read Resolve's selected track and process a reviewed, immutable clip queue."""
from contextlib import contextmanager
from hashlib import sha256
import itertools
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import time

from compression import zstd
HERE = Path(__file__).resolve().parent
shared = runpy.run_path(str(HERE / "run_lab.py"))
FUSCRIPT, ask, locate, shot, until = (shared[name] for name in ("FUSCRIPT", "ask", "locate", "shot", "until"))
ResolveFocusLost = shared["ResolveFocusLost"]
BUSY_RESOLVE = shared["BUSY_RESOLVE"]
read_track = runpy.run_path(str(HERE / "verify-track.py"))["read_track"]
BRIDGE = HERE / "batch-bridge.lua"
COUNTER = itertools.count(1)


def bridge(action, track=None, context=None, clip=None, **arguments):
    env = {
        "ROOT": str(HERE.parent), "ACTION": action,
        "TRACK": "" if track is None else str(track),
    } | {key.upper(): str(value) for key, value in arguments.items()}
    if context:
        env.update(PROJECT_ID=context["projectID"], TIMELINE_ID=context["timelineID"])
    if clip:
        env.update(CLIP_ID=clip["id"], START=str(clip["start"]), END=str(clip["end"]),
                   NODE=str(clip["node"]), LABEL=clip["label"], SOURCE_FIRST=str(clip["sourceFirst"]),
                   SOURCE_LAST=str(clip["sourceLast"]))
    # Read-only calls can be repeated if Resolve is busy and sends no reply.
    # A timed-out write may still be running in Resolve.
    attempts = 3 if action in ("guard", "scan", "accepted-gaps") else 1
    command = [FUSCRIPT, "-l", "lua", BRIDGE]
    environment = os.environ | {f"FACE_REFINEMENT_{key}": value for key, value in env.items()}
    for attempt in range(attempts):
        timed_out = False
        try:
            call = subprocess.run(command, capture_output=True, text=True, timeout=20, env=environment)
            stdout, stderr = call.stdout, call.stderr
        except subprocess.TimeoutExpired as error:
            timed_out = True
            stdout = (error.stdout or b"").decode(errors="replace")
            stderr = (error.stderr or b"").decode(errors="replace")
        issue = next((line.partition(script)[2].partition(": ")[2]
                      for line in (stderr + "\n" + stdout).splitlines()
                      for script in ("batch-bridge.lua:", "Face Refinement Worklist.lua:")
                      if script in line), "")
        if issue:
            raise RuntimeError(issue)
        rows = [line.split("|") for line in stdout.splitlines() if line.startswith("BATCH|")]
        expects_ok = action in ("scan", "guard", "accepted-gaps", "accept-gap", "export")
        complete = rows and (not expects_ok or rows[-1][1] == "ok")
        if not timed_out and not call.returncode and complete:
            return [(row[1], [bytes.fromhex(value).decode() for value in row[2:]]) for row in rows]
        if attempt + 1 == attempts:
            if timed_out:
                message = f"Resolve did not complete {action} within 20 seconds"
                if attempts == 1:
                    raise subprocess.SubprocessError(message) from None
                raise RuntimeError(message) from None
            raise RuntimeError(f"Resolve did not complete {action}")
        time.sleep(0.25)


def scan(track):
    rows = bridge("scan", track)
    project_id, timeline_id, project, timeline = rows[0][1]
    result = {"projectID": project_id, "timelineID": timeline_id, "project": project, "timeline": timeline,
              "track": track, "tracks": [], "clips": []}
    for kind, values in rows[1:]:
        if kind == "track":
            result["tracks"].append({"id": int(values[0]), "label": values[1]})
        elif kind == "clip":
            cid, name, tc, result_text, first, last, node, label, first_source, last_source = values
            result["clips"].append({
                "id": cid, "name": name, "timecode": tc, "detail": result_text, "label": label,
                "state": "failed" if result_text.startswith("Failed") else "skipped" if result_text else "ready",
                "start": float(first), "end": float(last), "node": int(node) if node else None,
                "sourceFirst": int(first_source) if first_source else None,
                "sourceLast": int(last_source) if last_source else None,
            })
    return result


def gaps_in_coverage(frames, clip):
    """Return inclusive missing source ranges without expanding long clips into frame lists."""
    first, last = clip["sourceFirst"], clip["sourceLast"]
    gaps = []
    cursor = first
    for frame in frames:
        if frame < cursor:
            continue
        if frame > last:
            break
        if frame > cursor:
            gaps.append({"first": cursor, "last": frame - 1})
        cursor = frame + 1
    if cursor <= last:
        gaps.append({"first": cursor, "last": last})
    return gaps


def inspect_coverage(path, clip):
    frames = read_track(path, clip["node"])
    gaps = gaps_in_coverage(frames, clip)
    return ("empty" if not frames else "partial" if gaps else "verified"), gaps


def coverage(path, clip):
    return inspect_coverage(path, clip)[0]


@contextmanager
def export_grade(scratch, snapshot, clip):
    prefix = f"batch_{next(COUNTER)}"
    try:
        try:
            bridge("export", snapshot["track"], snapshot, clip, scratch=scratch, prefix=prefix)
        except RuntimeError as error:
            if "temporary Gallery still" in str(error):
                raise ValueError(str(error)) from error
            raise
        paths = list(scratch.glob(f"{prefix}_*.drx"))
        if len(paths) != 1:
            raise RuntimeError("Expected one exported Color grade")
        yield paths[0]
    finally:
        for path in scratch.glob(f"{prefix}_*"):
            path.unlink()


def export_coverage(scratch, snapshot, clip):
    with export_grade(scratch, snapshot, clip) as path:
        try:
            return inspect_coverage(path, clip)
        except (ValueError, zstd.ZstdError) as error:
            raise UnverifiedGrade(str(error)) from error


def acceptance_prefix(snapshot, clip):
    identity = [snapshot[key] for key in ("projectID", "timelineID", "track")]
    identity += [clip[key] for key in ("id", "node", "label", "sourceFirst", "sourceLast")]
    identity += [int(clip["start"]), int(clip["end"])]
    return "face-refinement-gap-v1:" + sha256(json.dumps(identity).encode()).hexdigest() + ":"


def review_gaps(snapshot, clip, state, gaps, selected=None):
    whole_clip = [{"first": clip["sourceFirst"], "last": clip["sourceLast"]}]
    if state != "partial" or gaps == whole_clip:
        if selected is not None:
            raise RuntimeError("Accepting a gap requires verified tracking on part of this clip")
        return gaps, []

    prefix = acceptance_prefix(snapshot, clip)

    def token(gap):
        return f"{prefix}{gap['first']}:{gap['last']}"

    if selected is not None:
        if selected not in gaps:
            raise RuntimeError("The missing range changed. Verify Repair before accepting a gap")
        bridge("accept-gap", snapshot["track"], snapshot, clip, prefix=prefix,
               gap_first=selected["first"], gap_last=selected["last"], token=token(selected))

    markers = bridge("accepted-gaps", snapshot["track"], snapshot, clip, prefix=prefix)
    recorded = {(int(data[0]), int(data[1]), data[2]) for kind, data in markers if kind == "gap"}
    accepted = [gap for gap in gaps if (gap["first"], gap["last"], token(gap)) in recorded]
    if selected is not None and selected not in accepted:
        raise RuntimeError("Resolve did not return the accepted gap marker")
    return [gap for gap in gaps if gap not in accepted], accepted


def accepted_detail(gaps):
    ranges = ", ".join(f"{gap['first']}–{gap['last']}" for gap in gaps)
    return f"Intentionally untracked · source frames {ranges}"


def recovery(snapshot, clip, scratch, action, amount=None, end=None):
    if action in ("open", "seek", "step"):
        arguments = {} if amount is None else {"amount": amount}
        kind, values = bridge(action, snapshot["track"], snapshot, clip, **arguments)[0]
        if kind != action:
            raise RuntimeError("Resolve did not confirm the playhead position")
        timecode, source_frame = values if action == "open" else reversed(values)
        return {"sourceFrame": int(source_frame), "timecode": timecode}
    state, gaps = export_coverage(scratch, snapshot, clip)
    selected = {"first": amount, "last": end} if action == "accept" else None
    gaps, accepted = review_gaps(snapshot, clip, state, gaps, selected)
    return {"gaps": gaps, "accepted": accepted, "detail": accepted_detail(accepted) if accepted else None}


def checkpoint(*, between_clips=False):
    if ask("checkpoint", betweenClips=between_clips).get("stop"):
        raise Stopped()


class Stopped(Exception):
    pass


class TrackDisabled(RuntimeError):
    pass


class TrackPending(RuntimeError):
    pass


class FaceUnconfirmed(RuntimeError):
    pass


class UnverifiedGrade(ValueError):
    pass


def report(scratch, clip, state, detail, gaps=None):
    status = scratch / "status.json"
    pending = status.with_suffix(".next")
    pending.write_text(json.dumps({"id": clip["id"], "state": state, "detail": detail}))
    pending.replace(status)
    ask("clip", id=clip["id"], state=state, message=detail, gaps=gaps)


def backtrack(snapshot, clip, scratch, gap):
    def export():
        return export_coverage(scratch, snapshot, clip)

    def guard(tc):
        bridge("guard", snapshot["track"], snapshot, clip, timecode=tc)

    def sample(frame, reference=False):
        ask("check")
        tc = recovery(snapshot, clip, scratch, "seek", frame)["timecode"]

        def sample_still():
            guard(tc)
            with export_grade(scratch, snapshot, clip) as path:
                return ask("sample-face", path=str(path.with_suffix(".png")), reference=reference)

        observation = until(time.monotonic() + 5, sample_still)
        if observation["faces"] > 1:
            raise RuntimeError(f"Multiple faces at source frame {frame}. Choose the intended face in Color")
        return observation

    ask("check")
    bridge("open", snapshot["track"], snapshot, clip)
    state, raw_gaps = until(time.monotonic() + 12, export)
    gaps, _ = review_gaps(snapshot, clip, state, raw_gaps)
    if gap not in gaps:
        raise RuntimeError("The selected gap changed. Verify Repair to refresh the missing ranges")
    first, last = gap["first"], gap["last"]
    anchors = (first - 9, first - 5)
    if anchors[0] < clip["sourceFirst"] or any(
        other["first"] < first and other["last"] >= anchors[0] for other in raw_gaps
    ):
        raise RuntimeError("A tracked reference section before the gap is required")
    if last - first < 3:
        raise RuntimeError("Use the frame step controls to repair this short gap in Color")
    for anchor in anchors:
        if not sample(anchor, reference=True).get("usable"):
            raise RuntimeError(f"Could not confirm a consistent reference face at source frame {anchor}")

    ask("log", message="Looking for the same face after it leaves view")
    stride = max(4, (last - first + 15) // 16)
    for candidate in range(last, first + 2, -stride):
        if sample(candidate).get("match") and sample(candidate - 3).get("match"):
            break
    else:
        raise RuntimeError("No confident match in the sampled frames. Choose a reference frame in Color")

    if not sample(candidate).get("match"):
        raise RuntimeError("The face match could not be confirmed again")
    tc = recovery(snapshot, clip, scratch, "seek", candidate)["timecode"]
    before = shot()
    mode = locate(before, "clip-mode")
    try:
        detect = locate(before, "detect")
    except RuntimeError:
        if not clip["label"].strip():
            raise RuntimeError(f"Select Color node {clip['node']:02d} before retrying") from None
        node = locate(before, "node-thumbnail", "--label", clip["label"])
        guard(tc)
        ask("click", x=node["x"], y=node["y"])
        before = shot()
        locate(before, "clip-mode")
        detect = locate(before, "detect")
    guard(tc)
    ask("log", message=f"Matched source frame {candidate} · checking Resolve's face selection")
    ask("click", **detect)

    def selected_face():
        after = shot()
        locate(after, "face", "--before", before, "--viewer-right", str(mode["viewer_right"]))
        return after

    confirmed = until(time.monotonic() + 20, selected_face)
    guard(tc)
    ask("log", message="Face selection confirmed · checking the reverse tracking control")
    reverse = locate(confirmed, "track-reverse")
    guard(tc)
    ask("click", **reverse)
    ask("log", message=f"Tracking backward from source frame {candidate} · checking the result")

    previous = None

    def observed():
        nonlocal previous
        state, remaining = export()
        if state == "empty" or any(item["first"] <= candidate - 1 <= item["last"] for item in remaining):
            raise RuntimeError("Resolve has not verified new tracking into the selected gap")
        if remaining != previous:
            previous = remaining
            raise RuntimeError("Waiting for tracking coverage to settle")
        return state, remaining

    state, remaining = until(time.monotonic() + 180, observed, allow_busy_resolve=True)
    unresolved, accepted = review_gaps(snapshot, clip, state, remaining)
    if unresolved:
        report(scratch, clip, "needsRepair", f"Tracked backward from source frame {candidate}. Review remaining gaps", unresolved)
    elif accepted:
        report(scratch, clip, "trackedWithGaps", accepted_detail(accepted))
    else:
        report(scratch, clip, "tracked", "Verified repaired track on all visible frames")
    ask("log", message="Backward tracking verified. Review the result before resuming.")


def reference_frames(first, last, anchor):
    stride = max(1, (last - first + 11) // 12)
    # Look ahead first, then check the earlier portion if the face never returns.
    forward = sorted(set(range(anchor + stride, last + 1, stride)) | {last})
    earlier = range(first, anchor, stride)
    return [frame for frame in itertools.chain(forward, earlier) if frame != anchor]


def reference_controls(snapshot, clip, timecode):
    before = shot()
    mode = locate(before, "clip-mode")
    try:
        detect = locate(before, "detect")
    except RuntimeError:
        if not clip["label"].strip():
            raise FaceUnconfirmed(f"Select Color node {clip['node']:02d} or give it a distinct visible label") from None
        target = locate(before, "node-thumbnail", "--label", clip["label"])
        bridge("guard", snapshot["track"], snapshot, clip, timecode=timecode)
        ask("click", x=target["x"], y=target["y"])
        before = shot()
        mode = locate(before, "clip-mode")
        detect = locate(before, "detect")
    return before, mode, detect


def find_reference_face(snapshot, clip, scratch, timecode, anchor):
    track = snapshot["track"]
    first_source, last_source = clip["sourceFirst"], clip["sourceLast"]
    candidates = [None, *reference_frames(first_source, last_source, anchor)]
    problem = "No unobstructed sample frame was available"
    unconfirmed_edges = (
        "Resolve image state unverified. Expected two edges for one face box;",
        "Resolve image state unverified. Detection edges do not form one face box",
        "Resolve image state unverified. Red detection edges appeared.",
    )

    for index, source_frame in enumerate(candidates, 1):
        checkpoint()
        if source_frame is not None:
            try:
                timecode = recovery(snapshot, clip, scratch, "seek", source_frame)["timecode"]
            except RuntimeError as error:
                if str(error) != "An enabled higher video track covers the requested frame":
                    raise
                continue
            ask("log", message=f"Checking reference {index}/{len(candidates)} · source frame {source_frame}")

        try:
            before, mode, detect = reference_controls(snapshot, clip, timecode)
        except RuntimeError as error:
            if not isinstance(error, FaceUnconfirmed) and not str(error).startswith("Resolve image state unverified."):
                raise
            problem = str(error)
            continue

        def selected_face():
            after = shot()
            viewer = ("--viewer-right", str(mode["viewer_right"]))
            try:
                locate(after, "face", "--before", before, *viewer)
            except RuntimeError as error:
                # Resolve can redraw only part of the box or briefly show the
                # previous frame after a seek. Check the current overlay and
                # face directly when the image difference is inconclusive.
                if not str(error).startswith(unconfirmed_edges):
                    raise
                try:
                    box = locate(after, "face-box", *viewer)
                except RuntimeError as box_error:
                    if str(box_error).startswith("Resolve image state unverified. A red face box is also visible"):
                        raise
                    raise error from None
                bridge("guard", track, snapshot, clip, timecode=timecode)
                if not ask("verify-face-box", path=after, viewer_right=mode["viewer_right"], **box).get("verified"):
                    raise FaceUnconfirmed("The green box did not line up with a single face in the Color viewer")
            return after

        # Retry the starting frame as an editor would, then sample other frames
        # without spending three full attempts on each one.
        for attempt in range(3 if source_frame is None else 1):
            checkpoint()
            if attempt:
                ask("log", message=f"Retrying Detect Faces on the same frame ({attempt + 1}/3)")
                detect = locate(shot(), "detect")
            bridge("guard", track, snapshot, clip, timecode=timecode)
            ask("click", **detect)
            try:
                timeout = 5 if source_frame is None else 4
                confirmed = until(time.monotonic() + timeout, selected_face)
            except RuntimeError as error:
                if not isinstance(error, FaceUnconfirmed) and not str(error).startswith((*unconfirmed_edges,
                    "Resolve image state unverified. A red face box is also visible",
                )):
                    raise
                problem = str(error)
            else:
                return timecode, confirmed
    raise FaceUnconfirmed(problem)


def start_clip_tracking(snapshot, clip, scratch):
    track = snapshot["track"]
    while True:
        if ask("wait-for-focus").get("stop") is True:
            raise Stopped()
        report(scratch, clip, "processing", "Checking the existing track")
        try:
            try:
                tc, anchor = bridge("open", track, snapshot, clip)[0][1]
            except RuntimeError as error:
                reason = str(error)
                if reason == "Selected video track is disabled":
                    raise TrackDisabled(f"Video track V{track} is disabled. Enable it in Resolve, then resume the batch") from error
                if reason == "Selected video clip is disabled":
                    report(scratch, clip, "skipped", reason)
                    return False
                if not reason.startswith("Higher video tracks cover the entire clip."):
                    raise
                report(scratch, clip, "skipped", "Higher video tracks cover the entire clip")
                return False
            try:
                state, gaps = until(time.monotonic() + 12, lambda: export_coverage(scratch, snapshot, clip),
                                    allow_busy_resolve=True)
            except UnverifiedGrade as error:
                report(scratch, clip, "failed", f"Could not verify this clip's existing grade. {error}")
                return False
            if state == "verified":
                report(scratch, clip, "previouslyTracked", "Verified existing track on every visible source frame")
                return False
            if state != "empty":
                gaps, accepted = review_gaps(snapshot, clip, state, gaps)
                if not gaps:
                    report(scratch, clip, "trackedWithGaps", accepted_detail(accepted))
                    return False
                report(scratch, clip, "needsRepair", "Existing track has gaps. Existing landmarks kept", gaps)
                return False

            report(scratch, clip, "processing", "Looking for one clear face")
            try:
                tc, confirmed = find_reference_face(snapshot, clip, scratch, tc, int(anchor))
                checkpoint()
                track_button = locate(confirmed, "track-both")
            except RuntimeError as error:
                if not isinstance(error, FaceUnconfirmed) and not str(error).startswith("Resolve image state unverified."):
                    raise
                report(scratch, clip, "failed", f"Could not prepare tracking. {error}")
                return False
            bridge("guard", track, snapshot, clip, timecode=tc)
            ask("click", **track_button)
            return True
        except ResolveFocusLost:
            # Nothing was posted for the interrupted click. Reopen the clip and
            # check for any saved tracking before trying again with a fresh image.
            continue


def main(snapshot, scratch):
    for clip in snapshot["clips"]:
        if clip["state"] != "ready":
            continue
        checkpoint(between_clips=True)
        try:
            if not start_clip_tracking(snapshot, clip, scratch):
                continue
            report(scratch, clip, "processing", "Tracking · waiting for full frame coverage")
            visible_frames = clip["sourceLast"] - clip["sourceFirst"] + 1
            last_count = None

            def observed():
                nonlocal last_count
                observation = export_coverage(scratch, snapshot, clip)
                if observation[0] == "verified":
                    return observation
                count = visible_frames - sum(gap["last"] - gap["first"] + 1 for gap in observation[1])
                if count != last_count:
                    ask("log", message=f"Resolve is tracking · {count}/{visible_frames} source frames saved")
                    last_count = count
                raise RuntimeError("Tracking has not covered every visible source frame")

            started = time.monotonic()
            try:
                state, gaps = until(started + 180, observed, allow_busy_resolve=True,
                                    busy_deadline=started + max(180, 30 + 0.6 * visible_frames))
            except RuntimeError:
                # Move on only after the project window is available and two
                # fresh stills agree. A busy tracker or unknown grade stops us.
                def settled_coverage():
                    ask("check")
                    return export_coverage(scratch, snapshot, clip)

                try:
                    previous = until(time.monotonic() + 8, settled_coverage, allow_busy_resolve=True)
                    time.sleep(0.8)
                    current = until(time.monotonic() + 8, settled_coverage, allow_busy_resolve=True)
                except RuntimeError as error:
                    if str(error) in BUSY_RESOLVE:
                        raise TrackPending("Resolve is still busy with this clip. Resume when the Color window is ready") from error
                    raise
                if current != previous:
                    raise RuntimeError("Tracking coverage is still changing. Check the active clip in Resolve")
                state, gaps = current
            if state == "partial":
                report(scratch, clip, "needsRepair", "Tracking is incomplete. Existing landmarks kept", gaps)
                continue
            if state == "empty":
                report(scratch, clip, "failed", "Resolve did not save any tracking frames")
                continue
            report(scratch, clip, "tracked", "Verified track on every visible source frame")
        except Stopped:
            report(scratch, clip, "ready", "Stopped before starting tracking on this clip")
            raise
        except (TrackDisabled, TrackPending) as error:
            report(scratch, clip, "ready", str(error))
            raise
        except (RuntimeError, ValueError, OSError, TypeError, zstd.ZstdError, subprocess.SubprocessError) as error:
            report(scratch, clip, "failed", str(error))
            raise
    ask("log", message="Batch complete")


if __name__ == "__main__":
    if sys.argv[1] in ("scan", "repair"):
        try:
            if sys.argv[1] == "scan":
                result = scan(int(sys.argv[2]) if len(sys.argv) > 2 else None)
            else:
                snapshot = json.loads(Path(sys.argv[2]).read_text())
                clip, = snapshot["clips"]
                result = recovery(snapshot, clip, Path(sys.argv[3]), sys.argv[4], *map(int, sys.argv[5:]))
            print(json.dumps(result))
        except (RuntimeError, ValueError, OSError, TypeError, zstd.ZstdError, subprocess.SubprocessError) as error:
            sys.exit(str(error))
    else:
        try:
            snapshot = json.loads(Path(sys.argv[2]).read_text())
            scratch = Path(sys.argv[3])
            if sys.argv[1] == "backtrack":
                clip, = snapshot["clips"]
                first, last = map(int, sys.argv[4:])
                backtrack(snapshot, clip, scratch, {"first": first, "last": last})
            else:
                main(snapshot, scratch)
        except Stopped:
            ask("log", message="Stopped safely")
        except (RuntimeError, ValueError, OSError, TypeError, zstd.ZstdError, subprocess.SubprocessError) as error:
            ask("log", message=f"Batch paused. {error}")
            sys.exit(1)
