#!/usr/bin/env python3
"""Strict per-card TPC unlock plan parser/validator for install.sh --tpc-plan.

Plan syntax (one section per CMP 50HX, full PCI BDF):

    [0000:82:00.0]
    gpc_unlock = GPC2
    tpc_unlock = GPC0.TPC0,GPC1.TPC0,GPC2.TPC0,GPC2.TPC1,...

Only explicit TPC/GPC positions are accepted. Automatic modes such as
all-off/all-off-def are deliberately rejected in this mode: every TPC that
is not a healthy [OFF] must be screened by the operator before it is named
in a plan. For every GPC in gpc_unlock all six of its TPCs must be present
in tpc_unlock (the NVUU rc7 whole-GPC verifier requires a full GPC).
"""

from __future__ import annotations

import argparse
import glob
import os
import re
import sys
from pathlib import Path

BDF_RE = re.compile(
    r"^([0-9A-Fa-f]{4}):([0-9A-Fa-f]{2}):([0-9A-Fa-f]{2})\.([0-7])$"
)
GPC_RE = re.compile(r"^GPC([0-5])$", re.IGNORECASE)
TPC_RE = re.compile(r"^GPC([0-5])\.TPC([0-5])$", re.IGNORECASE)
MAX_CARDS = 9  # tx.ini plus t2.ini..t9.ini (same path length as \tx.ini)


class PlanError(ValueError):
    pass


def parse_bdf(raw: str, lineno: int | None = None) -> str:
    where = f" line {lineno}" if lineno is not None else ""
    match = BDF_RE.fullmatch(raw.strip())
    if not match:
        raise PlanError(
            f"{where.strip()}: BDF must be a full dddd:bb:dd.f hex address, "
            f"got {raw!r}"
        )
    segment, bus, dev, fun = (int(x, 16) for x in match.groups())
    if segment > 0xFFFF or bus > 0xFF or dev > 0x1F or fun > 7:
        raise PlanError(f"{where.strip()}: BDF {raw!r} is out of range")
    return f"{segment:04x}:{bus:02x}:{dev:02x}.{fun}"


def _parse_gpc_list(value: str, bdf: str) -> list[str]:
    out: list[str] = []
    seen: set[str] = set()
    for raw in value.split(","):
        token = raw.strip()
        if not token:
            raise PlanError(f"section [{bdf}]: empty token in gpc_unlock")
        match = GPC_RE.fullmatch(token)
        if not match:
            raise PlanError(
                f"section [{bdf}]: gpc_unlock accepts only GPC0..GPC5, "
                f"got {token!r}"
            )
        gpc = int(match.group(1))
        if gpc > 5:
            raise PlanError(f"section [{bdf}]: GPC{gpc} outside GPC0..GPC5")
        norm = f"GPC{gpc}"
        if norm in seen:
            raise PlanError(f"section [{bdf}]: duplicate gpc_unlock {norm}")
        seen.add(norm)
        out.append(norm)
    return out


def _parse_tpc_list(value: str, bdf: str) -> list[str]:
    out: list[str] = []
    seen: set[str] = set()
    for raw in value.split(","):
        token = raw.strip()
        if not token:
            raise PlanError(f"section [{bdf}]: empty token in tpc_unlock")
        match = TPC_RE.fullmatch(token)
        if not match:
            raise PlanError(
                f"section [{bdf}]: tpc_unlock accepts only explicit "
                f"GPCg.TPCt positions (no automatic modes), got {token!r}"
            )
        gpc, tpc = int(match.group(1)), int(match.group(2))
        if gpc > 5 or tpc > 5:
            raise PlanError(
                f"section [{bdf}]: {token} outside GPC0..GPC5/TPC0..TPC5"
            )
        norm = f"GPC{gpc}.TPC{tpc}"
        if norm in seen:
            raise PlanError(f"section [{bdf}]: duplicate tpc_unlock {norm}")
        seen.add(norm)
        out.append(norm)
    return out


def parse_plan_text(text: str) -> list[dict[str, str]]:
    sections: list[dict[str, object]] = []
    current: dict[str, object] | None = None

    for lineno, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("["):
            if not line.endswith("]"):
                raise PlanError(f"line {lineno}: malformed section header")
            bdf = parse_bdf(line[1:-1], lineno)
            if any(sec["bdf"] == bdf for sec in sections):
                raise PlanError(f"line {lineno}: duplicate section [{bdf}]")
            current = {"bdf": bdf, "keys": {}, "line": lineno}
            sections.append(current)
            continue
        if current is None:
            raise PlanError(f"line {lineno}: key outside of a [BDF] section")
        if "=" not in line:
            raise PlanError(f"line {lineno}: expected key = value")
        key, value = (part.strip() for part in line.split("=", 1))
        if key not in ("tpc_unlock", "gpc_unlock"):
            raise PlanError(
                f"line {lineno}: unknown key {key!r} "
                f"(only tpc_unlock and gpc_unlock are accepted)"
            )
        keys = current["keys"]
        assert isinstance(keys, dict)
        if key in keys:
            raise PlanError(
                f"line {lineno}: duplicate key {key} in [{current['bdf']}]"
            )
        if not value:
            raise PlanError(f"line {lineno}: empty value for {key}")
        keys[key] = value

    if not sections:
        raise PlanError("plan contains no [BDF] sections")
    if len(sections) > MAX_CARDS:
        raise PlanError(
            f"plan has {len(sections)} cards; at most {MAX_CARDS} are supported "
            "(tx.ini + t2.ini..t9.ini)"
        )

    result: list[dict[str, str]] = []
    for sec in sections:
        bdf = str(sec["bdf"])
        keys = sec["keys"]
        assert isinstance(keys, dict)
        if "tpc_unlock" not in keys:
            raise PlanError(f"section [{bdf}]: tpc_unlock is required")
        tpc_list = _parse_tpc_list(str(keys["tpc_unlock"]), bdf)
        gpc_list = (
            _parse_gpc_list(str(keys["gpc_unlock"]), bdf)
            if "gpc_unlock" in keys
            else []
        )
        tpc_set = set(tpc_list)
        for gpc in gpc_list:
            missing = [
                f"{gpc}.TPC{t}"
                for t in range(6)
                if f"{gpc}.TPC{t}" not in tpc_set
            ]
            if missing:
                raise PlanError(
                    f"section [{bdf}]: gpc_unlock {gpc} requires all six TPCs "
                    f"in tpc_unlock; missing {','.join(missing)}"
                )
        result.append(
            {
                "bdf": bdf,
                "gpc_unlock": ",".join(gpc_list),
                "tpc_unlock": ",".join(tpc_list),
            }
        )
    return result


def read_plan(path: str | os.PathLike[str]) -> list[dict[str, str]]:
    try:
        text = Path(path).read_text(encoding="utf-8")
    except OSError as exc:
        raise PlanError(f"cannot read plan {path}: {exc}") from exc
    except UnicodeDecodeError as exc:
        raise PlanError(f"plan {path} is not UTF-8: {exc}") from exc
    return parse_plan_text(text)


def system_bdfs() -> set[str]:
    found: set[str] = set()
    for dev in glob.glob("/sys/bus/pci/devices/*"):
        try:
            vendor = Path(dev, "vendor").read_text(encoding="ascii").strip()
            device = Path(dev, "device").read_text(encoding="ascii").strip()
        except OSError:
            continue
        if vendor.lower() == "0x10de" and device.lower() == "0x1e09":
            found.add(os.path.basename(dev).lower())
    return found


def coverage_errors(
    sections: list[dict[str, str]], present: set[str]
) -> list[str]:
    plan_bdfs = {sec["bdf"] for sec in sections}
    missing = sorted(plan_bdfs - present)
    extra = sorted(present - plan_bdfs)
    errors: list[str] = []
    if missing:
        errors.append(
            "plan lists CMP 50HX card(s) not present on this host: "
            + ", ".join(missing)
        )
    if extra:
        errors.append(
            "CMP 50HX card(s) on this host are missing from the plan: "
            + ", ".join(extra)
        )
    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Validate/emit a CMP 50HX per-card TPC unlock plan."
    )
    sub = parser.add_subparsers(dest="cmd", required=True)
    p_val = sub.add_parser("validate", help="validate plan syntax/coverage")
    p_val.add_argument("--cover-system", action="store_true")
    p_val.add_argument("plan")
    p_emit = sub.add_parser("emit", help="print TSV rows in plan order")
    p_emit.add_argument("plan")
    args = parser.parse_args(argv)

    try:
        sections = read_plan(args.plan)
        if args.cmd == "validate":
            if args.cover_system:
                errors = coverage_errors(sections, system_bdfs())
                if errors:
                    for err in errors:
                        print(f"ERROR: {err}", file=sys.stderr)
                    return 3
            print(
                f"OK {len(sections)} card(s): "
                + ", ".join(sec["bdf"] for sec in sections)
            )
            return 0
        if args.cmd == "emit":
            for sec in sections:
                gpc = sec["gpc_unlock"] or "-"
                print(f"{sec['bdf']}\t{gpc}\t{sec['tpc_unlock']}")
            return 0
    except PlanError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
