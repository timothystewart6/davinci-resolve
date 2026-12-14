"""Resolve Color window image probes for the macOS development driver."""
import argparse
from collections import defaultdict
import csv
from dataclasses import dataclass
import io
import json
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


def matching_face_edge(image, width, height, edge, channel=1):
    """Find the opposite edge and both sides of a square face overlay."""
    y, left, right = edge
    span = right - left
    minimum, maximum = round(span * 0.72), round(span * 1.28)
    margin = max(4, round(span * 0.045))

    def overlay_pixel(x, row):
        offset = 3 * (row * width + x)
        color = image[offset + channel]
        return color > 110 and color - max(image[offset + 1 - channel], image[offset + 2]) > 55

    matches = []
    for low, high in ((y - maximum, y - minimum), (y + minimum, y + maximum)):
        rows = [row for row in range(max(0, low), min(height - 1, high) + 1)
                if sum(overlay_pixel(x, row) for x in range(left, right)) >= 0.82 * span]
        if not rows or rows[-1] - rows[0] > 2 * margin:
            continue
        opposite = rows[len(rows) // 2]
        top, bottom = sorted((y, opposite))
        sides = (range(max(0, left - margin), min(width, left + margin + 1)),
                 range(max(0, right - margin), min(width, right + margin + 1)))
        if all(sum(any(overlay_pixel(x, row) for x in side) for row in range(top, bottom + 1))
               >= 0.7 * (bottom - top + 1) for side in sides):
            matches.append((opposite, left, right))
    return matches


def detected_face(before, after, viewer_right):
    """Check for a single new saturated green box and no new red detection box."""
    width, height = dimensions(after)
    if before is not None:
        require(dimensions(before) == (width, height), "Resolve window size changed during Detect")
    require(200 < viewer_right < width, "Invalid viewer limit")
    crop = (0, 0, viewer_right, height * 7 // 10)
    width, height = crop[2:]
    new = pixels(after, crop)
    old = pixels(before, crop) if before is not None else bytes(len(new))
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
    if before is not None:
        require(not red, "Red detection edges appeared. Face selection is ambiguous.")
    if len(green) == 1:
        opposite_edges = matching_face_edge(new, width, height, green[0])
        if len(opposite_edges) == 1:
            green.extend(opposite_edges)
    require(len(green) == 2, f"Expected two edges for one face box; found {len(green)}")
    top, bottom = sorted(green)
    require(bottom[0] - top[0] >= 24 and abs(top[1] - bottom[1]) <= 12
            and abs(top[2] - bottom[2]) <= 12, "Detection edges do not form one face box")
    if before is None:
        opposite = matching_face_edge(new, width, height, top)
        require(len(opposite) == 1 and abs(opposite[0][0] - bottom[0]) <= 8,
                "The persistent green box does not have four sides")
        require(not any(matching_face_edge(new, width, height, edge, channel=0) for edge in red),
                "A red face box is also visible. Face selection is ambiguous.")
    return {"top": top[0], "bottom": bottom[0], "left": top[1], "right": top[2]}


def glyph_points(path, x, y, scale):
    radius = max(9, round(13 * scale))
    width = 2 * radius + 1
    patch = pixels(path, (x - radius, y - radius, width, width))
    levels = [sum(patch[i:i + 3]) // 3 for i in range(0, len(patch), 3)]
    require(len(levels) == width * width, "Tracking-direction controls are clipped")
    background = sorted(levels)[len(levels) // 2]
    return {(i % width, i // width) for i, value in enumerate(levels) if value >= background + 34}


def verify_direction_triangle(path, x, y, scale, reverse):
    points = glyph_points(path, x, y, scale)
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


def verify_opposed_arrows(path, x, y, scale):
    """Check for two stacked horizontal arrows with opposed arrowheads."""
    unseen = glyph_points(path, x, y, scale)
    arrows = []
    while unseen:
        pending = [unseen.pop()]
        group = []
        while pending:
            col, row = pending.pop()
            group.append((col, row))
            nearby = {(col + dx, row + dy) for dy in (-1, 0, 1) for dx in (-1, 0, 1)} & unseen
            pending.extend(nearby)
            unseen.difference_update(nearby)
        if len(group) >= 5 * scale * scale:
            arrows.append(group)

    require(len(arrows) == 2, "Expected two separate forward-and-reverse arrows")
    upper, lower = sorted(arrows, key=lambda group: min(row for _, row in group))
    require(max(row for _, row in upper) - min(row for _, row in lower) <= scale,
            "Forward-and-reverse arrows are not stacked vertically")
    for group, direction in ((upper, 1), (lower, -1)):
        left, right = min(col for col, _ in group), max(col for col, _ in group)
        top, bottom = min(row for _, row in group), max(row for _, row in group)
        require(11 * scale <= right - left <= 23 * scale and 5 * scale <= bottom - top <= 11 * scale,
                "Forward-and-reverse arrow has unexpected dimensions")

        # The shaft spans the width at mid-height. The outer rows sit at
        # the arrowhead on the appropriate side of that shaft.
        rows = defaultdict(list)
        for col, row in group:
            rows[row].append(col)
        shaft = max(rows.values(), key=lambda row: max(row) - min(row))
        require(max(shaft) - min(shaft) >= 0.8 * (right - left),
                "Forward-and-reverse arrow has no full-width shaft")
        head = rows[top] + rows[bottom]
        head_offset = sum(head) / len(head) - (left + right) / 2
        require(direction * head_offset >= 0.075 * (right - left),
                "Forward-and-reverse arrows point in the wrong directions")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image")
    parser.add_argument("action", choices=("clip-mode", "node", "node-thumbnail", "detect", "face", "face-box",
                                           "track-both", "track-reverse"))
    parser.add_argument("--label")
    parser.add_argument("--before")
    parser.add_argument("--viewer-right", type=int)
    args = parser.parse_args()
    try:
        if args.action == "clip-mode":
            width, height = dimensions(args.image)
            region = (int(width * 0.60), 0, int(width * 0.30), int(height * 0.055))
            headings = list(ocr(args.image, region))
            box = one(headings, lambda label: label in ("clip", "clip v"), "Color graph Clip mode heading")
            result = {"viewer_right": box.center[0]}
        elif args.action in ("face", "face-box"):
            if args.action == "face":
                require(args.before is not None, "Missing pre-detection capture")
            result = detected_face(args.before if args.action == "face" else None, args.image, args.viewer_right)
        elif args.action in ("node", "node-thumbnail"):
            box = one(ocr(args.image), lambda label: label == words(args.label), "visible target node label")
            x, _ = box.center
            inset = 3 if args.action == "node-thumbnail" else 6
            result = {"x": x, "y": box.top + inset * box.height, "viewer_right": x}
        else:
            width, height = dimensions(args.image)
            header_left = int(width * 0.84)
            header_panel = (header_left, 0, width - header_left, int(height * 0.13))
            header = one(ocr(args.image, header_panel),
                         lambda label: re.fullmatch(r"a[il]facerefinement", label.replace(" ", "")),
                         "Face Refinement settings header")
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
            if args.action in ("track-both", "track-reverse"):
                label_width = detect.right - detect.left
                scale = label_width / 121
                y += int(header.height * 2.7)
                reverse_x = x - round(label_width * 0.85)
                verify_direction_triangle(args.image, reverse_x, y, scale, True)
                verify_direction_triangle(args.image, x + round(label_width * 0.65), y, scale, False)
                if args.action == "track-reverse":
                    x = reverse_x
                else:
                    x += round(label_width * 0.05)
                    verify_opposed_arrows(args.image, x, y, scale)
            result = {"x": x, "y": y}
        print(json.dumps(result))
    except (OSError, TypeError, ValueError, subprocess.SubprocessError) as error:
        parser.exit(1, f"Resolve image state unverified. {error}\n")


if __name__ == "__main__":
    main()
