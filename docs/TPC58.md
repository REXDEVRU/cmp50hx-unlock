# CMP 50HX +2 SM (56 → 58) via TPC floorsweep

[Русская версия](TPC58_RU.md)

An **opt-in** pre-OS UEFI build that recovers **all healthy fuse/OPT-disabled
TPCs** (`[OFF]`, never `[DEF]`) on the CMP 50HX (TU102, `10de:1e09`) — the
same `tpc_unlock=all-off` policy as `physicsdolphin/nv-uefi-unlocker` RC6.
No kernel patches, no VBIOS/SPI flash, no eFuse programming — the volatile
fuse-shadow overrides are replayed by the ESP EFI on every boot.

Hardware-verified on 2026-12-30 on two 20 GiB CMP 50HX cards
(`10de:1e09 / 10de:1554`, VBIOS `90.02.60.00.1a`, `PMC_BOOT_0=0x162000a1`,
Windows 10 21H2, driver 616.92 / GSP 615.71.08, WSL2): card A gives
**58 SM**, card B gives **60 SM (30/36 TPC, 3840 CUDA)**.

## Why it is per-card

TU102 has `6 GPC × 6 TPC × 2 SM = 36 TPC / 72 SM` full die. The CMP 50HX
ships with 8 TPC cut; **some cuts are SKU/OPT `[OFF]` (healthy silicon) and
some are `[DEF]` (real manufacturing defects)**. Only `[OFF]` TPCs with
`DEFECTIVE=0` and `DISABLE_CP=0` may be re-enabled. Forcing a `[DEF]` TPC
produces `CUDA_ERROR_ILLEGAL_ADDRESS`, FP16 NaN/Inf, Xid 31, or PRI-ring
deadlock (`0xbadf2025` → Xid 120/119/154 → hard reset), as documented by
`physicsdolphin/nv-uefi-unlocker` rc5.

The cut map is **different on every card**, even on the same SKU. The
verified host's stock matrix (`ssdiag 0.9.14`):

```text
        TPC0  TPC1  TPC2  TPC3  TPC4  TPC5   active
GPC0  [OFF] [ ON] [OFF] [ ON] [ ON] [ ON]   4 TPC / 8 SM
GPC1  [OFF] [ ON] [ ON] [ ON] [ ON] [ ON]   5 TPC / 10 SM
GPC2  [DEF] [ ON] [ ON] [ ON] [DEF] [ ON]   4 TPC / 8 SM
GPC3  [ ON] [ ON] [ ON] [ ON] [ ON] [DEF]   5 TPC / 10 SM
GPC4  [OFF] [ ON] [ ON] [ ON] [ ON] [ ON]   5 TPC / 10 SM
GPC5  [DEF] [ ON] [ ON] [ ON] [ ON] [ ON]   5 TPC / 10 SM
total: 28/36 TPC = 56/72 SM
cuts: 4 fuse/OFF, 4 protected DEF
```

A **second** 20 GiB `10de:1e09 / 10de:1554` card had a different cut map:

```text
GPC0  [DEF] [DEF] [DEF] [DEF] [DEF] [DEF]   0 TPC (GPC disabled)
GPC1  [OFF] [ ON] [ ON] [ ON] [ ON] [ ON]   5 TPC / 10 SM
GPC2  [OFF] [ ON] [ ON] [ ON] [ ON] [ ON]   5 TPC / 10 SM
GPC3..GPC5 all [ON]                         6 TPC / 12 SM each
cuts: 2 fuse/OFF, 6 protected DEF
```

For comparison, the `ArseniiGoPro10/cmp50hx-display-unlock` HS56 sample had
a clean `[OFF]` at `GPC2.TPC5` (+2 SM) and a DXR-defective `GPC5.TPC1`, so
its target address is **not** valid on every 50HX.

The `--tpc58` build is **adaptive `all-off`**: `u40x_tpc58_apply()` scans
`g = 0..5` for every healthy `[OFF]` bit
(`mask = OPT & ~(DEFECTIVE | DISABLE_CP) & 0x3F`, `STATUS == OPT`, `CTRL == 0`)
and clears them one bit at a time, each with readback and restore-on-failure
(stopping edits on the first mismatch). Card A recovers 1 TPC → **58 SM**;
card B recovers `GPC1.TPC0` + `GPC2.TPC0` → **60 SM**. Cards with no healthy
`[OFF]` TPC log `NO-GO` with zero writes.

## Prerequisites and preflight

Read-only on the target OS (Windows `ssdiag 0.9.14` or Linux
`diag-unlock.py`):

1. Confirm `PMC_BOOT_0=0x162000a1` (TU102) and 6/6 active GPCs
   (`STATUS_OPT_GPC 0x21C1C=0`, `RING_ENUM_GPC 6`).
2. Identify a healthy `[OFF]` TPC: `STATUS=1`, `OPT=1`, `CTRL=0`,
   `DEFECTIVE=0`, `DISABLE_CP=0`.
3. Note `FLOORSWEEP_PLM 0x210DC` is closed (`0xFFFFFF8F`) in the OS, so
   the shadow cannot be written from PL0 — it must be done by the signed
   Booter pre-OS.

TU102 per-GPC register map (`g = 0..5`, `ssdiag 0.9.14` table):

| Role | GPC0 | GPC1 | GPC2 | GPC3 | GPC4 | GPC5 |
|---|---|---|---|---|---|---|
| `OPT_TPC_GPCx_DISABLE` | `0x21760` | `0x21764` | `0x21768` | `0x2176C` | `0x21770` | `0x21774` |
| `CTRL_OPT_TPC_GPCx` | `0x21838` | `0x2183C` | `0x21840` | `0x21844` | `0x21848` | `0x2184C` |
| `STATUS_OPT_TPC_GPCx` | `0x21C38` | `0x21C3C` | `0x21C40` | `0x21C44` | `0x21C48` | `0x21C4C` |
| `OPT_TPC_GPCx_DEFECTIVE` | `0x215C8` | `0x21508` | `0x2150C` | `0x21514` | `0x21564` | `0x215AC` |
| `OPT_TPC_GPCx_DISABLE_CP` | `0x21230` | `0x21504` | `0x215F4` | `0x215A0` | `0x214C4` | `0x214CC` |

Global gates: `FLOORSWEEP_PLM 0x210DC` (stock closed `0xFFFFFF8F`),
`EN_SW_OVERRIDE 0x21040 = 1`, `FUSE_WDATA 0x2100C = 0`.

## Build and deploy

```bash
cd efi-unlock
./build.sh --tpc58
```

`--tpc58` selects the 6-gate display payload
(`patch_v67_display_gates.py`, opens `DEBUGCTRL_PLM`, `XP3G_PLM0`,
`FLOORSWEEP_PLM`, and the three PMGR PLMs via the signed Booter ROP chain)
plus `-DTPC58_DEFAULT -DTPC58_DISK_LOAD`:

- `u40x_tpc58_apply()` runs after `u40x_gen3_fuse_clear()` (which leaves
  `EN_SW_OVERRIDE=1`). It requires global preflight
  (`FLOORSWEEP_PLM=0xFFFFFFFF`, `EN_SW_OVERRIDE=1`, `FUSE_WDATA=0`), then
  scans all six GPCs and clears **every healthy `[OFF]` OPT bit**, verifying
  `STATUS` + `CTRL` + `FUSE_WDATA` after each bit; on a mismatch it restores
  that bit, stops further edits and logs `PARTIAL_FAIL`. All four gates are
  closed on every exit path. `CMD_WRITE` is never issued.
- `-DTPC58_DISK_LOAD` makes `chainload_preloaded()` call
  `BS->LoadImage(..., g_bmDp, NULL, 0, ...)` (bootmgfw loaded **from disk**
  via its real ESP file device path) and `StartImage`. This boots Windows
  exactly as firmware's `{bootmgr}` entry does: no `EFI_NOT_FOUND` chainload
  error popup from BIOS, and no `BL_LOG_ERROR_BM_FE_BOOTAPP_LD {Bad Image}`
  from the RAM-loaded bootmgfw path (which remains only as a fallback).

Deploy to the ESP (back up the existing image first):

```powershell
mountvol X: /S
Copy-Item X:\EFI\50HX\50HXUNLK.EFI X:\EFI\50HX\50HXUNLK.EFI.bak-pre-tpc58 -Force
Copy-Item efi-unlock\50HXUNLK_TPC58.EFI X:\EFI\50HX\50HXUNLK.EFI -Force
mountvol X: /D
```

The `\EFI\50HX\50HXUNLK.EFI` firmware boot entry must be first in BootOrder;
Secure Boot must be off (or the EFI signed and its signer enrolled in `db`).
Reboot once.

## Verification

ESP `\50hx_log.txt`:

```text
[tpcall] pre fs=ffffffff en=00000001 wdata=00000000
[tpcall] GPC0 opt=0000003f status=0000003f ctrl=00000000 def=0000003f cp=0000003f
[tpcall] ON GPC1.TPC0 opt=00000001->00000000 status=00000000 wdata=00000000
[tpcall] ON GPC2.TPC0 opt=00000001->00000000 status=00000000 wdata=00000000
[tpcall] RESULT PASS edits=2 active_tpcs=30/36 active_sms=60 wdata=00000000
[tpcall] gates closed fs=ffffffef wdata=00000000
chainload-pre: LoadImage from disk \EFI\MICROSOFT\BOOT\BOOTMGFW.EFI...
chainload-pre: StartImage (disk) \EFI\MICROSOFT\BOOT\BOOTMGFW.EFI...
```

`ssdiag` on that card: `GR_UNIT_TPC sum=30`, `active=30/36`, `TOPO CHECK
consistent`, `[PASS] active_tpcs=30 active_sms=60`, `VERDICT [turing]:
UNLOCKED`; CUDA `MULTIPROCESSOR_COUNT=60`. On card A the same build logs
`edits=1 active_tpcs=29/36 active_sms=58`.

In the OS:

- CUDA `cuDeviceGetAttribute(CU_DEVICE_ATTRIBUTE_MULTIPROCESSOR_COUNT)` = **58**
  (was 56).
- GPU-Z: `Shaders 3712 Unfused` (was 3584), `ROPs/TMUs 80 / 232` (was 80/224),
  `Texture Fillrate 358.4 GTexture/s` (was ~346.1), `Pixel Fillrate`
  unchanged at `123.6 GPixel/s`.
- `ssdiag` / `diag-unlock.py`: `GR_UNIT_TPC sum=29`,
  `STATUS_OPT_TPC_GPC active=29/36`, `TOPO CHECK consistent`,
  `[PASS] TPC reverse shadow: active_tpcs=29 active_sms=58`,
  `VERDICT [turing]: UNLOCKED`.

## Multi-GPU hosts

The repository's `50HXUNLK_TPC58.EFI` runs a single Booter V67 transaction
and applies TPC to the **first detected CMP 50HX per boot** (the first match
in its PCI scan). On a multi-GPU host the other cards keep their stock SM
count and use the driver's normal stockflow handoff. Check the `[tpcall]
RESULT` blocks in `50hx_log.txt` and query CUDA `multiProcessorCount` per
device; do not assume that one successful `[tpcall]` covers every GPU.

The default top-level `install.sh` already provisions NVUU v2.3.0-rc6 TU10x
`all-gates` for all cards, writes `tpc_unlock = all-off` and `quadro = false`,
and adds the codec stage. The manual NVUU/USB-root steps below are retained
for custom or offline layouts.

For TPC on every card, use [nv-uefi-unlocker
(NVUU)](https://github.com/physicsdolphin/nv-uefi-unlocker) `v2.3.0-rc6`,
which processes all detected CMP 50HX cards in one boot. This is the loader
used in the three-card combined TPC + Gen3 validation. The same
patched `610.43.03` stack with patch 11 (`cmp50_preunlocked_handoff=1`)
accepts its open-gate handoff. Build a TU10x layout with the 12-write
`all-gates` golden (required for TPC):

```bash
# From an unpacked nv-uefi-unlocker v2.3.0-rc6 release
# (verify the release and its SHA256SUMS first):
bash make-usbroot.sh --family tu10x --tu10x-payload all-gates \
  --auto-run 5 --quiet --chain-target ubuntu --out usbroot

# tx.ini is generated by the maker; add the multi-GPU TPC arm:
printf '\r\ntpc_unlock = all-off\r\nquadro = false\r\n' >> usbroot/tx.ini
```

`make-usbroot.sh` downloads the pinned `NVIDIA-kernel-module-source` archive
and can use the target's installed GSP firmware with `--utils-source local`.
The `--chain-target ubuntu` preset pins `\EFI\ubuntu\shimx64.efi`; use the
OS loader path of your distro when it differs. Copy the root-level NVUU
files to the ESP root and place its `BOOTX64.EFI` at a dedicated path such as
`\EFI\50HX\50HXUNLK-NVUU.EFI` (do not overwrite the repository's canonical
`50HXUNLK.EFI`). Add an EFI boot entry for the NVUU binary and put it first
in `BootOrder`; keep the standard Gen3 EFI entry as the fallback. A cold
boot is required.

In the three-card validation with this configuration, NVUU logged three
`TPC-EDIT: RESULT OK` records (56 → 62, 56 → 66 and 56 → 60 SM), all three
GPU links reached Gen3 x16 with the patched driver, and a 15-second CUDA
stress plus an integer-result check passed on every device without an Xid.
Values above 60 SM remain experimental; validate each host's topology with
`diag-unlock.py`, `nvidia-smi` and a compute stress test before relying on
it.

`install.sh --repo-efi --tpc` refuses to deploy the repository's single-GPU
EFI when more than one CMP 50HX is present. Use the default `sudo bash
./install.sh` (NVUU all-gates with `tpc_unlock = all-off` and
`quadro = false` on every card, plus codec); `--allow-single-gpu-tpc` is only
an explicit override for intentionally testing the repository single-GPU EFI
on such a host.

## Rollback and limits

- **One GPU per EFI boot:** the current EFI discovers and applies the TPC/Gen3
  policy to one CMP 50HX per boot (the first match). On a multi-GPU host only
  that card receives the TPC state; check the number of `[tpcall]` blocks in
  `50hx_log.txt` and query CUDA `multiProcessorCount` per device. Applying TPC
  to several cards in one boot is not implemented by this EFI; use NVUU RC6
  as described in [Multi-GPU hosts](#multi-gpu-hosts).
- **Temporary**: full power-off (~5 s) clears all volatile overrides back
  to 56 SM. Restoring `50HXUNLK.EFI.bak-pre-tpc58` on the ESP keeps the
  standard 56 SM unlock.
- **S3 is incompatible** with a refreshed TPC topology (the driver remembers
  58 SM while the rail-off card falls back to fuse topology); use S4 or a
  cold boot.
- Do not retry in the same session after a STOP / unverified FLR; power off
  first.
- This build clears **all healthy `[OFF]` TPCs** in one boot, adaptively
  across all six GPCs, so it works on both verified cards without
  recompilation (58 SM on card A, 60 SM on card B). Card A's four healthy
  `[OFF]` TPCs would theoretically allow 64 SM, but the highest result
  independently verified upstream is 60 SM (`xrip` / NVUU RC6); the
  multi-GPU test above observed 62/66 SM, but treat anything above 60 as
  experimental and validate with `ssdiag`, a compute stress test and longer
  runtime checks.
- **Whole-GPC** topology refresh is *not* implemented in this in-place
  path: `GR_TOPO` / `RING_ENUM_GPC` are reset/DevInit-latched and require
  the two-pass PCIe FLR path. That path now exists via NVUU v2.3.0-rc7
  (`gpc_unlock`, installer `--tpc68`) and is documented separately —
  see [Whole-GPC unlock: 60 → 72 SM](TPC68.md), hardware-verified
  2027-01-01 on a 20 GiB card with a whole-DEF GPC. SBR is not an FLR
  substitute.

## Linux: pre-unlocked handoff (patch 11)

On Linux, the patched `nvidia.ko` runs its own stockflow ROP transaction at
boot, which would overwrite the pre-OS TPC fuse shadows. Patch
`patches/cmp50hx/11-cmp50-preunlocked-handoff.patch` (ported from
`xrip/cmp50hx-unlock` `5e93ffe8`, adapted to our EFI's register readbacks)
adds `cmp50_preunlocked_handoff` (set to `1` by `install.sh`). When the
external pre-OS state is verified — FEAT_PLM `0xFFFFFFFF` (NVUU RC6) or
`0xFFFFFF8F` (our EFI postlock), SS0/SS1 full, `EN_SW_OVERRIDE=1`,
`FUSE_WDATA=0`, `FUSE_CTRL` idle, `DEBUGCTRL_PLM` and `FLOORSWEEP_PLM`
with bit-4-clear readback accepted (`0xFFFFFFEF`) — the driver logs
`CMP50_EXTERNAL_PREUNLOCK` and skips its own ROP, preserving the TPC
overrides. Stock locked cards (`SS0=0`, `EN_SW_OVERRIDE=0`) never match.
Do not unload/reload the NVIDIA modules after the EFI writes; cold boot.

From a source checkout of this repository, the complete TPC + Gen3 Linux install is:

```bash
python3 linux-gen3/cmp50hx-tpc-diag.py --verbose   # read-only per-card map
sudo bash ./install.sh                            # stack + NVUU all-gates + codec + cold boot
```

The default `install.sh` provisions NVUU v2.3.0-rc6 TU10x `all-gates`
(`tpc_unlock = all-off`, `quadro = false`) for every card, installs the codec
stage and creates the NVUU boot entry. To build and deploy the repository's
single-GPU `50HXUNLK_TPC58.EFI` instead (single-GPU hosts), run `sudo bash
./install.sh --repo-efi --tpc`; that mode skips the codec stage. On an already
installed stack use `--efi-only` with the same mode options.

## References

- `physicsdolphin/nv-uefi-unlocker` v2.3.0-rc5–rc7 (`docs/cmp-fuse-shadow.md`,
  `docs/turing-tpc-unlock-matrix.md`, issues #342/#362/#415).
- `ArseniiGoPro10/cmp50hx-display-unlock` HS54/HS56 TPC probes
  (`logs/TPC_UNLOCK_EXPERIMENTS_20261229.md`).
- [`docs/research/CMP50_DISPLAY_UNLOCK.md`](research/CMP50_DISPLAY_UNLOCK.md)
  — origin of the 6-gate display payload reused by `--tpc58`.
