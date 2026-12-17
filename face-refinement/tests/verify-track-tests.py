import importlib.util
from compression import zstd
from pathlib import Path
import tempfile
import unittest

module = Path(__file__).resolve().parents[1] / "macos" / "verify-track.py"
spec = importlib.util.spec_from_file_location("verify_track", module)
verify_track = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verify_track)
LANDMARKS = b"22 serialization::archive 20 0 1 136 0" + b" 15000" * 136


def varint(value):
    data = bytearray()
    while value >= 128:
        data.append((value & 127) | 128)
        value >>= 7
    data.append(value)
    return bytes(data)


def field(tag, value):
    if isinstance(value, int):
        return varint(tag * 8) + varint(value)
    return varint(tag * 8 + 2) + varint(len(value)) + value


def plugin_node(plugin, index, frames, reference=None, version=b"3.0"):
    properties = field(2, plugin) + field(5, field(1, b"resolvefxVersion") + field(2, field(5, version)))
    if frames or reference is not None:
        param = field(1, b"detectionsSerialized")
        if reference is not None:
            param += field(2, field(5, reference))
        for frame in frames:
            record = field(2, field(1, field(5, LANDMARKS)))
            if frame:
                record = field(1, frame << 1) + record
            param += field(3, record)
        properties += field(5, param)
    properties = field(1, field(2, field(21, properties)))
    return field(7, field(1, index + 2) + field(2, index) + field(10, properties))


class TrackTests(unittest.TestCase):
    def inspect(self, frames, *, reference=None, build="21.2.1.0007", node=1, extra_target=False, version=b"3.0"):
        gaussian = plugin_node(b"com.blackmagicdesign.resolvefx.gaussianblur", 2, [])
        target = plugin_node(verify_track.PLUGIN, 1, frames, reference, version)
        if extra_target:
            target += plugin_node(verify_track.PLUGIN, 3, [])
        content = b"\x81" + zstd.compress(field(1, target + gaussian))
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "fixture.drx"
            path.write_text(f'<!--DbAppVer="{build}"--><pClipFullVer><Body>{content.hex()}</Body></pClipFullVer>')
            return verify_track.read_track(path, node)

    def test_only_the_face_refinement_node_counts(self):
        self.assertEqual(self.inspect([3, 4, 5]), [3, 4, 5])
        self.assertEqual(self.inspect([]), [])
        self.assertEqual(self.inspect([0, 1]), [0, 1])

    def test_detect_only_reference_does_not_count_as_a_tracked_frame(self):
        self.assertEqual(self.inspect([], reference=LANDMARKS), [])
        self.assertEqual(self.inspect([42], reference=LANDMARKS), [42])
        with self.assertRaisesRegex(ValueError, "Unexpected landmark record"):
            self.inspect([], reference=b"unknown payload")

    def test_resolve_updates_can_keep_the_same_grade_format(self):
        self.assertEqual(self.inspect([0, 1], build="21.2.2.0009"), [0, 1])
        self.assertEqual(self.inspect([], build="22.0.0.0012"), [])

    def test_unknown_layouts_fail_closed(self):
        with self.assertRaisesRegex(ValueError, "invalid DRX application version"):
            self.inspect([0], build="unknown")
        with self.assertRaisesRegex(ValueError, "Unsupported Face Refinement serialization version"):
            self.inspect([0], version=b"4.0")
        with self.assertRaisesRegex(ValueError, "specified node"):
            self.inspect([0], node=2)
        with self.assertRaisesRegex(ValueError, "specified node"):
            self.inspect([0], extra_target=True)
        with self.assertRaisesRegex(ValueError, "Duplicate detection frames"):
            self.inspect([0, 1, 1])


if __name__ == "__main__":
    unittest.main()
