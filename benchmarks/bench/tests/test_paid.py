import json
import unittest
from decimal import Decimal

from aviary_bench import driver, guard, money, paid, standin
from test_driver import KEY, Gated, Person


class Asking:
    """A place that asks the stand-in, in the form of a place of a paid trial."""

    def __init__(self, side, run, key_goes_to=None):
        self.side, self._run = side, run
        self.key_goes_to = key_goes_to or paid.KEY_GOES_TO[side]

    def missing(self):
        return None

    def run(self, slot, gate, folder, key, authorised):
        return self._run(slot, gate, folder, key, authorised)


class PaidRunner(Gated):
    def refused(self, runner, text):
        person = Person(typed="100")
        with self.assertRaisesRegex(guard.Refused, text):
            driver.drive(self.both, Decimal(100), self.results, self.prices, runner, person)
        self.assertEqual(person.asked, [], "nothing is asked for")

    def setUp(self):
        super().setUp()
        self.both = driver.load_gate("G2", ["a", "b", "c"])
        price = {kind: Decimal(1) for kind in money.KINDS}
        self.prices = {"claude-sonnet-5-6": price, "claude-spike": price}

    def test_as_it_is_it_refuses_and_names_what_is_missing(self):
        self.refused(paid.PaidRunner(paid.PLACES), "side A.*side B")
        self.refused(paid.PaidRunner({}), "no place for side")

    def test_a_place_of_b_that_would_put_the_key_into_the_vm_is_refused(self):
        places = {"A": Asking("A", None), "B": Asking("B", None, key_goes_to="container")}
        self.refused(paid.PaidRunner(places), "side B must give the key to the gateway")

    def test_it_runs_nothing_without_a_typed_ceiling(self):
        ran = []
        runner = paid.PaidRunner({"A": Asking("A", lambda *a: ran.append(a))})
        slot = driver.Slot("a", 1, "A")
        for authorised in (None, True, Decimal(60)):
            with self.assertRaises(guard.Refused):
                runner(slot, self.both, self.results, KEY, authorised)
        self.assertEqual(ran, [])

    def test_a_whole_paid_gate_with_places_that_ask_the_stand_in(self):
        log = self.results / "requests.jsonl"
        with standin.start(log) as (port, check):
            run = standin.runner(port, check)
            runner = paid.PaidRunner({side: Asking(side, run) for side in "AB"})
            done = driver.drive(
                self.both, Decimal(100), self.results, self.prices, runner, Person(typed="100")
            )
        self.assertTrue(done)
        ledger = (self.results / "ledger.jsonl").read_text().splitlines()
        self.assertEqual(sum(json.loads(line)["type"] == "end" for line in ledger), 6)
        for path in self.results.rglob("*"):
            if path.is_file():
                self.assertNotIn(KEY.encode(), path.read_bytes(), path.name)


class Prices(unittest.TestCase):
    def test_the_models_of_the_gates_have_a_row_and_no_price_yet(self):
        rows = json.loads(money.PRICES.read_text())["models"]
        prices = money.load_prices()
        for model in ("claude-sonnet-5-6", "claude-opus-5-6"):
            self.assertEqual(set(rows[model]), set(money.KINDS))
            self.assertNotIn(model, prices)
