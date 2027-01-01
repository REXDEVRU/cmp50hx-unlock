#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Host unit tests for the pure helpers in cmp50hx-tpc-diag.py.

Run: python3 linux-gen3/test_tpc_diag.py
No GPU or root needed: tpc68_config_lines() is fed synthetic stock maps
recorded from real cards.
"""
import importlib.util
import pathlib
import sys

spec = importlib.util.spec_from_file_location(
    "tpc_diag", pathlib.Path(__file__).with_name("cmp50hx-tpc-diag.py")
)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


def card(gpc_status, healthy_bits):
    return {
        "gates": (0xFFFFFFFF, 0, 0, gpc_status),
        "healthy_bits": healthy_bits,
    }


def main():
    # dkpc stock map (2027-01-01, verified live): GPC0 whole-disabled,
    # healthy [OFF] = GPC1.TPC0 + GPC2.TPC0. This is the exact production
    # tx.ini pair that produced 72 SM through NVUU rc7 two-pass FLR.
    lines, reason = mod.tpc68_config_lines(
        card(0x1, ["GPC1.TPC0", "GPC2.TPC0"])
    )
    assert reason is None, reason
    assert lines == [
        "gpc_unlock = GPC0",
        "tpc_unlock = GPC0.TPC0,GPC0.TPC1,GPC0.TPC2,GPC0.TPC3,"
        "GPC0.TPC4,GPC0.TPC5,GPC1.TPC0,GPC2.TPC0",
    ], lines

    # No whole-GPC disabled (already unlocked or card-A topology): refuse.
    lines, reason = mod.tpc68_config_lines(card(0x0, ["GPC0.TPC0"]))
    assert lines is None and "no whole-GPC" in reason

    # A healthy bit inside the disabled GPC is not duplicated.
    lines, _ = mod.tpc68_config_lines(
        card(0x10, ["GPC4.TPC0", "GPC2.TPC5"])
    )
    assert lines[0] == "gpc_unlock = GPC4"
    assert lines[1].count("GPC4.TPC0") == 1
    assert lines[1].endswith("GPC2.TPC5")

    # Two disabled GPCs (STATUS bits 0 and 4): both listed, TPCs named once.
    lines, _ = mod.tpc68_config_lines(card(0x11, []))
    assert lines[0] == "gpc_unlock = GPC0,GPC4"
    assert lines[1].count("GPC0.TPC0") == 1
    assert lines[1].count("GPC4.TPC5") == 1

    print("PASS: tpc68_config_lines synthetic-map cases")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
