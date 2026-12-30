# Findings

## EFI signing and Secure Boot

The unlock EFI is launched directly by firmware, so Secure Boot checks its
signer against UEFI `db`; MOK alone does not authorize this boot entry. A
signature table confirms that an image is signed, but only firmware can confirm
that the signer is trusted. Signing the EFI does not sign the patched Linux
kernel modules, which need their own trusted signature.

Evidence: [Cyridd/cmpunlocker Secure Boot guide](https://github.com/Cyridd/cmpunlocker/blob/main/windows/README.md#secure-boot) and this project's direct `efibootmgr` EFI entry.

## TPC floorsweep +2 SM (56 → 58) — hardware-verified 2026-12-30

On a 20 GiB `10de:1e09 / 10de:1554` card (`PMC_BOOT_0=0x162000a1`, VBIOS
`90.02.60.00.1a`, driver 616.92 / GSP 615.71.08, ASUS Z170 PRO GAMING),
`ssdiag 0.9.14` found **4 healthy `[OFF]` TPCs and 4 protected `[DEF]` TPCs**
(28/36 TPC = 56 SM): `[OFF]` at `GPC0.TPC0`, `GPC0.TPC2`, `GPC1.TPC0`,
`GPC4.TPC0`; `[DEF]` at `GPC2.TPC0`, `GPC2.TPC4`, `GPC3.TPC5`, `GPC5.TPC0`.

`FLOORSWEEP_PLM 0x210DC` is closed in the OS (`0xffffff8f`), so the shadow
must be written by the signed Booter pre-OS. `efi-unlock/build.sh --tpc58`
reuses the 6-gate display payload and clears only `GPC0.TPC0` bit 0 of
`0x21760` (`0x05→0x04`, readback `0x21C38=0x04`, `DEF/CP=0`,
`FUSE_WDATA=0`), restoring on any mismatch.

**L (live):** CUDA `MULTIPROCESSOR_COUNT=58`; GPU-Z `3712 Unfused`,
`80 / 232` TMU, `358.4 GTexture/s`; `ssdiag` `GR_UNIT_TPC=29`,
`active=29/36`, `TOPO CHECK consistent`, `VERDICT [turing]: UNLOCKED`.
A **second** 20 GiB `10de:1e09 / 10de:1554` card had a different cut map
(GPC0 fully `[DEF]`, healthy `[OFF]` at `GPC1.TPC0` and `GPC2.TPC0`), so
the EFI was made adaptive and extended to full `all-off`: it scans the six
per-GPC OPT/CTRL/STATUS/DEF/CP shadow pairs and clears **every** healthy
`[OFF]` bit with per-bit readback + restore. Verified live on card B:
`[tpcall] RESULT PASS edits=2 active_tpcs=30/36 active_sms=60`, CUDA **60 SM**,
`GR_UNIT_TPC=30`, `active=30/36`, `TOPO CHECK consistent`; card A gives
58 SM (`edits=1`).

`-DTPC58_FIRMWARE_HANDOFF` (return `EFI_NOT_FOUND` to BDS) avoided the
`BL_LOG_ERROR_BM_FE_BOOTAPP_LD {Bad Image}` error but produced a BIOS
chainload error popup; replacing it with `-DTPC58_DISK_LOAD`
(`BS->LoadImage` from `g_bmDp` with NULL buffer, i.e. OS loader from disk)
removed **both** errors (`StartImage (disk) ...`, no Event 158, no popup).

Ported from `xrip/cmp50hx-unlock`: patch 11
(`11-cmp50-preunlocked-handoff.patch`, `cmp50_preunlocked_handoff=1`) so the
patched Linux `nvidia.ko` skips its own stockflow ROP when the external pre-OS
state is verified — adapted to accept our EFI's FEAT_PLM `0xFFFFFF8F` and
bit-4-clear `0xFFFFFFEF` PLM readbacks. Also ported commit `70e4b0b6`
(per-card GPU/upstream `LnkCap` caps, `CAP_LIMIT`, skip redundant downshift,
`get_device_minor()` from `/proc/driver/nvidia/gpus/<BDF>/information`)
into `linux-gen3/`. Full guide: [`docs/TPC58.md`](docs/TPC58.md) /
[`docs/TPC58_RU.md`](docs/TPC58_RU.md).

## Display output (TU102 CMP 50HX) — software path proven headless

The CMP 50HX's PDISP block is fuse-disabled, not absent. The 6-gate
Booter-ROP payload variant (`efi-unlock/build.sh --display-write`)
opens FLOORSWEEP_PLM + PMGR gates, the EFI clears the display fuse
shadows (`STATUS_OPT_DISPLAY` 0x21C04 -> 0), pulses
`PMC_ENABLE.PDISP` and replays the donor DispPLL/UPHY init; PDISP
revives as `NVC570_DISPLAY` (4 HEAD + 4 SOR + 8 WINDOW, live-verified).
With a registry software-VBIOS override (donor PG150 DCB for one DP
connector, BIT 'd' DP scripts repointed + immediate patches, BIT 'U'
TMDS pointer left **NULL** — repointing it is a proven POST_START
poison) the Windows driver starts and compute is unaffected.

Full test matrix (T1–T12), known-good configuration, the PG150-C03
IFPD schematic inventory and the board-population list:
[`docs/research/CMP50_DISPLAY_UNLOCK.md`](docs/research/CMP50_DISPLAY_UNLOCK.md),
[`docs/research/CMP50_BOARD_POPULATION.md`](docs/research/CMP50_BOARD_POPULATION.md),
generator in [`efi-unlock-windows/display50/`](efi-unlock-windows/display50/).
Remaining step: populate J1 + support parts on the board (traces
confirmed present, parts DNP) and run the lit test with a monitor.
