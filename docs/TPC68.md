# Whole-GPC unlock: 60 → 72 SM via two-pass PCIe FLR (NVUU rc7, `--tpc68`)

**Done and hardware-verified 2027-01-01 on a 20 GiB CMP 50HX (`dkpc`,
Ubuntu 24.04, kernel 7.0.0-44).** This builds on the
[+2 SM / 58 SM guide](TPC58.md): the in-place floorsweep path reaches
60 SM on this card (30/36 TPC). The remaining 12 SM sit in **GPC0**, a
whole GPC fused off at every layer. Shadow writes alone cannot reach it —
`GR_TOPO`/`RING_ENUM_GPC` report 5 GPCs and are latched once at
reset/DevInit. A volatile **two-pass PCIe FLR** re-runs DevInit with the
overridden shadows in place and re-latches the topology to 6 GPCs.

Unlike ArseniiGoPro10's Windows HS57 (68 SM on a 10 GiB card whose GPC4
TPC2 was defective), this card reached the full die: **72 SM / 36 TPC /
4608 CUDA**. The target GPC, its layer classification and the defective
bits differ per card — never copy another card's TPC list.

With a second 20 GiB CMP 50HX added later, the dkpc production end state
is **72 + 68 = 140 SM** (stock-locked was 56 + 56): card 1 full-die via
FLR, card 2 = healthy `[OFF]` cuts plus two individually screened DEF
TPCs (`GPC5.TPC0`, `GPC2.TPC4`); its `GPC3.TPC5` and `GPC2.TPC0` are
defective and stay off. See [Multi-GPU](#multi-gpu-two-nvuu-passes-verified-2027-01-01-second-cmp-50hx-added).

## The card (stock, locked boot)

Read-only diagnostic (`linux-gen3/cmp50hx-tpc-diag.py --verbose`, BAR0):
GPC0 is the whole-disabled GPC; every layer marks it off:

```text
whole-GPC: OPT=0x1 DEF=0x1 CP=0x1 CTRL=0x0 STATUS=0x1   (bit 0 = GPC0)
PES words=[7, 7, 7]                                      (GPC0 PES bits)
GPC0: OPT=0x3f STATUS=0x3f DEF=0x3f CP=0x3f              (all six TPCs DEF+CP)
topo: GR_TOPO=0x0a050005 RING_ENUM_GPC=5 PTOP_FS_STATUS=0x3f
healthy_OFF: GPC1.TPC0, GPC2.TPC0                        (the 56 -> 60 SM cuts)
```

Note the harder-than-HS57 case: the GPC0 TPC row is **all-DEF**, so NVUU
rc7's `gpc_unlock = all-off` auto-selection skips it ("rows that are not
all-DEF"). The explicit form is required: `gpc_unlock = GPC0` plus a TPC
layer that is allowed to touch DEF positions (`all-off-def` or an explicit
`GPCx.TPCy` list, which clears OPT/DEFECTIVE/DISABLE_CP bits for the named
positions). Verified live: with only `GPC0.TPC0` named, the post-FLR
topology already re-latched (`GR_TOPO=0xa050006`, `RING=6`), but rc7's
`pes-status` verification rejected the result — `PES_STATUS=0x6` is the
*correct* derived state when only PES0 of the new GPC carries a live TPC
(PES1/PES2 have no live TPC yet) — and the loader rolled back cleanly to
the stock 56 SM state (corrective FLR, shadows restored). With all six
TPCs named, `PES_STATUS=0` and the commit verifies. **Single-TPC FLR
probes therefore cannot pass rc7's verifier; probe by enabling the whole
GPC and screening the result with compute/RT tests instead.**

## Production configuration (this card)

`sudo bash ./install.sh --tpc68` (NVUU mode) writes, for this card:

```ini
gpc_unlock = GPC0
tpc_unlock = GPC0.TPC0,GPC0.TPC1,GPC0.TPC2,GPC0.TPC3,GPC0.TPC4,GPC0.TPC5,GPC1.TPC0,GPC2.TPC0
```

plus the usual `tpc_unlock` replacement semantics, `quadro = false`,
`fb_gb = 20` (20 GiB card) and the codec `chain_target`. The two lines are
generated, not hand-written:

```bash
sudo python3 linux-gen3/cmp50hx-tpc-diag.py --tpc68-config
```

Generation rules (`tpc68_config_lines()`): every GPC with a bit in
`STATUS_OPT_GPC (0x21C1C)` contributes `GPCx` to `gpc_unlock` and all six
of its TPCs to the explicit list; every healthy `[OFF]` TPC in the other
GPCs (the same rule as `u40x_tpc58_apply()`) is appended. It refuses when
no whole GPC is disabled — including on an already-unlocked card — so run
it from a stock/locked boot (before any NVUU unlock has been applied) or
read the cut map from a stock-boot diagnostic/ssdiag capture. With
`--tpc68`, the installer pins NVUU **v2.3.0-rc7** (zip SHA-256
`679641cc…`) instead of rc6; `CMP_NVUU_ZIP` must then be the rc7 zip.
On multi-GPU hosts the same explicit pass-1 config is chained into a
second NVUU pass (below), because one positional list cannot describe
per-card cut maps.

## What happens per boot (NVUU rc7 two-pass commit)

1. Pass 1 (all-gates payload): Row-0/1 re-sense, gates open,
   `EN_SW_OVERRIDE=1`; GPC layer clears the target GPC's
   OPT/CP/DEFECTIVE/CTRL latches and PES shadows; TPC layer clears the
   named TPCs' OPT/DEFECTIVE/DISABLE_CP bits; every write read back.
2. Stock signature restored, then **PCIe FLR** (DevCap `FLReset+` on this
   card). Fuse shadows and `EN_SW_OVERRIDE` survive FLR; FEAT_PLM/SS0/SS1
   are cleared. DevInit re-runs and re-latches `GR_TOPO`/`RING_ENUM_GPC`.
3. Post-FLR verification: `STAT_GPC`, all shadow layers, `GR_TOPO`
   GPC count, `RING_ENUM_GPC`, `GR_GPC_UNIT`. Any mismatch → fail-closed
   rollback (shadows restored + corrective FLR) and a stock handoff.
4. Pass 2: FWSEC/Booter re-ignition restores FEAT/SS0/SS1 and the stock
   signature; ReBAR pair re-applied and read back.
5. Chain to the codec+RT stage (gates left open), then the OS loader.
   Patch 11 accepts the handoff (`FEAT_PLM=0xFFFFFFFF` NVUU variant);
   no Xid observed.

All state is volatile: a full power cycle without the NVUU-rc7 boot entry
returns the card to the stock 60-SM-capable/56-SM-locked map. No OTP burn,
no `FUSE_WDATA`/`CMD_WRITE`, no SPI/VBIOS writes at any point.

## Verification (dkpc, 2027-01-01, three consecutive 72 SM boots)

| Check | Result |
|---|---|
| `GR_TOPO` / `RING_ENUM_GPC` | `0xa050006` / `6` (was `0xa050005` / `5`) |
| `ssdiag`-equivalent BAR0 map | 36/36 TPC, `STATUS_OPT_TPC=[0,0,0,0,0,0]`, `PTOP_FS_STATUS=0x1c` |
| CUDA SM count (driver API) | **72** |
| Compute screen (`tools/cuda_check/ptx_check.py`, no nvcc needed) | FP32 chain, FP64 chain, INT32 mix, atomicAdd — all bit-exact over 1M elements, `bad=0` |
| Vulkan RT hit-map (`tools/rt-bench --mode hitmap`) | PASS, 0 unexpected pixels; ray-query stress 3× PASS |
| NVDEC/NVENC + RT stage logs | `RESULT PASS` + `RT RESULT PASS` (NVJPG 0/1) on every 72 SM boot |
| Kernel log | no NVRM Xid |

The six formerly-DEF TPCs showed no compute or RT defect in the screens
above; treat that as this card's result, not a fleet guarantee.

## Multi-GPU: two NVUU passes (verified 2027-01-01, second CMP 50HX added)

One `tx.ini` cannot describe two cards with different cut maps: the
explicit pass-1 list is invalid on a card whose GPC0 is active (rc7
resolves the whole plan to zero writes, `InvalidSelection`; the card
still gets the SS selector unlock). With `--tpc68` on a multi-GPU host
the installer therefore deploys a **second NVUU pass**:

- Pass 1 (`tx.ini`, unchanged): `gpc_unlock` + explicit list for the
  FLR-target card; `chain_target` points at the pass-2 binary.
- Pass 2 (`50HXUNLK-NVUU2.EFI`): the same rc7 binary with the embedded
  config path byte-patched `\tx.ini` → `\t2.ini` (same length; the
  patch asserts the 7 narrow + 1 wide occurrences and aborts the install
  on any other layout; patched SHA-256 `98867e23…`). It reads `\t2.ini`
  (`tpc_unlock = all-off`, no `gpc_unlock`) and chains to the codec stage.

Pass 2 on the already-unlocked FLR card resolves to no changes; on the
other cards it applies their healthy `[OFF]` TPCs and leaves the gates
open for the codec stage. Verified on dkpc with a second 20 GiB CMP 50HX
(stock map: no whole-disabled GPC, healthy `[OFF]` = `GPC0.TPC0`,
`GPC0.TPC2`, `GPC1.TPC0`, `GPC4.TPC0`): **72 + 64 SM** with the installer
default, across two cold boots, PTX compute screen PASS on both devices,
RT hit-map PASS on both, NVENC PASS on both (`ffmpeg h264_nvenc` rc=0),
codec+RT logs PASS ×2, no Xid. Total 136 SM (68 TPC) vs 112 SM stock-locked.

That card also has four DEF-classified TPCs (`GPC2.TPC0`, `GPC2.TPC4`,
`GPC3.TPC5`, `GPC5.TPC0`). Enabling all of them (`all-off-def` in
`t2.ini`) reaches 72 SM by topology but two units are defective:
`GPC3.TPC5` hard-faults (Xid 31 MMU Fault in GPC3 across compute, RT and
NVENC processes) and `GPC2.TPC0` silently returns wrong results
(deterministic ~216-240 bad threads per 1M in the PTX screen, no Xid).
Screened one by one via explicit pass-2 lists, `GPC5.TPC0` and
`GPC2.TPC4` are clean. The dkpc production `t2.ini` therefore names,
besides the healthy four, exactly those two:
`tpc_unlock = GPC0.TPC0,GPC0.TPC2,GPC1.TPC0,GPC4.TPC0,GPC5.TPC0,GPC2.TPC4`
→ **72 + 68 SM** (140 total), verified with the full screen set
(PTX PASS both, hit-map/stress PASS, NVENC rc=0 both, no Xid, persistence boot).
The installer's pass-2 default remains healthy `all-off`; turning on
DEF TPCs is a manual, screened `t2.ini` edit per card — never fleet-wide
on trust.

## Rollback

Cold power cycle drops to stock. To remove the path permanently: restore
the pre-`--tpc68` `tx.ini` (drop `gpc_unlock`, back to
`tpc_unlock = all-off`) and the rc6 `50HXUNLK-NVUU.EFI`, or simply remove
the NVUU boot entry — the next boot is the stock locked card.

## Limits

- Verified on two CMP 50HX cards in one host; cut maps and defective TPCs differ per card. Always
  generate the list from the target card's own diagnostic and run the
  compute + hit-map screens before trusting new SMs.
- Multi-GPU `--tpc68` uses the two-pass deployment below: pass 1 FLRs
  only the first (BDF order) card with a whole-disabled GPC; pass 2 applies
  healthy all-off to every card. A second whole-disabled GPC on another
  card stays off in pass 1, and DEF-classified TPCs in active GPCs of
  other cards stay off unless explicitly named in `t2.ini` after
  screening that card (two of dkpc card 2's four DEF TPCs are defective).
- Windows/HS57-style deployment is not covered here; this path was
  verified on Linux (Ubuntu 24.04, driver 610.43.03) with the patched
  module + patch 11.
- Power/thermals: +12 SM raises load power; the 170 W default cap was
  used for all verification above. Do not raise limits on a partially
  unpopulated CMP power stage without thermal checks.

See also: [TPC58 guide](TPC58.md) (in-place floorsweep path),
[`linux-gen3/cmp50hx-tpc-diag.py`](../linux-gen3/cmp50hx-tpc-diag.py),
[`tools/cuda_check/`](../tools/cuda_check/README.md),
[`tools/rt-bench/`](../tools/rt-bench/README.md).
