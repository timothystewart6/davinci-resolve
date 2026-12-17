"""Read-only verifier for Face Refinement coverage in Resolve still exports."""
import argparse
from collections import defaultdict
from compression import zstd
from io import BytesIO
from pathlib import Path
import re

PLUGIN = b"com.blackmagicdesign.resolvefx.facerefinement2"
LIMIT = 32 * 1024 * 1024


def require(condition, message):
    if not condition:
        raise ValueError(message)


def fields(blob):
    """Decode the protobuf wire types observed in Resolve's clip-grade body."""
    result = defaultdict(list)
    position = 0

    def varint():
        nonlocal position
        value = 0
        for shift in range(0, 70, 7):
            require(position < len(blob), "Truncated varint")
            byte = blob[position]
            position += 1
            value |= (byte & 127) << shift
            if byte < 128:
                return value
        raise ValueError("Invalid varint")

    while position < len(blob):
        tag = varint()
        number, wire = divmod(tag, 8)
        require(number > 0, "Invalid field number")
        if wire == 0:
            value = varint()
        else:
            size = varint() if wire == 2 else {1: 8, 5: 4}.get(wire)
            require(size is not None and size <= len(blob) - position, "Invalid field length")
            value = blob[position : position + size]
            position += size
        result[number].append(value)
    return result


def values(blob, *path):
    entries = [blob]
    for number in path:
        entries = [value for entry in entries for value in fields(entry)[number]]
    return entries


def verify_landmarks(payload):
    require(len(payload) == 1 and isinstance(payload[0], bytes), "Missing frame detection")
    tokens = payload[0].split()
    require(
        tokens[:7] == [b"22", b"serialization::archive", b"20", b"0", b"1", b"136", b"0"]
        and len(tokens) == 143 and all(token.isdigit() for token in tokens[7:]),
        "Unexpected landmark record",
    )


def read_track(path, node_index):
    """Return source frames with a single serialized detection on the requested node."""
    with path.open("rb") as handle:
        xml = handle.read(LIMIT + 1)
    require(len(xml) <= LIMIT, "Still export exceeds verifier limit")
    builds = re.findall(rb'DbAppVer="([^"]+)"', xml)
    require(len(builds) == 1 and re.fullmatch(rb"[0-9]+(?:\.[0-9]+)+", builds[0]),
            "Missing or invalid DRX application version")
    sections = re.findall(rb"<pClipFullVer>(.*?)</pClipFullVer>", xml, re.S)
    require(len(sections) == 1, "Expected exactly one clip grade")
    bodies = re.findall(rb"<Body>([0-9a-fA-F]+)</Body>", sections[0])
    require(len(bodies) == 1, "Unexpected clip-grade body")
    encoded = bytes.fromhex(bodies[0].decode())
    require(encoded.startswith(b"\x81\x28\xb5\x2f\xfd"), "Unsupported grade compression")
    with zstd.ZstdFile(BytesIO(encoded[1:])) as stream:
        grade = stream.read(LIMIT + 1)
    require(len(grade) <= LIMIT, "Decoded grade exceeds verifier limit")

    targets = []
    for node in values(grade, 1, 7):
        for plugin in values(node, 10, 1, 2, 21):
            if fields(plugin)[2] == [PLUGIN]:
                # The first field is an internal node ID. The second matched
                # the Color index even after Resolve reassigned IDs on import.
                targets.append((fields(node)[2], plugin))
    require(len(targets) == 1 and targets[0][0] == [node_index],
            "Expected one Face Refinement effect on the specified node")
    plugin = targets[0][1]
    versions = [param for param in values(plugin, 5) if fields(param)[1] == [b"resolvefxVersion"]]
    require(len(versions) == 1 and values(versions[0], 2, 5) == [b"3.0"],
            "Unsupported Face Refinement serialization version")

    detections = [param for param in values(plugin, 5) if fields(param)[1] == [b"detectionsSerialized"]]
    if not detections:
        return []
    require(len(detections) == 1, "Ambiguous persisted detection data")
    records = fields(detections[0])
    if 3 not in records:
        # Detect can save a reference face as a base value without tracking any frames.
        require(set(records) == {1, 2} and len(records[2]) == 1 and isinstance(records[2][0], bytes),
                "Detection parameter has no verified frame records")
        seed = fields(records[2][0])
        require(set(seed) == {5}, "Unexpected detection reference layout")
        verify_landmarks(seed[5])
        return []

    frames = []
    for entry in records[3]:
        timestamps = fields(entry)[1] or [0]
        require(len(timestamps) == 1 and isinstance(timestamps[0], int), "Invalid detection timestamp")
        encoded_frame = timestamps[0]
        frame = (encoded_frame >> 1) ^ -(encoded_frame & 1)
        verify_landmarks(values(entry, 2, 1, 5))
        frames.append(frame)
    require(len(set(frames)) == len(frames), "Duplicate detection frames")
    return sorted(frames)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("still", type=Path)
    parser.add_argument("--node", type=int, required=True)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--untracked", action="store_true")
    mode.add_argument("--source-range", metavar=("FIRST", "LAST"), nargs=2, type=int,
                      help="Expected inclusive source frame range")
    args = parser.parse_args()
    try:
        frames = read_track(args.still, args.node)
        if args.untracked:
            require(not frames, "Existing tracking is present")
            print(f"No persisted track on node {args.node}")
        else:
            first, last = args.source_range
            require(first <= last and len(frames) == last - first + 1
                    and frames[0] == first and frames[-1] == last,
                    "Persisted frame coverage does not match the expected range")
            print(f"Verified {len(frames)} persisted frame records on node {args.node} ({first}–{last})")
    except (OSError, ValueError, TypeError, zstd.ZstdError) as error:
        parser.exit(1, f"Tracking state unverified. {error}\n")


if __name__ == "__main__":
    main()
