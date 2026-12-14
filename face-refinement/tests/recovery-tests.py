from pathlib import Path
import runpy
import unittest
from unittest.mock import Mock, patch

batch = runpy.run_path(str(Path(__file__).resolve().parents[1] / "macos" / "run-batch.py"))


class RecoveryTests(unittest.TestCase):
    def setUp(self):
        self.snapshot = {"projectID": "project", "timelineID": "timeline", "track": 2}
        self.clip = {"id": "clip", "node": 1, "label": "Face", "sourceFirst": 0,
                     "sourceLast": 117, "start": 86500, "end": 86618}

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

    def test_acceptance_is_scoped_to_the_exact_missing_range(self):
        gap = {"first": 64, "last": 90}
        other = {"first": 112, "last": 113}
        prefix = batch["acceptance_prefix"](self.snapshot, self.clip)
        lookup = [("gap", ["64", "90", prefix + "64:90"]),
                  ("gap", ["112", "113", "different-clip:112:113"]),
                  ("gap", ["111", "112", prefix + "112:113"])]
        bridge = Mock(side_effect=[[("ok", [])], lookup, lookup])
        review = batch["review_gaps"]
        with patch.dict(review.__globals__, {"bridge": bridge}):
            self.assertEqual(review(self.snapshot, self.clip, "partial", [gap, other], gap), ([other], [gap]))
            self.assertEqual(review(self.snapshot, self.clip, "partial", [
                {"first": 65, "last": 90},
            ]), ([{"first": 65, "last": 90}], []))
            with self.assertRaisesRegex(RuntimeError, "missing range changed"):
                review(self.snapshot, self.clip, "partial", [other], gap)
            with self.assertRaisesRegex(RuntimeError, "requires verified tracking"):
                review(self.snapshot, self.clip, "empty", [{"first": 0, "last": 117}], gap)
            with self.assertRaisesRegex(RuntimeError, "requires verified tracking"):
                review(self.snapshot, self.clip, "partial", [{"first": 0, "last": 117}], gap)
        self.assertEqual([call.args[0] for call in bridge.call_args_list],
                         ["accept-gap", "accepted-gaps", "accepted-gaps"])
        moved = dict(self.clip, start=86501, end=86619)
        self.assertNotEqual(prefix, batch["acceptance_prefix"](self.snapshot, moved))

    def test_batch_continues_after_verified_accepted_gap(self):
        current = self.clip | {"state": "ready"}
        following = {"id": "following", "state": "ready"}
        gap = {"first": 64, "last": 90}
        token = batch["acceptance_prefix"](self.snapshot, current) + "64:90"
        bridge = Mock(side_effect=[
            [("open", ["01:00:04:04"])],
            [("gap", ["64", "90", token])],
            [("open", ["01:00:10:00"])],
        ])
        report, ask = Mock(), Mock()
        with patch.dict(batch["main"].__globals__, {
            "bridge": bridge,
            "export_coverage": Mock(side_effect=[("partial", [gap]), ("verified", [])]),
            "report": report,
            "checkpoint": Mock(),
            "ask": ask,
            "until": lambda deadline, check, **options: check(),
        }):
            batch["main"](self.snapshot | {"clips": [current, following]}, Path("."))
        self.assertEqual([call.args[2] for call in report.call_args_list],
                         ["processing", "trackedWithGaps", "processing", "previouslyTracked"])
        ask.assert_called_once_with("log", message="Batch complete")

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
