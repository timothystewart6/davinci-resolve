"""Drive the three-clip disposable fixture through the Swift window bridge."""
import json
import os
from pathlib import Path
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
FUSCRIPT = Path("/Applications/DaVinci Resolve/DaVinci Resolve.app/Contents/Libraries/Fusion/fuscript")
BUSY_RESOLVE = {
    "Resolve has no focused project window",
    "Resolve left the disposable project or opened a dialog",
    "Resolve changed windows or opened a dialog",
}


class ResolveFocusLost(Exception):
    """The bridge lost foreground focus before it captured a frame or sent input."""


def ask(operation, **arguments):
    print(json.dumps({"operation": operation, **arguments}), flush=True)
    result = json.loads(sys.stdin.readline())
    if result.get("focusLost"):
        raise ResolveFocusLost()
    if "error" in result:
        raise RuntimeError(result["error"])
    return result


def log(message):
    ask("log", message=message)


def run(*command):
    result = subprocess.run(command, capture_output=True, text=True, timeout=30)
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or result.stdout.strip() or "Helper exited with an error")
    return result.stdout


def bridge(action, clip, scratch, prefix="", timecode="", project=""):
    environment = os.environ | {
        "FACE_REFINEMENT_ROOT": str(HERE.parent),
        "FACE_REFINEMENT_CLIP": str(clip),
        "FACE_REFINEMENT_ACTION": action,
        "FACE_REFINEMENT_SCRATCH": str(scratch),
        "FACE_REFINEMENT_PREFIX": prefix,
        "FACE_REFINEMENT_TIMECODE": timecode,
        "FACE_REFINEMENT_PROJECT": project,
    }
    call = subprocess.run([FUSCRIPT, "-l", "lua", HERE / "lab-bridge.lua"],
                          env=environment, capture_output=True, text=True, timeout=30)
    lines = [line for line in call.stdout.splitlines() if line.startswith("LAB ")]
    if call.returncode or len(lines) != 1:
        message = next((line.split("lab-bridge.lua:", 1)[1].partition(": ")[2]
                        for line in (call.stderr + "\n" + call.stdout).splitlines()
                        if "lab-bridge.lua:" in line), "")
        raise RuntimeError(f"Resolve {action} for clip {clip} failed. {message}".strip())
    return lines[0].split()[1:]


def export(scratch, stage, clip):
    prefix = f"lab_{stage}_{clip}"
    bridge("export", clip, scratch, prefix)
    exports = list(scratch.glob(f"{prefix}_*.drx"))
    if len(exports) != 1:
        raise RuntimeError("Expected one exported grade")
    return exports[0]


def verify(path, node, bounds=None):
    flags = ["--untracked"] if bounds is None else ["--source-range", *bounds]
    run(sys.executable, HERE / "verify-track.py", path, "--node", node, *flags)


def still_when_ready(scratch, stage, clip):
    attempt = 0

    def export_once():
        nonlocal attempt
        attempt += 1
        suffix = chr(97 + attempt // 26) + chr(97 + attempt % 26)
        return export(scratch, stage + suffix, clip)

    return until(time.monotonic() + 10, export_once)


def locate(screenshot, action, *flags):
    return json.loads(run(sys.executable, HERE / "locate-ui.py", screenshot, action, *flags))


def shot():
    return ask("capture")["path"]


def until(deadline, check, *, allow_busy_resolve=False, busy_deadline=None):
    last_failure = None
    waiting_for_resolve = False
    while time.monotonic() < (busy_deadline if waiting_for_resolve and busy_deadline is not None else deadline):
        try:
            ask("check")
        except RuntimeError as error:
            if not allow_busy_resolve or str(error) not in BUSY_RESOLVE:
                raise
            last_failure = error
            waiting_for_resolve = True
            time.sleep(0.35)
            continue
        waiting_for_resolve = False
        try:
            return check()
        except RuntimeError as error:
            last_failure = error
        time.sleep(0.35)
    if last_failure is not None:
        raise last_failure
    raise RuntimeError("Observation timed out")


def main(scratch):
    sources = {}
    for clip in range(1, 4):
        ask("check")
        timecode, node, first, last = bridge("open", clip, scratch)
        sources[clip] = node, (first, last)
        log(f"Clip {clip} of 3 at {timecode} · checking for existing tracking")
        verify(still_when_ready(scratch, "before", clip), node)

        label = f"Skin {clip}"
        target = until(time.monotonic() + 12, lambda: locate(shot(), "node-thumbnail", "--label", label))
        bridge("guard", clip, scratch, timecode=timecode)
        ask("click", x=target["x"], y=target["y"])
        before = shot()
        detect = locate(before, "detect")
        bridge("guard", clip, scratch, timecode=timecode)
        ask("click", **detect)

        def selected_face():
            after = shot()
            locate(after, "face", "--before", before, "--viewer-right", str(target["viewer_right"]))
            return after

        confirmed = until(time.monotonic() + 20, selected_face)
        track = locate(confirmed, "track-both")
        bridge("guard", clip, scratch, timecode=timecode)
        ask("click", **track)
        log(f"Clip {clip} of 3 · waiting for complete track coverage")

        # Each distinct export is tested independently. A partial export
        # can never permit advancing, and a failed run never retries a click.
        observation = 0

        def observed():
            nonlocal observation
            observation += 1
            stage = "observed" + chr(97 + observation // 26) + chr(97 + observation % 26)
            verify(export(scratch, stage, clip), node, (first, last))

        # Resolve can focus its tracking progress window. Wait with no input
        # until the lab window is back, then verify the complete exported track.
        until(time.monotonic() + 35, observed, allow_busy_resolve=True)
        log(f"Clip {clip} of 3 · verified all source frames")

    ask("check")
    project = " ".join(bridge("save", 1, scratch))
    bridge("close", 1, scratch, project=project)
    deadline = time.monotonic() + 15
    while True:
        try:
            bridge("load", 1, scratch, project=project)
            break
        except RuntimeError as error:
            if "Refusing to switch" in str(error) or time.monotonic() >= deadline:
                raise
            time.sleep(0.5)
    for clip, (node, bounds) in sources.items():
        bridge("open", clip, scratch)
        verify(still_when_ready(scratch, "reopened", clip), node, bounds)
    log("Verified persisted tracks for all three clips after reopening Resolve's project.")


if __name__ == "__main__":
    try:
        main(Path(sys.argv[1]))
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        log(f"Stopped safely. {error}")
        sys.exit(1)
