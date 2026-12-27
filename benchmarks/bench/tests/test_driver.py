import dataclasses
import http.server
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from decimal import Decimal
from pathlib import Path
from unittest import mock

import fixtures
from aviary_bench import __main__, driver, guard, leaks, money, standin
from aviary_bench.ledger import Ledger, LedgerError

ROOT = Path(__file__).resolve().parents[3]
BENCH = ROOT / "benchmarks" / "bench"
PRICE = {"input": "1", "output": "1", "cacheRead": "1", "cacheWrite5m": "1", "cacheWrite1h": "1"}
PRICES = {
    name: {k: Decimal(v) for k, v in PRICE.items()}
    for name in ("claude-sonnet-5-6", "claude-spike")
}
KEY = "sk-test-not-a-real-key"


class Person(guard.Terminal):
    def __init__(self, real=True, typed="30", limit="yes"):
        self.real, self.typed, self.limit, self.asked, self.said = real, typed, limit, [], []

    def is_real(self):
        return self.real

    def say(self, text):
        self.said.append(text)

    def ask(self, prompt):
        self.asked.append(prompt)
        return self.limit if "limit" in prompt else self.typed

    def secret(self, prompt):
        self.asked.append(prompt)
        return KEY


class Trials:
    """A runner that calls nothing. Each trial costs `cost` by its own report."""

    def __init__(self, cost=1.0, outcomes=()):
        self.cost, self.outcomes, self.made = cost, list(outcomes), []

    def __call__(self, slot, gate, folder, key, authorised):
        self.made.append(slot.name)
        outcome = self.outcomes.pop(0) if self.outcomes else "done"
        if outcome == "interrupt":
            raise KeyboardInterrupt
        fixtures.trial(folder, [fixtures.answer("m")], {"cost_usd": self.cost})
        fixtures.recorded(folder)
        return driver.Ran(outcome)


class Gated(unittest.TestCase):
    def setUp(self):
        self.results = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.results)
        # Six trials of side B, a cap of 10, so a reserve of 11.
        gate = driver.load_gate("G2", ["a", "b", "c"])
        self.gate = dataclasses.replace(gate, sides=["B"], trials=2)

    def drive(self, runner, person=None, ceiling="30"):
        person = person or Person(typed=ceiling)
        if runner is not None:
            runner.missing = lambda sides: []
        done = driver.drive(
            self.gate, Decimal(ceiling), self.results, PRICES, runner, person
        )
        return done, person

    def spent(self):
        lines = (self.results / "ledger.jsonl").read_text().splitlines()
        return sum(Decimal(e["cost"]) for e in map(json.loads, lines) if e["type"] == "end")



class Driven(Gated):
    def test_without_a_terminal_or_the_typed_ceiling_no_trial_starts(self):
        for person in (Person(real=False), Person(typed="3"), Person(typed=""), Person(typed="yes")):
            runner = Trials()
            with self.assertRaises(guard.Refused):
                self.drive(runner, person)
            self.assertEqual(runner.made, [])
            self.assertNotIn("API key (not shown, not stored): ", person.asked)
        self.assertEqual(list(self.results.iterdir()), [])

    def test_without_the_confirmed_spending_limit_no_key_is_asked(self):
        for answer in ("", "y", "no"):
            runner, person = Trials(), Person(limit=answer)
            with self.assertRaisesRegex(guard.Refused, "limit"):
                self.drive(runner, person)
            self.assertEqual(runner.made, [])
            self.assertNotIn("API key (not shown, not stored): ", person.asked)

    def test_an_unknown_price_or_no_runner_asks_for_nothing(self):
        for prices, runner in (({}, Trials()), (PRICES, None)):
            person = Person()
            with self.assertRaises((guard.Refused, money.UnknownPrice)):
                driver.drive(self.gate, Decimal(30), self.results, prices, runner, person)
            self.assertEqual(person.asked, [])

    def test_it_stops_before_a_trial_that_could_pass_the_ceiling(self):
        runner = Trials(cost=10.0)
        done, _ = self.drive(runner, ceiling="31")  # 10, 20: 20 + 11 fits; 30 + 11 does not
        self.assertFalse(done)
        self.assertEqual(len(runner.made), 3)
        self.assertEqual(self.spent(), Decimal("30"))
        again = Trials(cost=10.0)
        self.drive(again, ceiling="31")
        self.assertEqual(again.made, [], "resumed: nothing fits")
        self.assertEqual(self.spent(), Decimal("30"))

    def test_the_ceiling_reached_on_the_first_trial_starts_none(self):
        runner = Trials()
        done, _ = self.drive(runner, ceiling="10")
        self.assertEqual((done, runner.made), (False, []))

    def test_a_stop_and_a_resume_count_each_trial_once(self):
        first = Trials(outcomes=["done", "done", "interrupt"])
        with self.assertRaises(KeyboardInterrupt):
            self.drive(first, ceiling="100")
        second = Trials()
        done, _ = self.drive(second, ceiling="100")
        self.assertTrue(done)
        # The third slot is made again, the two that were done are not.
        self.assertEqual(second.made, [s.name for s in driver.order(self.gate)][2:])
        self.assertEqual(self.spent(), Decimal(6) + Decimal("11.0"), "the lost one at its reserve")

    def test_a_resume_shows_the_money_before_it_asks(self):
        self.drive(Trials(), ceiling="100")
        order = []
        person = Person(typed="100")
        person.say = lambda text: order.append(text)
        ask = person.ask
        person.ask = lambda prompt: (order.append(prompt), ask(prompt))[1]
        self.drive(Trials(), person, ceiling="100")
        asked = next(i for i, text in enumerate(order) if "type the ceiling" in text)
        self.assertIn("$6.0000 spent, $94.0000 left", "\n".join(order[:asked]))

    def test_an_attempt_without_an_end_counts_at_its_reserve(self):
        ledger = Ledger(self.results / "l", {"gate": "x"})
        ledger.start("s.1", "s", Decimal(11))
        ledger.close()
        with open(self.results / "l", "a") as file:
            file.write('{"type": "end", "att')
        ledger = Ledger(self.results / "l", {"gate": "x"})
        ledger.close_lost()
        self.assertEqual(ledger.spent(), Decimal(11))
        with self.assertRaises(LedgerError):
            Ledger(self.results / "l", {"gate": "x"})  # held by the first
        ledger.close()
        with self.assertRaises(LedgerError):
            Ledger(self.results / "l", {"gate": "y"})

    def test_repeats_follow_the_rule_and_their_money_counts(self):
        outcomes = ["place-failed", "service-busy"] + ["done"] + ["lost"] * 3
        runner = Trials(outcomes=outcomes)
        done, _ = self.drive(runner, ceiling="100")
        self.assertFalse(done)
        first, second = [s.name for s in driver.order(self.gate)][:2]
        self.assertEqual(runner.made[:6], [first] * 3 + [second] * 3)
        self.assertEqual(self.spent(), Decimal(60), "five not done at the reserve, five done")

    def test_a_cost_that_is_not_known_stops_the_gate(self):
        def silent(slot, gate, folder, key, authorised):
            return driver.Ran("done")

        with self.assertRaisesRegex(guard.Refused, "not known"):
            self.drive(silent, ceiling="100")
        self.assertEqual(self.spent(), Decimal("11.0"))

    def test_a_model_without_a_price_stops_the_gate(self):
        def other(slot, gate, folder, key, authorised):
            fixtures.trial(folder, [fixtures.answer("m", model="claude-new")], {"cost_usd": 1})
            fixtures.recorded(folder)
            return driver.Ran("done")

        with self.assertRaises(money.UnknownPrice):
            self.drive(other, ceiling="100")
        self.assertEqual(self.spent(), Decimal("11.0"))

    def test_the_key_is_in_no_file(self):
        def careless(slot, gate, folder, key, authorised):
            Trials()(slot, gate, folder, key, authorised)
            (folder / "config.json").write_text(key)
            return driver.Ran("done")

        with self.assertRaisesRegex(guard.Refused, "config.json"):
            self.drive(careless, ceiling="100")
        for path in self.results.rglob("*"):
            if path.is_file():
                self.assertNotIn(KEY.encode(), path.read_bytes(), path.name)


class Keys(Gated):
    def test_a_key_left_by_a_crash_stops_the_start(self):
        (self.results / "trials" / "old").mkdir(parents=True)
        (self.results / "trials" / "old" / "env").write_text(KEY)
        runner = Trials()
        with self.assertRaisesRegex(guard.Refused, "env"):
            self.drive(runner, ceiling="100")
        self.assertEqual(runner.made, [])
        self.assertNotIn(KEY, (self.results / "trials" / "old" / "env").read_text())

    def test_every_trial_is_searched_again_at_the_end(self):
        def late(slot, gate, folder, key, authorised):
            earlier = sorted(folder.parent.iterdir())[0]
            if earlier != folder:
                (earlier / "late.log").write_text(key)
            return Trials()(slot, gate, folder, key, authorised)

        person = Person(typed="100")
        with self.assertRaisesRegex(guard.Refused, "late.log"):
            self.drive(late, person, ceiling="100")

    def test_a_hangup_or_a_termination_is_a_stop_and_the_leak_is_told(self):
        def died(*_):
            raise AssertionError("the driver did not handle the signal")

        for number in (signal.SIGHUP, signal.SIGTERM):
            self.addCleanup(signal.signal, number, signal.signal(number, died))

            def killed(slot, gate, folder, key, authorised):
                (folder / "env").write_text(key)
                os.kill(os.getpid(), number)
                time.sleep(1)

            person = Person(typed="100")
            with self.assertRaises(KeyboardInterrupt):
                self.drive(killed, person, ceiling="100")
            self.assertIn("the key was in", "\n".join(person.said))
            for path in self.results.rglob("env"):
                self.assertNotIn(KEY, path.read_text())
            self.assertEqual(signal.getsignal(number), died, "the old handler is back")
            shutil.rmtree(self.results)
            self.results.mkdir()


    def test_a_stop_during_the_search_starts_no_further_trial(self):
        search = leaks.scan
        for number in (signal.SIGINT, signal.SIGHUP, signal.SIGTERM):
            for during, trials in (("before", 0), ("after a trial", 1)):

                def stopped(folder, key):
                    if (folder.name == "trials") == (during == "before"):
                        os.kill(os.getpid(), number)
                        time.sleep(0.05)
                    return search(folder, key)

                runner = Trials()
                with mock.patch.object(leaks, "scan", stopped):
                    with self.assertRaises(KeyboardInterrupt, msg=(number, during)):
                        self.drive(runner, ceiling="100")
                self.assertEqual(len(runner.made), trials, (number, during))
                if trials:
                    self.assertEqual(self.spent(), Decimal(1), "written before the stop")
                shutil.rmtree(self.results)
                self.results.mkdir()

    def test_a_terminal_that_is_gone_stops_before_the_next_trial(self):
        runner, person = Trials(), Person(typed="100")
        person.say = guard.Terminal().say

        def written(*args, **kwargs):
            if runner.made:
                raise OSError("the terminal is gone")

        with mock.patch("builtins.print", written), self.assertRaises(OSError):
            self.drive(runner, person, ceiling="100")
        self.assertEqual(len(runner.made), 1)
        self.assertEqual(self.spent(), Decimal(1))


class Money(Gated):
    """What one trial is booked at."""

    def one(self, result=None, lines=None, record=(), outcome="done", never=False, side="B"):
        def runner(slot, gate, folder, key, authorised):
            if lines is not False:
                fixtures.trial(folder, lines or [fixtures.answer("m")], result)
            if record is not None and lines is not False:
                fixtures.recorded(folder, *record)
            return driver.Ran(outcome, never)

        gate = dataclasses.replace(self.gate, sides=[side], tasks=["a"], trials=1, task_count=[1, 1])
        person = Person(typed="100")
        runner.missing = lambda sides: []
        try:
            driver.drive(gate, Decimal(100), self.results, PRICES, runner, person)
        except guard.Refused:
            pass
        first = json.loads((self.results / "ledger.jsonl").read_text().splitlines()[2])
        shutil.rmtree(self.results)
        self.results.mkdir()
        return Decimal(first["cost"])

    def test_a_cost_that_is_not_all_there_is_booked_at_the_reserve(self):
        reserve = Decimal("11.0")
        bare = fixtures.answer("m")
        del bare["message"]["usage"]["output_tokens"]
        for result, lines in (
            (None, None),
            ({}, None),
            ({"cost_usd": "1"}, None),
            ({"cost_usd": 1}, [{"type": "user"}]),
            ({"cost_usd": 1}, [bare]),
            ("text", None),
        ):
            self.assertEqual(self.one(result, lines), reserve, (result, lines))
        self.assertEqual(self.one({"cost_usd": 1}, record=None), reserve, "no record")

    def test_what_is_not_done_is_booked_at_the_reserve(self):
        for outcome in ("service-busy", "lost", "place-failed"):
            self.assertEqual(self.one({"cost_usd": 1}, outcome=outcome), Decimal("11.0"), outcome)
        self.assertEqual(self.one(lines=False, outcome="place-failed"), Decimal("11.0"))
        self.assertEqual(self.one(lines=False, outcome="place-failed", never=True), 0)

    def test_a_place_that_never_started_but_has_a_cost_is_booked_at_the_reserve(self):
        for text in ('{"agent_result": {"cost_usd": 1}}', '{"agent_result": {"cost_usd": 0}}', "{"):

            def runner(slot, gate, folder, key, authorised):
                (folder / "result.json").write_text(text)
                return driver.Ran("place-failed", True)

            runner.missing = lambda sides: []
            gate = dataclasses.replace(self.gate, tasks=["a"], trials=1, task_count=[1, 1])
            driver.drive(gate, Decimal(100), self.results, PRICES, runner, Person(typed="100"))
            self.assertEqual(self.spent(), Decimal("33.0"), text)  # three attempts
            shutil.rmtree(self.results)
            self.results.mkdir()

    def test_the_largest_of_every_source_is_booked(self):
        million = 1_000_000  # one dollar
        twice = [fixtures.answer("m", output_tokens=3 * million), fixtures.answer("m")]
        self.assertEqual(self.one({"cost_usd": 1}, twice).quantize(Decimal(1)), 3)
        side = ({}, {"side": 1, "outputTokens": 4 * million})
        self.assertEqual(self.one({"cost_usd": 1}, record=side).quantize(Decimal(1)), 4)

    def test_side_a_is_booked_at_the_reserve_and_shows_what_it_reported(self):
        self.assertEqual(self.one({"cost_usd": 1}, record=None, side="A"), Decimal("11.0"))


class Addresses(unittest.TestCase):
    def test_every_address_but_the_stand_in_is_refused_without_a_typed_ceiling(self):
        guard.check_address("http://127.0.0.1:18711/v1/messages", 18711, None)
        for url in (
            "https://api.anthropic.com/v1/messages",
            "http://localhost:18711/v1/messages",
            "http://127.0.0.1:8080/v1/messages",
            "https://127.0.0.1:18711/",
            "http://127.0.0.1:18711@api.anthropic.com/",
            "http://api.anthropic.com/127.0.0.1:18711",
        ):
            with self.assertRaises(guard.Refused, msg=url):
                guard.check_address(url, 18711, None)
        with self.assertRaises(guard.Refused):
            guard.check_address("http://127.0.0.1:18711/", None, None)


class Command(unittest.TestCase):
    def setUp(self):
        self.work = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.work)
        prices = self.work / "prices.json"
        prices.write_text(json.dumps({"models": {"claude-sonnet-5-6": PRICE}}))
        tasks = [part for name in "abc" for part in ("--task", name)]
        self.paid = ["--gate", "G2", *tasks, "--prices", str(prices)]

    def command(self, *args):
        return subprocess.run(
            [sys.executable, "-m", "aviary_bench", *args],
            capture_output=True,
            text=True,
            stdin=subprocess.DEVNULL,
            env={"PYTHONPATH": str(BENCH), "PATH": os.environ["PATH"], "HOME": os.environ["HOME"]},
            timeout=300,
        )

    def test_a_paid_gate_without_a_terminal_refuses(self):
        ran = self.command(*self.paid)
        self.assertEqual(ran.returncode, 2, ran.stderr)
        self.assertIn("terminal", ran.stderr)

    def test_a_paid_gate_has_one_folder_outside_the_checkout(self):
        for extra in (["--results", str(self.work / "r")], ["--paid-root", str(self.work)]):
            ran = self.command(*self.paid, *extra)
            self.assertEqual(ran.returncode, 2, ran.stderr)
            self.assertIn(extra[0], ran.stderr)
        with mock.patch.object(driver, "drive", return_value=True) as drive:
            self.assertEqual(__main__.main(self.paid), 0)
            fixed = drive.call_args.args[2]
            self.assertFalse(fixed.is_relative_to(ROOT), fixed)
            self.assertEqual(__main__.main(self.paid, paid_root=self.work), 0)
            self.assertEqual(drive.call_args.args[2], self.work / "G2")

    def test_another_program_on_the_port_is_not_the_stand_in(self):
        class Other(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"a-word-of-its-own")

            def log_message(self, *args):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Other)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        with self.assertRaisesRegex(guard.Refused, "not the stand-in"):
            standin.verify(server.server_port, "the-word")

    @unittest.skipUnless(shutil.which("go"), "no Go to build the stand-in")
    def test_the_whole_gate_with_the_stand_in(self):
        results = self.work / "results"
        args = ("--gate", "standin", "--results", str(results))
        ran = self.command(*args)
        self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
        self.assertIn("Finished: ", ran.stdout)
        log = results / "standin-requests.jsonl"
        self.assertEqual(len(log.read_text().splitlines()), 8, "four trials, two calls each")
        ran = self.command(*args)
        self.assertEqual(ran.returncode, 0, ran.stderr)
        self.assertEqual(len(log.read_text().splitlines()), 8, "nothing is made twice")


if __name__ == "__main__":
    unittest.main()
