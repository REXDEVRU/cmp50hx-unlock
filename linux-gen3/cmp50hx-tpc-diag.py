#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Read-only CMP 50HX TPC fuse/OPT map diagnostic.

Reads the BAR0 TPC fuse registers for every 10de:1e09 card and reports which
[OFF] TPCs are healthy enough for the TPC all-off EFI path.  It never writes
GPU registers and does not require the NVIDIA driver to be unloaded.

The healthy-[OFF] rule mirrors u40x_tpc58_apply() from the EFI payload:
OPT=1, DEFECTIVE=0, DISABLE_CP=0, CTRL=0, STATUS==OPT, and no poisoned value.
Each TPC contains two SMs.

With --verbose it also prints the whole-GPC layer registers (GPC OPT/DEF/CP/
CTRL/STATUS, the three PES words, CTRL and STATUS) and the DevInit-latched
topology registers (GR_TOPO, RING_ENUM_GPC, PTOP_FS_STATUS). Those are the
inputs for deciding whether a whole-GPC two-pass FLR unlock (HS57-style)
applies to a card: a GPC missing from GR_TOPO cannot be re-enabled by shadow
writes alone, because the topology is latched once at reset/DevInit.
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
MAP_LEN = 0x410000

# Whole-GPC layer (HS57 FLR probe set): per-GPC bits in the GPC words,
# per-PES words with one bitfield per GPC each.
GPC_OPT = 0x21350
GPC_DEF = 0x215C4
GPC_CP = 0x2122C
GPC_CTRL = 0x2181C
PES_WORDS = [0x21690, 0x21694, 0x21698]
PES_CTRL = 0x219CC
PES_STATUS = 0x21DCC

# DevInit-latched topology (read-only expectations after an FLR relatch).
GR_TOPO = 0x409604
RING_ENUM_GPC = 0x120078
PTOP_FS_STATUS = 0x22470


def pop6(value):
    return bin(value & 0x3F).count("1")


def tpc68_config_lines(card):
    """tx.ini lines for a whole-GPC two-pass FLR unlock (NVUU rc7).

    Pure function over the read_card() dict so it can be unit-tested with a
    synthetic stock map. The explicit TPC list names every TPC of each
    whole-GPC-disabled GPC (the FLR target) plus every healthy [OFF] TPC in
    the remaining GPCs, mirroring what the verified dkpc card needed:
    GPC0 (whole disabled, all-DEF ROW) + GPC1.TPC0 + GPC2.TPC0.

    Returns (lines, None) or (None, reason). The card must be in stock
    (locked) state: after an NVUU all-off boot the disabled GPC may already
    be gone from STATUS_OPT_GPC and this correctly refuses.
    """
    gpc_dis = card["gates"][3] & 0x3F
    disabled = [g for g in range(6) if gpc_dis & (1 << g)]
    if not disabled:
        return None, (
            "no whole-GPC disabled in STATUS_OPT_GPC; --tpc68 does not "
            "apply (run from a stock/locked boot, before any NVUU unlock)"
        )
    tpcs = []
    for g in disabled:
        tpcs.extend(f"GPC{g}.TPC{t}" for t in range(6))
    for bit in card["healthy_bits"]:
        # healthy_bits are "GPC<g>.TPC<t>"; skip any already covered above.
        g = int(bit[3])
        if g not in disabled:
            tpcs.append(bit)
    lines = [
        "gpc_unlock = " + ",".join(f"GPC{g}" for g in disabled),
        "tpc_unlock = " + ",".join(tpcs),
    ]
    return lines, None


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
        map_len = min(os.fstat(fd).st_size, MAP_LEN)
        with mmap.mmap(fd, map_len, access=mmap.ACCESS_READ) as mm:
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
                "gpc_layer": (
                    rd(GPC_OPT),
                    rd(GPC_DEF),
                    rd(GPC_CP),
                    rd(GPC_CTRL),
                ),
                "pes": (
                    [rd(off) for off in PES_WORDS],
                    rd(PES_CTRL),
                    rd(PES_STATUS),
                ),
                "topo": (
                    rd(GR_TOPO) if map_len > GR_TOPO else None,
                    rd(RING_ENUM_GPC) if map_len > RING_ENUM_GPC else None,
                    rd(PTOP_FS_STATUS),
                ),
            }
    finally:
        os.close(fd)


def main():
    if "--tpc68-config" in sys.argv[1:]:
        cards = find_cards()
        if not cards:
            print("tpc68-config: no CMP 50HX cards found", file=sys.stderr)
            return 2
        # Pass-1 (FLR) config targets the first card (BDF order) that has a
        # whole-GPC disabled; other cards get SS-only from pass 1 and their
        # healthy [OFF] TPCs from the pass-2 all-off run (see docs/TPC68.md).
        chosen = None
        for bdf in cards:
            try:
                card = read_card(bdf)
            except OSError as exc:
                print(
                    f"tpc68-config: cannot read resource0: {exc}",
                    file=sys.stderr,
                )
                return 2
            lines, reason = tpc68_config_lines(card)
            if lines is not None:
                chosen = (bdf, lines)
                break
        if chosen is None:
            print(
                "tpc68-config: no whole-GPC disabled on any card; --tpc68 "
                "does not apply (run from a stock/locked boot, before any "
                "NVUU unlock)",
                file=sys.stderr,
            )
            return 2
        if len(cards) > 1:
            print(
                f"tpc68-config: pass-1 FLR target is {chosen[0]} "
                f"({len(cards)} cards present)",
                file=sys.stderr,
            )
        for line in chosen[1]:
            print(line)
        return 0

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
        gpc_opt, gpc_def, gpc_cp, gpc_ctrl = card["gpc_layer"]
        pes_words, pes_ctrl, pes_status = card["pes"]
        gr_topo, ring_gpc, ptop_fs = card["topo"]
        print(
            f"  whole-GPC: OPT={gpc_opt:#x} DEF={gpc_def:#x} CP={gpc_cp:#x} "
            f"CTRL={gpc_ctrl:#x} STATUS={gpc_dis:#x} "
            f"PES={pes_words} PES_CTRL={pes_ctrl:#x} PES_STATUS={pes_status:#x}"
        )
        print(
            f"  topo: GR_TOPO={gr_topo!r} RING_ENUM_GPC={ring_gpc!r} "
            f"PTOP_FS_STATUS={ptop_fs!r}"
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
