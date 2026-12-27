import tempfile
import unittest
from pathlib import Path

import fixtures
from aviary_bench import measures


class Sources(unittest.TestCase):
    def setUp(self):
        self.folder = Path(tempfile.mkdtemp())
        self.addCleanup(__import__("shutil").rmtree, self.folder)
        split = {"ephemeral_5m_input_tokens": 70, "ephemeral_1h_input_tokens": 30}
        lines = [
            # One answer on two lines: one call, the last usage.
            fixtures.answer("m1", output_tokens=1, cache_creation_input_tokens=100, cache_creation=split),
            fixtures.answer("m1", output_tokens=5, cache_creation_input_tokens=100, cache_creation=split),
            fixtures.answer("m2", cache_read_input_tokens=100),
            fixtures.answer("err", model="<synthetic>"),
        ]
        result = {"n_input_tokens": 220, "n_cache_tokens": 100, "n_output_tokens": 10, "cost_usd": 0.5}
        self.trial = fixtures.trial(self.folder / "t", lines, result)
        self.events = [
            fixtures.context(1, cacheWriteTokens=100, cacheWrite1hTokens=30),
            {"schema": "aviary-event/v1", "seq": 2, "kind": "tool", "attrs": {}},
            fixtures.context(3, cacheReadTokens=100),
            fixtures.context(4, side=1),
        ]

    def record(self, events=None, **header):
        return fixtures.export(self.folder / "r.jsonl", events or self.events, **header)

    def test_the_sources_of_one_trial_agree(self):
        self.assertEqual(measures.agreement(self.trial, self.record()), [])
        main, side = measures.from_record(self.record())
        self.assertEqual((main.total().calls, side.total().calls), (2, 1))

    def test_a_difference_is_named(self):
        self.events[2]["attrs"]["outputTokens"] = 6
        self.assertEqual(
            measures.agreement(self.trial, self.record()),
            ["output: the record has 11, the sessions has 10"],
        )

    def test_an_incomplete_record_is_refused(self):
        lost = [*self.events, {"schema": "aviary-event/v1", "seq": 5, "kind": "loss"}]
        bare = [{"schema": "aviary-event/v1", "seq": 1, "kind": "context", "attrs_omitted": True}]
        for events, header in (
            (None, {"live": True}),
            (None, {"faults": [{"kind": "chain"}]}),
            (None, {"records": 9}),
            (self.events[1:], {}),
            (lost, {}),
            (bare, {}),
        ):
            with self.assertRaises(measures.MeasureError):
                measures.from_record(self.record(events, **header))

    def test_a_record_call_without_its_counts_is_refused(self):
        for key in ("inputTokens", "outputTokens"):
            event = fixtures.context(1)
            del event["attrs"][key]
            with self.assertRaises(measures.MeasureError, msg=key):
                measures.from_record(self.record([event]))

    def test_a_result_that_is_no_object_is_refused(self):
        for text in ('{"agent_result": "x"}', '{"agent_result": [1]}', "[]"):
            (self.trial / "result.json").write_text(text)
            with self.assertRaises(measures.MeasureError, msg=text):
                measures.from_result(self.trial)

    def test_a_link_in_the_sessions_is_refused(self):
        outside = fixtures.write_lines(self.folder / "outside.jsonl", [fixtures.answer("m9")])
        (self.trial / "agent" / "sessions" / "planted.jsonl").symlink_to(outside)
        with self.assertRaises(measures.MeasureError):
            measures.from_sessions(self.trial)

    def test_idle_turns_and_repeated_failures_of_a_recorded_trial(self):
        def step(key, text, failed):
            part = fixtures.command(f"c-{key}", text)
            return [fixtures.answer(key, [part]), fixtures.result_of(f"c-{key}", failed)]

        lines = [
            *step("m1", "make", True),
            fixtures.answer("m2", [{"type": "text", "text": "I will look."}]),
            *step("m3", "ls", False),
            *step("m4", "make", True),
            *step("m5", "make", True),
            *step("m6", "cat x", True),
            *step("m7", "make", False),
            fixtures.answer("m8", [{"type": "text", "text": "Done."}]),
        ]
        trial = fixtures.trial(self.folder / "b", lines)
        # A resumed session repeats the lines of the first: nothing counts twice.
        fixtures.write_lines(trial / "agent/sessions/projects/-app/t.jsonl", lines)
        found = measures.behaviour(trial)
        self.assertEqual((found.turns, found.idle_turns, found.repeated_failures), (8, 1, 2))

    def test_the_counts_do_not_depend_on_the_names_of_the_session_files(self):
        def step(key):
            return [fixtures.answer(key, [fixtures.command(f"c-{key}", "make")]),
                    fixtures.result_of(f"c-{key}", True)]  # fmt: skip

        first = [*step("m1"), fixtures.answer("m2")]
        resumed = [*first, *step("m3"), fixtures.answer("m4")]
        counts = []
        for names in (("a", "b"), ("b", "a")):
            trial = self.folder / "".join(names)
            for name, lines in zip(names, (first, resumed)):
                fixtures.write_lines(trial / "agent/sessions" / f"{name}.jsonl", lines)
            counts.append(measures.behaviour(trial))
        self.assertEqual(counts[0], counts[1])
        found = counts[0]
        self.assertEqual((found.turns, found.idle_turns, found.repeated_failures), (4, 0, 1))

    def test_only_a_cut_last_line_is_left_out(self):
        path = self.folder / "cut.jsonl"
        path.write_text('{"a": 1}\n{"b": ')
        self.assertEqual(measures.json_lines(path), [{"a": 1}])
        path.write_text('{"a": \n{"b": 1}\n')
        with self.assertRaises(measures.MeasureError):
            measures.json_lines(path)


if __name__ == "__main__":
    unittest.main()
