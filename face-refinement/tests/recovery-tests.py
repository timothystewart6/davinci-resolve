from contextlib import nullcontext
from pathlib import Path
import runpy
from subprocess import CompletedProcess, SubprocessError, TimeoutExpired
import unittest
from unittest.mock import Mock, patch

batch = runpy.run_path(str(Path(__file__).resolve().parents[1] / "macos" / "run-batch.py"))
image_probe = runpy.run_path(str(Path(__file__).resolve().parents[1] / "macos" / "locate-ui.py"))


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
            [("open", ["01:00:04:04", "58"])],
            [("gap", ["64", "90", token])],
            [("open", ["01:00:10:00", "55"])],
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
        self.assertEqual([call.args[0] for call in ask.call_args_list], ["wait-for-focus", "wait-for-focus", "log"])
        ask.assert_called_with("log", message="Batch complete")

    def test_incomplete_tracking_continues_after_stable_exports(self):
        current = {"id": "1", "state": "ready", "sourceFirst": 7, "sourceLast": 12}
        following = {"id": "2", "state": "ready"}
        missing = [{"first": 7, "last": 8}]
        click = {"x": 10, "y": 20}
        bridge = Mock(return_value=[("open", ["01:00:00:00", "9"])])
        report = Mock()
        ask = Mock()

        with patch.dict(batch["main"].__globals__, {
            "bridge": bridge,
            "export_coverage": Mock(side_effect=[("empty", missing), ("partial", missing),
                                                ("partial", missing), ("partial", missing), ("verified", [])]),
            "report": report,
            "checkpoint": Mock(),
            "shot": Mock(),
            "locate": Mock(return_value={"viewer_right": 100} | click),
            "ask": ask,
            "until": lambda deadline, check, **options: check(),
        }), patch.object(batch["time"], "sleep"):
            batch["main"]({"track": 1, "clips": [current, following]}, Path("."))

        self.assertEqual([call.args[3] for call in bridge.call_args_list], [current] * 3 + [following])
        review, = [call for call in report.call_args_list if call.args[2] == "needsRepair"]
        self.assertEqual(review.args[4], missing)
        self.assertEqual(report.call_args.args[2], "previouslyTracked")

    def test_only_a_busy_resolve_window_extends_the_observation_deadline(self):
        until = batch["until"]
        busy = RuntimeError("Resolve has no focused project window")
        check = Mock(return_value="grade")
        ask = Mock(side_effect=[busy, busy, {}])
        with patch.dict(until.__globals__, {"ask": ask}), \
                patch.object(batch["time"], "monotonic", side_effect=[0, 2, 3]), \
                patch.object(batch["time"], "sleep"):
            self.assertEqual(until(1, check, allow_busy_resolve=True, busy_deadline=4), "grade")
        check.assert_called_once_with()
        check = Mock(side_effect=RuntimeError("Waiting for frame records"))
        with patch.dict(until.__globals__, {"ask": Mock(return_value={})}), \
                patch.object(batch["time"], "monotonic", side_effect=[0, 2]), \
                patch.object(batch["time"], "sleep"):
            with self.assertRaisesRegex(RuntimeError, "Waiting for frame records"):
                until(1, check, allow_busy_resolve=True, busy_deadline=4)
        check.assert_called_once_with()

    def test_busy_after_tracking_keeps_the_clip_queued(self):
        clip = self.clip | {"state": "ready"}
        following = clip | {"id": "following"}
        report = Mock()
        start_tracking = Mock(return_value=True)
        with patch.dict(batch["main"].__globals__, {
            "checkpoint": Mock(), "report": report, "start_clip_tracking": start_tracking,
            "until": Mock(side_effect=RuntimeError("Resolve has no focused project window")),
        }):
            with self.assertRaisesRegex(batch["TrackPending"], "Resume when the Color window is ready"):
                batch["main"](self.snapshot | {"clips": [clip, following]}, Path("."))
        start_tracking.assert_called_once()
        self.assertEqual(report.call_args.args[2], "ready")

    def test_unconfirmed_face_does_not_block_following_clip(self):
        current = self.clip | {"state": "ready"}
        following = current | {"id": "following"}
        bridge = Mock(return_value=[("open", ["01:00:00:00", "55"])])
        report, ask = Mock(), Mock()
        with patch.dict(batch["main"].__globals__, {
            "bridge": bridge, "export_coverage": Mock(side_effect=[("empty", []), ("verified", [])]),
            "report": report, "checkpoint": Mock(), "ask": ask,
            "find_reference_face": Mock(side_effect=batch["FaceUnconfirmed"]("No single face")),
            "until": lambda deadline, check, **options: check(),
        }):
            batch["main"](self.snapshot | {"clips": [current, following]}, Path("."))
        self.assertEqual([call.args[2] for call in report.call_args_list],
                         ["processing", "processing", "failed", "processing", "previouslyTracked"])
        self.assertEqual([call.args[0] for call in ask.call_args_list], ["wait-for-focus", "wait-for-focus", "log"])

    def test_batch_skips_covered_clip_but_stops_on_changed_timeline(self):
        clips = [self.clip | {"id": name, "state": "ready"} for name in ("covered", "changed", "later")]
        bridge = Mock(side_effect=[
            RuntimeError("Higher video tracks cover the entire clip. Open the intended clip manually."),
            RuntimeError("Resolve switched timelines"),
        ])
        report = Mock()
        with patch.dict(batch["main"].__globals__, {
            "bridge": bridge, "report": report, "checkpoint": Mock(), "ask": Mock(return_value={}),
        }):
            with self.assertRaisesRegex(RuntimeError, "switched timelines"):
                batch["main"](self.snapshot | {"clips": clips}, Path("."))
        self.assertEqual([call.args[3]["id"] for call in bridge.call_args_list], ["covered", "changed"])
        self.assertEqual([call.args[2] for call in report.call_args_list], ["processing", "skipped", "processing", "failed"])

    def test_disabled_clip_is_skipped_and_disabled_track_leaves_queue_ready(self):
        clips = [self.clip | {"id": name, "state": "ready"} for name in ("clip-disabled", "track-disabled", "later")]
        bridge = Mock(side_effect=[
            RuntimeError("Selected video clip is disabled"),
            RuntimeError("Selected video track is disabled"),
        ])
        report = Mock()
        with patch.dict(batch["main"].__globals__, {
            "bridge": bridge, "report": report, "checkpoint": Mock(), "ask": Mock(return_value={}),
        }):
            with self.assertRaisesRegex(batch["TrackDisabled"], "Enable it in Resolve"):
                batch["main"](self.snapshot | {"clips": clips}, Path("."))
        self.assertEqual([call.args[3]["id"] for call in bridge.call_args_list], ["clip-disabled", "track-disabled"])
        self.assertEqual([call.args[2] for call in report.call_args_list], ["processing", "skipped", "processing", "ready"])

    def test_detect_retries_same_frame_before_seeking_an_alternate(self):
        clip = self.clip | {"label": "Face"}
        ask = Mock(return_value={})
        bridge = Mock()
        seek = Mock(return_value={"timecode": "01:00:02:00"})
        absent = RuntimeError("Resolve image state unverified. Expected two edges for one face box; found 0")
        confirmed = {"top": 10, "bottom": 30, "left": 40, "right": 60}

        def locate(image, action, *options):
            if action == "face-box":
                raise RuntimeError("No persistent green box")
            if action == "face":
                result = next(observations)
                if isinstance(result, RuntimeError):
                    raise result
                return result
            return {"viewer_right": 100, "x": 10, "y": 20}

        find = batch["find_reference_face"]
        with patch.dict(find.__globals__, {
            "ask": ask, "bridge": bridge, "checkpoint": Mock(), "recovery": seek,
            "shot": Mock(return_value="capture.jpg"), "locate": locate,
            "until": lambda deadline, check: check(),
        }):
            observations = iter((absent, confirmed))
            self.assertEqual(find(self.snapshot, clip, Path("."), "01:00:01:00", 58),
                             ("01:00:01:00", "capture.jpg"))
            seek.assert_not_called()
            self.assertEqual([call.args[0] for call in ask.call_args_list], ["click", "log", "click"])
            self.assertEqual([call.kwargs["timecode"] for call in bridge.call_args_list], ["01:00:01:00"] * 2)

            ask.reset_mock()
            bridge.reset_mock()
            seek.side_effect = [RuntimeError("An enabled higher video track covers the requested frame"),
                                {"timecode": "01:00:02:00"}]
            observations = iter((absent, absent, absent, confirmed))
            self.assertEqual(find(self.snapshot, clip, Path("."), "01:00:01:00", 58),
                             ("01:00:02:00", "capture.jpg"))
        self.assertEqual([call.args[-1] for call in seek.call_args_list], [68, 78])
        self.assertEqual([call.kwargs["timecode"] for call in bridge.call_args_list],
                         ["01:00:01:00"] * 3 + ["01:00:02:00"])
        self.assertEqual([call.args[0] for call in ask.call_args_list], ["click", "log", "click", "log", "click", "log", "click"])

    def test_reference_search_covers_later_frames_before_looking_earlier(self):
        frames = batch["reference_frames"](0, 200, 100)
        self.assertLessEqual(len(frames), 13)
        self.assertEqual(len(set(frames)), len(frames))
        self.assertEqual(frames[:frames.index(0)], sorted(f for f in frames if f > 100))
        self.assertEqual(frames[frames.index(0) - 1], 200)
        self.assertNotIn(100, frames)

    def test_repeated_ambiguous_detection_is_limited_on_a_short_clip(self):
        clip = self.clip | {"sourceLast": 0}
        ask, seek = Mock(), Mock()

        def locate(image, action, *options):
            if action == "face":
                raise RuntimeError("Resolve image state unverified. Red detection edges appeared.")
            if action == "face-box":
                raise RuntimeError("Resolve image state unverified. A red face box is also visible.")
            return {"viewer_right": 100, "x": 10, "y": 20}

        find = batch["find_reference_face"]
        with patch.dict(find.__globals__, {
            "ask": ask, "bridge": Mock(), "checkpoint": Mock(), "recovery": seek,
            "shot": Mock(return_value="capture.jpg"), "locate": locate,
            "until": lambda deadline, check: check(),
        }):
            with self.assertRaisesRegex(batch["FaceUnconfirmed"], "red face box"):
                find(self.snapshot, clip, Path("."), "01:00:01:00", 0)
        seek.assert_not_called()
        self.assertEqual([call.args[0] for call in ask.call_args_list].count("click"), 3)
        self.assertNotIn("verify-face-box", [call.args[0] for call in ask.call_args_list])

    def test_persistent_face_box_requires_independent_confirmation(self):
        box = {"left": 40, "right": 80, "top": 30, "bottom": 70}
        edge_problem = "Expected two edges for one face box; found 0"

        def locate(image, action, *options):
            if action == "face":
                raise RuntimeError(f"Resolve image state unverified. {edge_problem}")
            if action == "face-box":
                return box
            return {"viewer_right": 100, "x": 10, "y": 20}

        clip = self.clip | {"sourceLast": 0}
        find = batch["find_reference_face"]
        ask = Mock(return_value={"verified": True})
        export = Mock(side_effect=AssertionError("Detection must use the same viewer capture"))
        with patch.dict(find.__globals__, {
            "ask": ask, "bridge": Mock(), "checkpoint": Mock(), "shot": Mock(return_value="capture.jpg"),
            "locate": locate, "export_grade": export,
            "until": lambda deadline, check: check(),
        }):
            self.assertEqual(find(self.snapshot, clip, Path("."), "01:00:01:00", 0),
                             ("01:00:01:00", "capture.jpg"))
            ask.assert_called_with("verify-face-box", path="capture.jpg", viewer_right=100, **box)
            edge_problem = "Detection edges do not form one face box"
            self.assertEqual(find(self.snapshot, clip, Path("."), "01:00:01:00", 0),
                             ("01:00:01:00", "capture.jpg"))
            edge_problem = "Red detection edges appeared."
            self.assertEqual(find(self.snapshot, clip, Path("."), "01:00:01:00", 0),
                             ("01:00:01:00", "capture.jpg"))
            ask.return_value = {"verified": False}
            ask.reset_mock()
            ticks = iter(range(100))
            with patch.dict(find.__globals__, {"until": batch["until"]}), \
                    patch.dict(batch["until"].__globals__, {"ask": ask}), \
                    patch.object(batch["time"], "monotonic", side_effect=lambda: next(ticks)), \
                    patch.object(batch["time"], "sleep"):
                with self.assertRaisesRegex(batch["FaceUnconfirmed"], "did not line up"):
                    find(self.snapshot, clip, Path("."), "01:00:01:00", 0)
            self.assertEqual([call.args[0] for call in ask.call_args_list].count("click"), 3)
        export.assert_not_called()

    def test_focus_loss_reopens_same_clip_and_refreshes_tracking_target(self):
        prepare = batch["start_clip_tracking"]
        bridge = Mock(return_value=[("open", ["01:00:00:00", "55"])])
        export = Mock(return_value=("empty", [{"first": 0, "last": 117}]))
        ask = Mock(side_effect=[{}, batch["ResolveFocusLost"](), {}, {}])
        locate = Mock(side_effect=[{"x": 1, "y": 2}, {"x": 3, "y": 4}])
        with patch.dict(prepare.__globals__, {
            "ask": ask, "bridge": bridge, "export_coverage": export, "locate": locate,
            "find_reference_face": Mock(side_effect=[("01:00:00:17", "old.jpg"), ("01:00:01:03", "fresh.jpg")]),
            "checkpoint": Mock(), "report": Mock(), "until": lambda deadline, check, **options: check(),
        }):
            self.assertTrue(prepare(self.snapshot, self.clip, Path(".")))
        self.assertEqual(export.call_count, 2)
        self.assertEqual([call.args[0] for call in bridge.call_args_list], ["open", "guard", "open", "guard"])
        self.assertEqual([call.args[0] for call in locate.call_args_list], ["old.jpg", "fresh.jpg"])
        ask.assert_called_with("click", x=3, y=4)

    def test_stop_during_focus_pause_does_not_open_a_clip(self):
        prepare = batch["start_clip_tracking"]
        bridge = Mock()
        with patch.dict(prepare.__globals__, {"ask": Mock(return_value={"stop": True}), "bridge": bridge}):
            with self.assertRaises(batch["Stopped"]):
                prepare(self.snapshot, self.clip, Path("."))
        bridge.assert_not_called()

    def test_bridge_retries_read_only_operations_when_resolve_does_not_reply(self):
        bridge = batch["bridge"]
        globals_ = bridge.__globals__
        empty = CompletedProcess([], 0, "", "")
        success = CompletedProcess([], 0, "BATCH|ok\n", "")
        mismatch = CompletedProcess([], 0, "", "batch-bridge.lua:159: Resolve left the reference frame")
        with patch.object(globals_["subprocess"], "run", side_effect=[empty, success]) as run, \
                patch.object(globals_["time"], "sleep"):
            self.assertEqual(bridge("guard"), [("ok", [])])
            self.assertEqual(run.call_count, 2)
        timeout = TimeoutExpired("fuscript", 20)
        with patch.object(globals_["subprocess"], "run", side_effect=[timeout, success]) as run, \
                patch.object(globals_["time"], "sleep"):
            self.assertEqual(bridge("guard"), [("ok", [])])
            self.assertEqual(run.call_count, 2)
        partial_scan = CompletedProcess([], 0, "BATCH|context|61\n", "")
        full_scan = CompletedProcess([], 0, "BATCH|context|61\nBATCH|ok|\n", "")
        with patch.object(globals_["subprocess"], "run", side_effect=[partial_scan, full_scan]) as run, \
                patch.object(globals_["time"], "sleep"):
            self.assertEqual(bridge("scan")[0], ("context", ["a"]))
            self.assertEqual(run.call_count, 2)
        with patch.object(globals_["subprocess"], "run", return_value=mismatch) as run:
            with self.assertRaisesRegex(RuntimeError, "left the reference frame"):
                bridge("guard")
            run.assert_called_once()
        with patch.object(globals_["subprocess"], "run", return_value=empty) as run:
            with self.assertRaisesRegex(RuntimeError, "did not complete export"):
                bridge("export")
            run.assert_called_once()
        with patch.object(globals_["subprocess"], "run", side_effect=timeout) as run:
            with self.assertRaisesRegex(SubprocessError, "did not complete export within 20 seconds"):
                bridge("export")
            run.assert_called_once()
        covered = CompletedProcess([], 0, "Face Refinement Worklist.lua:131: Higher video tracks cover the entire clip.", "")
        with patch.object(globals_["subprocess"], "run", return_value=covered) as run:
            with self.assertRaisesRegex(RuntimeError, "^Higher video tracks cover"):
                bridge("seek")
            run.assert_called_once()

    def test_backward_recovery_verifies_new_coverage_and_leaves_remaining_gap_for_review(self):
        gap = {"first": 64, "last": 117}
        remaining = [{"first": 64, "last": 90}]
        recover = Mock(return_value={"timecode": "01:00:17:09"})
        report = Mock()

        def ask(operation, **options):
            if operation == "sample-face":
                return {"faces": 1, "usable": True, "match": not options["reference"]}
            return {}

        def until(deadline, check, *, allow_busy_resolve=False):
            if allow_busy_resolve:
                with self.assertRaisesRegex(RuntimeError, "settle"):
                    check()
            return check()

        ask, locate = Mock(side_effect=ask), Mock(return_value={"x": 10, "y": 20, "viewer_right": 100})
        with patch.dict(batch["backtrack"].__globals__, {
            "bridge": Mock(),
            "recovery": recover,
            "export_coverage": Mock(side_effect=[("partial", [gap]), ("partial", remaining), ("partial", remaining)]),
            "export_grade": lambda *args: nullcontext(Path("sample.drx")),
            "review_gaps": lambda snapshot, clip, state, gaps: (gaps, []),
            "ask": ask,
            "until": until,
            "shot": Mock(),
            "locate": locate,
            "report": report,
        }):
            batch["backtrack"](self.snapshot, self.clip, Path("."), gap)
        self.assertEqual([call.args[-1] for call in recover.call_args_list], [55, 59, 117, 114, 117, 117])
        self.assertIn("track-reverse", [call.args[1] for call in locate.call_args_list])
        self.assertEqual(report.call_args.args[2], "needsRepair")
        self.assertEqual(report.call_args.args[4], remaining)
        self.assertEqual([call.args[0] for call in ask.call_args_list].count("click"), 2)

    def test_backward_recovery_stops_on_multiple_faces_before_posting_input(self):
        gap = {"first": 64, "last": 117}
        ask = Mock(return_value={"faces": 2})
        with patch.dict(batch["backtrack"].__globals__, {
            "bridge": Mock(),
            "recovery": Mock(return_value={"timecode": "01:00:14:19"}),
            "export_coverage": Mock(return_value=("partial", [gap])),
            "export_grade": lambda *args: nullcontext(Path("sample.drx")),
            "review_gaps": lambda snapshot, clip, state, gaps: (gaps, []),
            "ask": ask,
            "until": lambda deadline, check: check(),
        }):
            with self.assertRaisesRegex(RuntimeError, "Multiple faces"):
                batch["backtrack"](self.snapshot, self.clip, Path("."), gap)
        self.assertEqual([call.args[0] for call in ask.call_args_list], ["check", "check", "sample-face"])

    def test_reverse_glyph_requires_a_left_pointing_triangle(self):
        def patch_pixels(reverse):
            values = []
            for y in range(27):
                for x in range(27):
                    column = x - 8 if reverse else 18 - x
                    bright = 0 <= column <= 10 and abs(y - 13) <= column * 0.6
                    values.extend([157 if bright else 44] * 3)
            return bytes(values)

        check = image_probe["verify_direction_triangle"]
        with patch.dict(check.__globals__, {"pixels": Mock(return_value=patch_pixels(True))}):
            check(Path("panel.jpg"), 13, 13, 1, True)
        with patch.dict(check.__globals__, {"pixels": Mock(return_value=patch_pixels(False))}):
            with self.assertRaisesRegex(ValueError, "expected direction"):
                check(Path("panel.jpg"), 13, 13, 1, True)

    def test_both_directions_glyph_requires_two_opposed_stacked_arrows(self):
        def arrow(center, points_right):
            shaft = {(x, y) for x in range(4, 20) for y in range(center - 1, center + 2)}
            head = {(x, y) for y in range(center - 4, center + 5)
                    for x in range(14, 21 - abs(y - center))}
            points = shaft | head
            return points if points_right else {(26 - x, y) for x, y in points}

        check = image_probe["verify_opposed_arrows"]
        upper, lower = arrow(8, True), arrow(18, False)
        with patch.dict(check.__globals__, {"glyph_points": Mock(return_value=upper | lower)}):
            check(Path("panel.jpg"), 13, 13, 1)
        with patch.dict(check.__globals__, {"glyph_points": Mock(return_value=upper.copy())}):
            with self.assertRaisesRegex(ValueError, "two separate"):
                check(Path("panel.jpg"), 13, 13, 1)
        with patch.dict(check.__globals__, {"glyph_points": Mock(return_value=upper | arrow(18, True))}):
            with self.assertRaisesRegex(ValueError, "wrong directions"):
                check(Path("panel.jpg"), 13, 13, 1)

    def test_face_box_with_one_changed_edge_requires_both_vertical_sides(self):
        width = height = 100
        left, right, top, bottom = 25, 70, 20, 65
        probe = image_probe["matching_face_edge"]
        frame = bytearray(width * height * 3)
        for x in range(left, right + 1):
            for y in (top, bottom):
                frame[3 * (y * width + x) + 1] = 220
        self.assertEqual(probe(frame, width, height, (top, left, right)), [])
        for y in range(top, bottom + 1):
            for x in (left, right):
                frame[3 * (y * width + x) + 1] = 220
        self.assertEqual(probe(frame, width, height, (top, left, right)), [(bottom, left, right)])

    def test_unchanged_green_box_rejects_a_second_red_box(self):
        width, height, viewer_right = 320, 200, 280
        frame = bytearray(viewer_right * (height * 7 // 10) * 3)
        for left, channel in ((30, 1), (160, 0)):
            for offset in range(51):
                for x, y in ((left + offset, 20), (left + offset, 70),
                             (left, 20 + offset), (left + 50, 20 + offset)):
                    frame[3 * (y * viewer_right + x) + channel] = 220
        probe = image_probe["detected_face"]
        with patch.dict(probe.__globals__, {"dimensions": Mock(return_value=(width, height)),
                                            "pixels": Mock(return_value=frame)}):
            with self.assertRaisesRegex(ValueError, "A red face box is also visible"):
                probe(None, Path("viewer.jpg"), viewer_right)


if __name__ == "__main__":
    unittest.main()
