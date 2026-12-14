"""Resolve Color window image probes for the macOS development driver."""
import argparse
from collections import defaultdict
import csv
from dataclasses import dataclass
import io
import json
import math
from pathlib import Path
import re
import subprocess


@dataclass(frozen=True)
class Box:
    left: int
    top: int
    right: int
    bottom: int

    @property
    def height(self):
        return self.bottom - self.top

    @property
    def center(self):
        return (self.left + self.right) // 2, (self.top + self.bottom) // 2


def require(condition, message):
    if not condition:
        raise ValueError(message)


def run(*args, input=None):
    return subprocess.run(args, input=input, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, check=True, timeout=15).stdout


def words(text):
    return " ".join(re.findall(r"[\w]+", text.lower()))


def ocr(path, crop=None, page_mode="11"):
    command = ["tesseract", str(path), "stdout", "--psm", page_mode, "tsv"]
    if crop:
        x, y, width, height = crop
        scale = 3
        enlarged = run("ffmpeg", "-v", "error", "-i", str(path), "-vf",
                       f"crop={width}:{height}:{x}:{y},scale=iw*{scale}:ih*{scale},format=gray",
                       "-frames:v", "1", "-f", "image2pipe", "-c:v", "png", "pipe:1")
        command[1] = "stdin"
        table = run(*command, input=enlarged)
    else:
        x, y, scale = 0, 0, 1
        table = run(*command)
    lines = defaultdict(list)
    for row in csv.DictReader(io.StringIO(table.decode()), delimiter="\t"):
        if row["level"] == "5":
            lines[row["block_num"], row["par_num"], row["line_num"]].append(row)
    for line in lines.values():
        left = min(int(row["left"]) for row in line)
        top = min(int(row["top"]) for row in line)
        right = max(int(row["left"]) + int(row["width"]) for row in line)
        bottom = max(int(row["top"]) + int(row["height"]) for row in line)
        yield words(" ".join(row["text"] for row in line)), Box(
            x + left // scale, y + top // scale, x + right // scale, y + bottom // scale
        )


def one(lines, predicate, description):
    matches = [box for label, box in lines if predicate(label)]
    require(len(matches) == 1, f"Expected one {description}; found {len(matches)}")
    return matches[0]


def dimensions(path):
    result = run("ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                 "stream=width,height", "-of", "csv=p=0:s=x", str(path))
    return tuple(map(int, result.decode().strip().split("x")))


def pixels(path, crop):
    x, y, width, height = crop
    return run("ffmpeg", "-v", "error", "-i", str(path), "-vf", f"crop={width}:{height}:{x}:{y}:exact=1",
               "-pix_fmt", "rgb24", "-frames:v", "1", "-f", "rawvideo", "pipe:1")


def detected_face(before, after, viewer_right):
    """Check for a single new saturated green box and no new red detection box."""
    width, height = dimensions(before)
    require(dimensions(after) == (width, height), "Resolve window size changed during Detect")
    require(200 < viewer_right < width, "Invalid viewer limit")
    crop = (0, 0, viewer_right, height * 7 // 10)
    width, height = crop[2:]
    old, new = pixels(before, crop), pixels(after, crop)
    require(len(old) == len(new) == 3 * width * height, "Unexpected viewer image size")
    bars = {0: [], 1: []}
    for y in range(height):
        row = 3 * y * width
        for color, other in ((1, 0), (0, 1)):
            start = None
            for x in range(width):
                pos = row + 3 * x
                bright = (new[pos + color] > 110
                          and new[pos + color] - max(new[pos + other], new[pos + 2]) > 55
                          and new[pos + color] - old[pos + color] > 25)
                if bright and start is None:
                    start = x
                elif not bright and start is not None:
                    if x - start >= 24:
                        bars[color].append((y, start, x))
                    start = None

    def clusters(runs):
        groups = []
        for y, left, right in runs:
            previous = next((group for group in groups
                             if y - group[-1][0] <= 9
                             and left <= max(stroke[2] for stroke in group) + 12
                             and right >= min(stroke[1] for stroke in group) - 12), None)
            if previous is None:
                groups.append([(y, left, right)])
            else:
                previous.append((y, left, right))
        spans = sorted((group[len(group) // 2][0], min(stroke[1] for stroke in group),
                        max(stroke[2] for stroke in group)) for group in groups)
        merged = []
        for y, left, right in spans:
            if merged and y - merged[-1][0] <= 9 and left <= merged[-1][2] + 12 and right >= merged[-1][1] - 12:
                previous = merged.pop()
                merged.append((previous[0], min(left, previous[1]), max(right, previous[2])))
            else:
                merged.append((y, left, right))
        return merged

    green = clusters(bars[1])
    red = clusters(bars[0])
    require(not red, "Red detection edges appeared. Face selection is ambiguous.")
    require(len(green) == 2, f"Expected two edges for one face box; found {len(green)}")
    top, bottom = sorted(green)
    require(bottom[0] - top[0] >= 24 and abs(top[1] - bottom[1]) <= 12
            and abs(top[2] - bottom[2]) <= 12, "Detection edges do not form one face box")
    return {"top": top[0], "bottom": bottom[0], "left": top[1], "right": top[2]}


def track_glyph(path, point, calibration):
    """Use the local, build-specific glyph calibration on the disposable fixture."""
    size = 19
    radius = size // 2
    samples = calibration["pixels"]
    require(len(samples) == size * size and all(type(v) is int and 0 <= v <= 255 for v in samples),
            "Invalid lab tracking-glyph calibration")
    x, y = point
    left, top, width, height = x - 81, y - 14, 163, 29
    image_width, image_height = dimensions(path)
    require(0 <= left and left + width <= image_width and 0 <= top and top + height <= image_height,
            "Tracking controls are clipped")
    search = run("ffmpeg", "-v", "error", "-i", str(path), "-vf",
                 f"crop={width}:{height}:{left}:{top}:exact=1,format=gray",
                 "-frames:v", "1", "-f", "rawvideo", "pipe:1")
    require(len(search) == width * height, "Unexpected tracking-control image size")

    def centered(values):
        mean = sum(values) / len(values)
        return [value - mean for value in values]

    template = centered(samples)
    energy = sum(value * value for value in template)
    require(energy > 0, "Empty lab tracking glyph")
    scores = []
    for row in range(height - size + 1):
        for col in range(width - size + 1):
            candidate = centered([search[(row + j) * width + col + i]
                                  for j in range(size) for i in range(size)])
            norm = sum(value * value for value in candidate)
            if norm:
                score = sum(a * b for a, b in zip(template, candidate)) / math.sqrt(energy * norm)
                scores.append((score, row, col))
    require(bool(scores), "Tracking glyph could not be located")
    best, row, col = max(scores)
    next_best = max((s for s, r, c in scores if abs(r - row) > 6 or abs(c - col) > 6), default=-1)
    require(best >= 0.88 and best - next_best >= 0.12 and abs(left + col + radius - x) <= 8,
            "Lab tracking glyph is ambiguous or differs from calibration")
    return {"x": left + col + radius, "y": top + row + radius}


def verify_direction_triangle(path, x, y, scale, reverse):
    radius = max(9, round(13 * scale))
    width = 2 * radius + 1
    patch = pixels(path, (x - radius, y - radius, width, width))
    levels = [sum(patch[i:i + 3]) // 3 for i in range(0, len(patch), 3)]
    require(len(levels) == width * width, "Tracking-direction controls are clipped")
    background = sorted(levels)[len(levels) // 2]
    points = [(i % width, i // width) for i, value in enumerate(levels) if value >= background + 34]
    require(bool(points), "Tracking-direction triangle is missing")
    left, right = min(p[0] for p in points), max(p[0] for p in points)
    top, bottom = min(p[1] for p in points), max(p[1] for p in points)
    require(7 * scale <= right - left <= 16 * scale and 8 * scale <= bottom - top <= 19 * scale,
            "Tracking-direction glyph differs from a single triangle")
    span = max(1, (right - left + 1) // 3)
    tip = [(a, b) for a, b in points if a < left + span] if reverse else [
        (a, b) for a, b in points if a > right - span
    ]
    base = [(a, b) for a, b in points if a > right - span] if reverse else [
        (a, b) for a, b in points if a < left + span
    ]
    require(len(tip) > 0 and len(base) > len(tip) * 1.6 and
            max(p[1] for p in base) - min(p[1] for p in base) >= 0.75 * (bottom - top) and
            max(p[1] for p in tip) - min(p[1] for p in tip) <= 0.65 * (bottom - top) and
            abs(sum(p[1] for p in tip) / len(tip) - (top + bottom) / 2) <= 2 * scale,
            "Tracking-direction glyph does not point in the expected direction")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image")
    parser.add_argument("action", choices=("clip-mode", "node", "node-thumbnail", "detect", "face", "track-candidate", "track-glyph",
                                           "tooltip", "track-reverse"))
    parser.add_argument("--label")
    parser.add_argument("--before")
    parser.add_argument("--viewer-right", type=int)
    parser.add_argument("--calibration", type=Path)
    args = parser.parse_args()
    try:
        if args.action == "clip-mode":
            width, height = dimensions(args.image)
            headings = [(label, box) for label, box in ocr(args.image)
                        if width * 0.60 < box.center[0] < width * 0.90 and box.top < height * 0.055]
            box = one(headings, lambda label: label in ("clip", "clip v"), "Color graph Clip mode heading")
            result = {"viewer_right": box.center[0]}
        elif args.action == "face":
            result = detected_face(args.before, args.image, args.viewer_right)
        elif args.action in ("node", "node-thumbnail"):
            box = one(ocr(args.image), lambda label: label == words(args.label), "visible target node label")
            x, _ = box.center
            inset = 3 if args.action == "node-thumbnail" else 6
            result = {"x": x, "y": box.top + inset * box.height, "viewer_right": x}
        elif args.action == "tooltip":
            one(ocr(args.image), lambda label: label == "track forward then reverse", "tracking tooltip")
            result = {"verified": True}
        else:
            header = one(ocr(args.image),
                         lambda label: re.fullmatch(r"a[il]facerefinement", label.replace(" ", "")),
                         "Face Refinement settings header")
            width, height = dimensions(args.image)
            x = max(0, header.left - 18 * header.height)
            y = max(0, header.top - 2 * header.height)
            crop = x, y, min(width - x, 55 * header.height), min(height - y, 16 * header.height)
            controls = list(ocr(args.image, crop))
            button_x = max(0, header.right - 6 * header.height)
            button_y = header.bottom + header.height
            button_region = (button_x, button_y, min(width - button_x, 23 * header.height),
                             min(height - button_y, 3 * header.height))
            button = list(ocr(args.image, button_region, page_mode="7"))
            detect = one(button, lambda label: label.replace(" ", "") == "detectfacesinframe",
                         "Detect Faces In Frame control")
            one(controls, lambda label: label.endswith("show overlay"), "Show Overlay control")
            x, y = detect.center
            if args.action in ("track-candidate", "track-glyph"):
                x += int(header.height * 0.6)
                y += int(header.height * 2.7)
            if args.action == "track-reverse":
                label_width = detect.right - detect.left
                y += int(header.height * 2.7)
                verify_direction_triangle(args.image, x + round(label_width * 0.65), y, label_width / 121, False)
                x -= round(label_width * 0.85)
                verify_direction_triangle(args.image, x, y, label_width / 121, True)
            if args.action == "track-glyph":
                require(args.calibration is not None, "A local tracking-glyph calibration is required")
            result = (track_glyph(args.image, (x, y), json.loads(args.calibration.read_text()))
                      if args.action == "track-glyph" else {"x": x, "y": y})
        print(json.dumps(result))
    except (OSError, TypeError, ValueError, subprocess.SubprocessError) as error:
        parser.exit(1, f"Resolve image state unverified. {error}\n")


if __name__ == "__main__":
    main()
