"""Drive the three-clip disposable fixture through the Swift window bridge."""
import json
import os
from pathlib import Path
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
FUSCRIPT = Path("/Applications/DaVinci Resolve/DaVinci Resolve.app/Contents/Libraries/Fusion/fuscript")


def ask(operation, **arguments):
    print(json.dumps({"operation": operation, **arguments}), flush=True)
    result = json.loads(sys.stdin.readline())
    if "error" in result:
        raise RuntimeError(result["error"])
    return result


def log(message):
    ask("log", message=message)


def run(*command, env=None):
    result = subprocess.run(command, capture_output=True, text=True, env=env, timeout=30)
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or result.stdout.strip() or "Helper exited with an error")
    return result.stdout


def bridge(action, clip, scratch, prefix="", timecode=""):
    environment = os.environ | {
        "FACE_REFINEMENT_ROOT": str(HERE.parent),
        "FACE_REFINEMENT_CLIP": str(clip),
        "FACE_REFINEMENT_ACTION": action,
        "FACE_REFINEMENT_SCRATCH": str(scratch),
        "FACE_REFINEMENT_PREFIX": prefix,
        "FACE_REFINEMENT_TIMECODE": timecode,
    }
    output = run(FUSCRIPT, "-l", "lua", HERE / "lab-bridge.lua", env=environment)
    lines = [line for line in output.splitlines() if line.startswith("LAB ")]
    if len(lines) != 1:
        raise RuntimeError("Resolve did not return a verified lab response")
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


def until(deadline, check):
    last_failure = None
    while time.monotonic() < deadline:
        ask("check")
        try:
            return check()
        except RuntimeError as error:
            last_failure = error
        time.sleep(0.35)
    raise RuntimeError(str(last_failure) if last_failure else "Observation timed out")


def main(scratch):
    sources = {}
    for clip in range(1, 4):
        ask("check")
        timecode, node, first, last = bridge("open", clip, scratch)
        sources[clip] = node, (first, last)
        log(f"Clip {clip} of 3 at {timecode} · checking for existing tracking")
        verify(still_when_ready(scratch, "before", clip), node)

        label = f"Skin {clip}"
        target = until(time.monotonic() + 12, lambda: locate(shot(), "node", "--label", label))
        bridge("guard", clip, scratch, timecode=timecode)
        ask("click", x=target["x"], y=target["y"])
        before = shot()
        detect = locate(before, "detect")
        track = locate(before, "track-candidate")
        bridge("guard", clip, scratch, timecode=timecode)
        ask("click", **detect)
        until(time.monotonic() + 20, lambda: locate(
            shot(), "face", "--before", before, "--viewer-right", str(target["viewer_right"])
        ))
        bridge("guard", clip, scratch, timecode=timecode)
        ask("hover", **track)
        until(time.monotonic() + 10, lambda: locate(shot(), "tooltip"))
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

        until(time.monotonic() + 35, observed)
        log(f"Clip {clip} of 3 · verified all source frames")

    bridge("reopen", 1, scratch)
    for clip, (node, bounds) in sources.items():
        bridge("open", clip, scratch)
        verify(still_when_ready(scratch, "reopened", clip), node, bounds)
    log("Verified persisted tracks for all three clips after reopening Resolve's project.")


try:
    main(Path(sys.argv[1]))
except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
    log(f"Stopped safely. {error}")
    sys.exit(1)
