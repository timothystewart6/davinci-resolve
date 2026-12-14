from pathlib import Path
import runpy
import unittest
from unittest.mock import Mock, patch

batch = runpy.run_path(str(Path(__file__).resolve().parents[1] / "macos" / "run-batch.py"))


class RecoveryTests(unittest.TestCase):
    def test_missing_ranges_include_clip_edges_and_interior(self):
        clip = {"sourceFirst": 7, "sourceLast": 15}
        gaps = batch["gaps_in_coverage"]
        self.assertEqual(gaps([4, 9, 10, 13, 17], clip), [
            {"first": 7, "last": 8},
            {"first": 11, "last": 12},
            {"first": 14, "last": 15},
        ])
        self.assertEqual(gaps([], clip), [{"first": 7, "last": 15}])
        self.assertEqual(gaps(range(5, 20), clip), [])

    def test_incomplete_tracking_pauses_before_opening_next_clip(self):
        current = {"id": "1", "state": "ready"}
        following = {"id": "2", "state": "ready"}
        missing = [{"first": 7, "last": 8}]
        click = {"x": 10, "y": 20}
        bridge = Mock(return_value=[("open", ["01:00:00:00"])])
        report = Mock()
        ask = Mock()

        with patch.dict(batch["main"].__globals__, {
            "bridge": bridge,
            "export_coverage": Mock(side_effect=[("empty", missing), ("partial", missing)]),
            "report": report,
            "checkpoint": Mock(),
            "shot": Mock(),
            "locate": Mock(return_value={"viewer_right": 100} | click),
            "ask": ask,
            "until": lambda deadline, check, **options: check(),
        }), patch.dict("os.environ", {"FACE_REFINEMENT_LAB_GLYPH": "test"}):
            with self.assertRaises(batch["RecoveryNeeded"]):
                batch["main"]({"track": 1, "clips": [current, following]}, Path("."))

        self.assertEqual([call.args[3] for call in bridge.call_args_list], [current] * 3)
        self.assertEqual([call.args[0] for call in ask.call_args_list], ["click", "click"])
        self.assertEqual(report.call_args.args[2], "needsRepair")
        self.assertEqual(report.call_args.args[4], missing)


if __name__ == "__main__":
    unittest.main()
