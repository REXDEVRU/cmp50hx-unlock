#!/usr/bin/env python3
"""Unit tests for linux-gen3/tpc_plan.py."""

from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import tpc_plan  # noqa: E402


def plan(*sections: str) -> str:
    return "\n".join(sections) + "\n"


class ParseTests(unittest.TestCase):
    def test_valid_plan_normalizes_and_preserves_order(self) -> None:
        text = plan(
            "# comment",
            "[0000:0A:00.0]",
            "gpc_unlock = gpc2",
            "tpc_unlock = GPC0.TPC0, gpc2.tpc0,GPC2.TPC1,GPC2.TPC2,"
            "GPC2.TPC3,GPC2.TPC4,GPC2.TPC5",
            "",
            "[0000:03:00.0]",
            "tpc_unlock = GPC1.TPC0",
        )
        sections = tpc_plan.parse_plan_text(text)
        self.assertEqual([s["bdf"] for s in sections], ["0000:0a:00.0", "0000:03:00.0"])
        self.assertEqual(sections[0]["gpc_unlock"], "GPC2")
        self.assertEqual(
            sections[0]["tpc_unlock"],
            "GPC0.TPC0,GPC2.TPC0,GPC2.TPC1,GPC2.TPC2,GPC2.TPC3,GPC2.TPC4,GPC2.TPC5",
        )
        self.assertEqual(sections[1]["gpc_unlock"], "")
        self.assertEqual(sections[1]["tpc_unlock"], "GPC1.TPC0")

    def test_duplicate_section(self) -> None:
        with self.assertRaises(tpc_plan.PlanError):
            tpc_plan.parse_plan_text(
                plan("[0000:82:00.0]\ntpc_unlock = GPC0.TPC0",
                     "[0000:82:00.0]\ntpc_unlock = GPC0.TPC0")
            )

    def test_duplicate_key(self) -> None:
        with self.assertRaises(tpc_plan.PlanError):
            tpc_plan.parse_plan_text(
                plan("[0000:82:00.0]\ntpc_unlock = GPC0.TPC0",
                     "tpc_unlock = GPC0.TPC1")
            )

    def test_unknown_key_and_bad_lines(self) -> None:
        for bad in (
            "[0000:82:00.0]\nfoo = 1\ntpc_unlock = GPC0.TPC0",
            "[0000:82:00.0]\nfoo = 1",
            "[0000:82:00.0]\ntpc_unlock",
            "tpc_unlock = GPC0.TPC0",
            "[0000:82:00.0",
            "[82:00.0]\ntpc_unlock = GPC0.TPC0",
            "[]\ntpc_unlock = GPC0.TPC0",
        ):
            with self.subTest(bad=bad), self.assertRaises(tpc_plan.PlanError):
                tpc_plan.parse_plan_text(bad + "\n")

    def test_empty_or_missing_sections(self) -> None:
        for bad in ("", "# only comments\n", "\n\n"):
            with self.subTest(bad=bad), self.assertRaises(tpc_plan.PlanError):
                tpc_plan.parse_plan_text(bad)

    def test_ranges_and_duplicates(self) -> None:
        for tpc in ("GPC6.TPC0", "GPC0.TPC6", "GPC0.TPC00", "GPC-1.TPC0"):
            with self.subTest(tpc=tpc), self.assertRaises(tpc_plan.PlanError):
                tpc_plan.parse_plan_text(
                    plan("[0000:82:00.0]", f"tpc_unlock = {tpc}")
                )
        for gpc in ("GPC6", "GPC01", "GPCX"):
            with self.subTest(gpc=gpc), self.assertRaises(tpc_plan.PlanError):
                tpc_plan.parse_plan_text(
                    plan(
                        "[0000:82:00.0]",
                        f"gpc_unlock = {gpc}",
                        "tpc_unlock = GPC0.TPC0",
                    )
                )
        with self.assertRaises(tpc_plan.PlanError):
            tpc_plan.parse_plan_text(
                plan("[0000:82:00.0]", "tpc_unlock = GPC0.TPC0,GPC0.TPC0")
            )
        with self.assertRaises(tpc_plan.PlanError):
            tpc_plan.parse_plan_text(
                plan(
                    "[0000:82:00.0]",
                    "gpc_unlock = GPC2,GPC2",
                    "tpc_unlock = GPC2.TPC0,GPC2.TPC1,GPC2.TPC2,"
                    "GPC2.TPC3,GPC2.TPC4,GPC2.TPC5",
                )
            )

    def test_automatic_modes_rejected(self) -> None:
        for value in ("all-off", "all-off-def", "all", "GPC0.TPC0,all-off"):
            with self.subTest(value=value), self.assertRaises(tpc_plan.PlanError):
                tpc_plan.parse_plan_text(
                    plan("[0000:82:00.0]", f"tpc_unlock = {value}")
                )

    def test_empty_tpc_and_empty_gpc_values(self) -> None:
        for text in (
            "[0000:82:00.0]\ntpc_unlock = ",
            "[0000:82:00.0]\ngpc_unlock = \ntpc_unlock = GPC0.TPC0",
            "[0000:82:00.0]\ntpc_unlock = GPC0.TPC0,",
        ):
            with self.subTest(text=text), self.assertRaises(tpc_plan.PlanError):
                tpc_plan.parse_plan_text(text + "\n")

    def test_whole_gpc_requires_all_six_tpcs(self) -> None:
        base = ["[0000:82:00.0]", "gpc_unlock = GPC2"]
        good_tpcs = [f"GPC2.TPC{i}" for i in range(6)]
        tpc_plan.parse_plan_text(
            plan(*base, "tpc_unlock = " + ",".join(good_tpcs))
        )
        for missing in good_tpcs:
            with self.subTest(missing=missing), self.assertRaises(tpc_plan.PlanError):
                tpc_plan.parse_plan_text(
                    plan(
                        *base,
                        "tpc_unlock = "
                        + ",".join(t for t in good_tpcs if t != missing),
                    )
                )

    def test_multiple_whole_gpcs(self) -> None:
        tpcs = [f"GPC{g}.TPC{t}" for g in (0, 2) for t in range(6)]
        sections = tpc_plan.parse_plan_text(
            plan(
                "[0000:82:00.0]",
                "gpc_unlock = GPC0,GPC2",
                "tpc_unlock = " + ",".join(tpcs),
            )
        )
        self.assertEqual(sections[0]["gpc_unlock"], "GPC0,GPC2")

    def test_max_nine_cards(self) -> None:
        good = "\n".join(
            f"[0000:{i:02x}:00.0]\ntpc_unlock = GPC0.TPC0" for i in range(9)
        )
        self.assertEqual(len(tpc_plan.parse_plan_text(good + "\n")), 9)
        too_many = good + "\n[0000:09:00.0]\ntpc_unlock = GPC0.TPC0\n"
        with self.assertRaises(tpc_plan.PlanError):
            tpc_plan.parse_plan_text(too_many)


class CoverageAndCliTests(unittest.TestCase):
    def sections(self) -> list[dict[str, str]]:
        return tpc_plan.parse_plan_text(
            plan("[0000:02:00.0]", "tpc_unlock = GPC0.TPC0")
        )

    def test_coverage_exact(self) -> None:
        sec = self.sections()
        self.assertEqual(tpc_plan.coverage_errors(sec, {"0000:02:00.0"}), [])
        self.assertTrue(tpc_plan.coverage_errors(sec, {"0000:81:00.0"}))
        self.assertTrue(tpc_plan.coverage_errors(sec, set()))
        self.assertEqual(
            len(
                tpc_plan.coverage_errors(
                    sec, {"0000:02:00.0", "0000:81:00.0"}
                )
            ),
            1,
        )

    def test_emit_cli(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp, "plan.conf")
            path.write_text(
                plan(
                    "[0000:82:00.0]",
                    "gpc_unlock = GPC2",
                    "tpc_unlock = GPC2.TPC0,GPC2.TPC1,GPC2.TPC2,"
                    "GPC2.TPC3,GPC2.TPC4,GPC2.TPC5",
                    "[0000:03:00.0]",
                    "tpc_unlock = GPC1.TPC0",
                ),
                encoding="utf-8",
            )
            out = subprocess.run(
                [sys.executable, str(HERE / "tpc_plan.py"), "emit", str(path)],
                check=True,
                capture_output=True,
                text=True,
            ).stdout.splitlines()
            self.assertEqual(
                out[0],
                "0000:82:00.0\tGPC2\t"
                "GPC2.TPC0,GPC2.TPC1,GPC2.TPC2,GPC2.TPC3,GPC2.TPC4,GPC2.TPC5",
            )
            self.assertEqual(out[1], "0000:03:00.0\t-\tGPC1.TPC0")
            bad = subprocess.run(
                [sys.executable, str(HERE / "tpc_plan.py"), "validate", str(path)],
                capture_output=False,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            # syntax-only validation must pass without looking at host GPUs
            self.assertEqual(bad.returncode, 0, bad.stderr)
            path.write_text(
                plan("[0000:82:00.0]", "tpc_unlock = all-off-def"), encoding="utf-8"
            )
            bad = subprocess.run(
                [sys.executable, str(HERE / "tpc_plan.py"), "validate", str(path)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(bad.returncode, 2)
            self.assertIn("ERROR", bad.stderr)
            missing = subprocess.run(
                [sys.executable, str(HERE / "tpc_plan.py"), "emit",
                 str(Path(tmp, "missing.conf"))],
                capture_output=True,
                text=True,
            )
            self.assertEqual(missing.returncode, 2)


if __name__ == "__main__":
    unittest.main(verbosity=2)
