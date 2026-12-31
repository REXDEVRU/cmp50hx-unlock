#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Read-only CMP 50HX TPC fuse/OPT map diagnostic.

Reads the BAR0 TPC fuse registers for every 10de:1e09 card and reports which
[OFF] TPCs are healthy enough for the TPC all-off EFI path.  It never writes
GPU registers and does not require the NVIDIA driver to be unloaded.

The healthy-[OFF] rule mirrors u40x_tpc58_apply() from the EFI payload:
OPT=1, DEFECTIVE=0, DISABLE_CP=0, CTRL=0, STATUS==OPT, and no poisoned value.
Each TPC contains two SMs.
"""

import glob
import mmap
import os
import struct
import sys

OPT = [0x21760, 0x21764, 0x21768, 0x2176C, 0x21770, 0x21774]
CTRL = [0x21838, 0x2183C, 0x21840, 0x21844, 0x21848, 0x2184C]
STATUS = [0x21C38, 0x21C3C, 0x21C40, 0x21C44, 0x21C48, 0x21C4C]
DEF = [0x215C8, 0x21508, 0x2150C, 0x21514, 0x21564, 0x215AC]
CP = [0x21230, 0x21504, 0x215F4, 0x215A0, 0x214C4, 0x214CC]

FLOORSWEEP_PLM = 0x210DC
EN_SW_OVERRIDE = 0x21040
FUSE_WDATA = 0x2100C
GPC_DISABLE = 0x21C1C
MAP_LEN = 0x90000


def pop6(value):
    return bin(value & 0x3F).count("1")


def poisoned(value):
    return value == 0xFFFFFFFF or (value & 0xFFFF0000) == 0xBADF0000


def find_cards():
    cards = []
    for dev in sorted(glob.glob("/sys/bus/pci/devices/*")):
        try:
            with open(os.path.join(dev, "vendor"), encoding="ascii") as f:
                vendor = f.read().strip()
            with open(os.path.join(dev, "device"), encoding="ascii") as f:
                device = f.read().strip()
        except OSError:
            continue
        if vendor == "0x10de" and device == "0x1e09":
            cards.append(os.path.basename(dev))
    return cards


def read_card(bdf):
    path = f"/sys/bus/pci/devices/{bdf}/resource0"
    fd = os.open(path, os.O_RDONLY)
    try:
        with mmap.mmap(fd, MAP_LEN, access=mmap.ACCESS_READ) as mm:
            def rd(off):
                return struct.unpack_from("<I", mm, off)[0]

            active_tpc = 36
            healthy = 0
            healthy_bits = []
            rows = []
            for g in range(6):
                opt = rd(OPT[g])
                status = rd(STATUS[g])
                ctrl = rd(CTRL[g])
                defect = rd(DEF[g])
                cp = rd(CP[g])
                active_tpc -= pop6(status)
                valid = (
                    not any(poisoned(v) for v in (opt, status, ctrl, defect, cp))
                    and status == opt
                    and ctrl == 0
                )
                mask = (opt & ~(defect | cp) & 0x3F) if valid else 0
                for t in range(6):
                    if mask & (1 << t):
                        healthy_bits.append(f"GPC{g}.TPC{t}")
                healthy += pop6(mask)
                rows.append((g, opt, status, ctrl, defect, cp, pop6(mask)))

            return {
                "bdf": bdf,
                "gates": (
                    rd(FLOORSWEEP_PLM),
                    rd(EN_SW_OVERRIDE),
                    rd(FUSE_WDATA),
                    rd(GPC_DISABLE),
                ),
                "rows": rows,
                "active_tpc": active_tpc,
                "healthy_tpc": healthy,
                "healthy_bits": healthy_bits,
            }
    finally:
        os.close(fd)


def main():
    cards = find_cards()
    if not cards:
        print("No CMP 50HX (10de:1e09) cards found.", file=sys.stderr)
        return 1

    total_active = 0
    total_healthy = 0
    verbose = "--verbose" in sys.argv[1:]
    print("Read-only CMP 50HX TPC fuse/OPT map (BAR0, no writes)")
    for bdf in cards:
        try:
            card = read_card(bdf)
        except OSError as exc:
            print(f"{bdf}: cannot read resource0: {exc}", file=sys.stderr)
            return 1

        active = card["active_tpc"]
        healthy = card["healthy_tpc"]
        total_active += active
        total_healthy += healthy
        fs, en, wdata, gpc_dis = card["gates"]
        print(f"\n=== {bdf}")
        print(
            f"  gates: FLOORSWEEP_PLM={fs:#010x} EN_SW_OVERRIDE={en:#010x} "
            f"FUSE_WDATA={wdata:#010x} GPC_DISABLE={gpc_dis:#010x}"
        )
        if verbose:
            for g, opt, status, ctrl, defect, cp, count in card["rows"]:
                print(
                    f"  GPC{g}: OPT={opt:#010x} STATUS={status:#010x} "
                    f"CTRL={ctrl:#010x} DEF={defect:#010x} CP={cp:#010x} "
                    f"healthy_OFF={count}"
                )
        else:
            print(
                "  healthy_OFF: "
                + (", ".join(card["healthy_bits"]) if card["healthy_bits"] else "NONE")
            )
        print(
            f"  active={active} TPC / {active * 2} SM; "
            f"healthy_OFF={healthy} TPC / +{healthy * 2} SM; "
            f"potential={active + healthy} TPC / {(active + healthy) * 2} SM"
        )

    print(
        f"\nTOTAL: active={total_active} TPC / {total_active * 2} SM; "
        f"healthy_OFF={total_healthy} TPC / +{total_healthy * 2} SM; "
        f"potential={total_active + total_healthy} TPC / "
        f"{(total_active + total_healthy) * 2} SM"
    )
    print(
        "NOTE: TPC all-off is opt-in and experimental above 60 SM per card; "
        "validate with a cold boot, CUDA SM count, stress test and benchmarks."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
