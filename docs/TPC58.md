# CMP 50HX +2 SM (56 → 58) via TPC floorsweep

[Русская версия](TPC58_RU.md)

An **opt-in** pre-OS UEFI build that recovers one healthy fuse/OPT-disabled
TPC (`[OFF]`, not `[DEF]`) on the CMP 50HX (TU102, `10de:1e09`), raising the
active configuration from **28/36 TPC = 56 SM (3584 CUDA)** to
**29/36 TPC = 58 SM (3712 CUDA)**. No kernel patches, no VBIOS/SPI flash,
no eFuse programming — the volatile fuse-shadow override is replayed by the
ESP EFI on every boot.

Hardware-verified on 2026-12-30 on a 20 GiB CMP 50HX 20 GB
(`10de:1e09 / 10de:1554`, VBIOS `90.02.60.00.1a`, `PMC_BOOT_0=0x162000a1`,
Windows 10 21H2, driver 616.92 / GSP 615.71.08, WSL2).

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

For comparison, the `ArseniiGoPro10/cmp50hx-display-unlock` HS56 sample had
a clean `[OFF]` at `GPC2.TPC5` (+2 SM) and a DXR-defective `GPC5.TPC1`, so
its target address is **not** valid on every 50HX. Always read the matrix
first.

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

Register map used by the verified `GPC0.TPC0` target (`g = GPC index`):

| Role | Address | Stock (verified card) |
|---|---|---|
| `OPT_TPC_GPCx_DISABLE` | `0x21760 + 4*g` | `GPC0 = 0x05` (TPC0 + TPC2) |
| `CTRL_OPT_TPC_GPCx` | `0x21838 + 4*g` | `0x00` |
| `STATUS_OPT_TPC_GPCx` | `0x21C38 + 4*g` | `GPC0 = 0x05` |
| `OPT_TPC_GPCx_DEFECTIVE` (GPC0) | `0x215C8` | `0x00` |
| `OPT_TPC_GPCx_DISABLE_CP` (GPC0) | `0x21230` | `0x00` |
| `FLOORSWEEP_PLM` | `0x210DC` | `0xFFFFFF8F` (closed) |
| `EN_SW_OVERRIDE` | `0x21040` | `0x01` |
| `FUSE_WDATA` | `0x2100C` | `0x00` |

## Build and deploy

```bash
cd efi-unlock
./build.sh --tpc58
```

`--tpc58` selects the 6-gate display payload
(`patch_v67_display_gates.py`, opens `DEBUGCTRL_PLM`, `XP3G_PLM0`,
`FLOORSWEEP_PLM`, and the three PMGR PLMs via the signed Booter ROP chain)
plus `-DTPC58_DEFAULT -DTPC58_FIRMWARE_HANDOFF`:

- `u40x_tpc58_apply()` runs after `u40x_gen3_fuse_clear()` (which leaves
  `EN_SW_OVERRIDE=1`). It requires **exact** preflight matches
  (`FLOORSWEEP_PLM=0xFFFFFFFF`, `EN_SW_OVERRIDE=1`, `FUSE_WDATA=0`,
  `OPT/STATUS=0x05`, `CTRL=0`, `DEF=0`, `CP=0`); on any mismatch it logs
  `NO-GO` and performs **zero writes**. It clears only bit 0 of `0x21760`
  (`0x05 → 0x04`), verifies `0x21C38 == 0x04`, restores `0x05` on failure,
  and closes all four gates on every exit path. `FUSE_WDATA` stays `0` and
  `CMD_WRITE` is never issued.
- `-DTPC58_FIRMWARE_HANDOFF` makes `chainload_preloaded()` return
  `EFI_NOT_FOUND` immediately so firmware BDS boots the next BootOrder
  entry (`{bootmgr}`) from disk with **no POST** and no RAM-loaded
  `bootmgfw.efi`. This avoids a `BL_LOG_ERROR_BM_FE_BOOTAPP_LD: {Bad Image}`
  error in Windows Boot Manager seen with the RAM chainload on this host.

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
[tpc58] pre fs=ffffffff en=00000001 wdata=00000000 opt=00000005 status=00000005 ctrl=00000000 def=00000000 cp=00000000
[tpc58] PASS (56->58 SM) opt=00000004 status=00000004 ctrl=00000000 wdata=00000000
[tpc58] gates closed fs=ffffffef wdata=00000000
chainload-pre: firmware handoff (no RAM bootmgfw, no POST)
```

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

## Rollback and limits

- **Temporary**: full power-off (~5 s) clears all volatile overrides back
  to 56 SM. Restoring `50HXUNLK.EFI.bak-pre-tpc58` on the ESP keeps the
  standard 56 SM unlock.
- **S3 is incompatible** with a refreshed TPC topology (the driver remembers
  58 SM while the rail-off card falls back to fuse topology); use S4 or a
  cold boot.
- Do not retry in the same session after a STOP / unverified FLR; power off
  first.
- This build is **single-TPC only** and hard-coded to the validated
  `GPC0.TPC0` preflight; adapt `u40x_tpc58_apply()` with the target card's
  readback before touching another board. Three additional healthy `[OFF]`
  TPCs remain on the verified card (`GPC0.TPC2`, `GPC1.TPC0`, `GPC4.TPC0`),
  i.e. up to 64 SM by the same one-TPC-at-a-time method.
- **Whole-GPC** topology refresh is *not* implemented here: `GR_TOPO` /
  `RING_ENUM_GPC` are reset/DevInit-latched and require the two-pass PCIe
  FLR path (see `physicsdolphin/nv-uefi-unlocker` v2.3.0-rc7, issue #415,
  proven on TU104 only). SBR is not an FLR substitute.

## References

- `physicsdolphin/nv-uefi-unlocker` v2.3.0-rc5–rc7 (`docs/cmp-fuse-shadow.md`,
  `docs/turing-tpc-unlock-matrix.md`, issues #342/#362/#415).
- `ArseniiGoPro10/cmp50hx-display-unlock` HS54/HS56 TPC probes
  (`logs/TPC_UNLOCK_EXPERIMENTS_20261229.md`).
- [`docs/research/CMP50_DISPLAY_UNLOCK.md`](research/CMP50_DISPLAY_UNLOCK.md)
  — origin of the 6-gate display payload reused by `--tpc58`.
