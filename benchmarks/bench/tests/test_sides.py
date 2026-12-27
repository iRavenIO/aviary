import json
import tempfile
import unittest
from pathlib import Path

from aviary_bench import sides


class SideFiles(unittest.TestCase):
    def test_two_starts_give_the_same_configuration(self):
        for name in sides.NAMES:
            self.assertEqual(sides.digest(sides.load(name)), sides.digest(sides.load(name)))

    def test_nothing_is_taken_twice_or_by_another_name(self):
        with tempfile.TemporaryDirectory() as folder:
            text = (sides.SIDES_DIR / "side-a.json").read_text()
            for bad in (text.replace('"harbor"', '"harbour"'), text.replace("{", '{"harbor": "1",', 1)):
                Path(folder, "side-a.json").write_text(bad)
                with self.assertRaises(sides.SideError):
                    sides.load("A", Path(folder))

    def test_side_b_differs_from_side_a_in_the_place_only(self):
        found = sides.differences(sides.load("A"), sides.load("B"))
        self.assertTrue(found)
        self.assertEqual([path for path in found if not path.startswith("place.")], [])
        self.assertNotIn("place.context.sift", found, "side B has every optimisation off")

    def test_side_c_is_side_b_with_sift(self):
        found = sides.differences(sides.load("B"), sides.load("C"))
        self.assertEqual(found, ["place.context.sift"])

    def test_the_certificate_variables_are_those_of_the_place(self):
        source = (sides.SIDES_DIR.parent.parent / "harbor/aviary_harbor/environment.py").read_text()
        names = source.split("BUNDLE_VARIABLES = (", 1)[1].split(")", 1)[0]
        self.assertEqual(
            sorted(sides.load("B")["place"]["certificateVariables"]),
            sorted(part.strip().strip('"') for part in names.split(",") if part.strip()),
        )


if __name__ == "__main__":
    unittest.main()
