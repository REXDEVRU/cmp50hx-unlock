# CMP 50HX NVDEC/NVENC second-stage EFI

Production-verified pre-OS activation of `NVDEC0` and `NVENC0` on CMP 50HX
(`10de:1e09`). This directory contains the source, build, installer, verifier,
and operator instructions for the second UEFI stage that runs after an NVUU
all-gates loader.

The stage clears `OPT_NVDEC_DISABLE` (`0x21378`) from `0x7` to `0x6` and
`OPT_NVENC_DISABLE` (`0x21414`) from `0x3` to `0x0` on every detected card,
validates exact readback (`6/0`) and status (`6/2`), leaves the values for the
OS driver, and chainloads `\EFI\ubuntu\shimx64.efi`. It performs no OTP burn,
no VBIOS flash, and no `FUSE_WDATA`/`CMD_WRITE` access. The change is volatile
and is re-applied by the boot chain on every boot.

Full mechanism, register table, test evidence, audit notes, and limitations:
[`../docs/research/CMP50_CODEC_UNLOCK.md`](../docs/research/CMP50_CODEC_UNLOCK.md).

## Prerequisites

- NVUU RC6 (or a compatible all-gates loader) installed at
  `\EFI\50HX\50HXUNLK-NVUU.EFI` and active in the boot order. Its payload must
  leave `EN_SW_OVERRIDE=1`, `FUSE_WDATA=0`, `FLOORSWEEP_PLM=0xffffffff`, and
  PMGR gates `E5C4/E2B0/E2B4=0xffffffff` on each CMP 50HX.
- An existing `\tx.ini` with a `chain_target` line.
- Ubuntu shim at `\EFI\ubuntu\shimx64.efi` on the same ESP (the path is
  currently hard-coded in the source).
- `gnu-efi` and a C toolchain to build (`sudo apt-get install build-essential gnu-efi`).
- Secure Boot off or a trusted way to execute the second-stage EFI.
- Root on the target Linux host for install and BAR0 verification.

For multi-GPU hosts, the production NVUU configuration is:

```ini
tpc_unlock = all-off
quadro = false
chain_target = \EFI\50HX\50HXUNLK-CODEC.EFI
```

See the [TPC58 guide](../docs/TPC58.md#multi-gpu-hosts) for the NVUU setup.

## Build

```bash
cd codec-fuse
./build.sh
```

The build creates `50HXCODEC.EFI`. The reference build with Ubuntu 22.04
gnu-efi 3.0.13 produced `0239f2873dae755a1b145afd2be1b040616bc132d2e2951ade99e6e49afeaa22`;
other toolchains can produce a different binary hash from the same source.

## Install

```bash
sudo ./install.sh --esp /boot/efi
sudo reboot
sudo ./verify.sh --esp /boot/efi --functional
```

What `install.sh` does:

1. builds `50HXCODEC.EFI` unless `--efi FILE` or `--no-build` is given;
2. saves the existing `tx.ini` once as `tx.ini.bak-pre-codec` (if absent);
3. installs the EFI as `\EFI\50HX\50HXUNLK-CODEC.EFI`;
4. rewrites only the `chain_target` line to
   `\EFI\50HX\50HXUNLK-CODEC.EFI`, preserving line endings and the rest of the
   file;
5. leaves boot entries and `BootOrder` untouched.

Options: `--esp DIR`, `--efi FILE`, `--no-build`, `--dry-run`, `--revert`.
`--dry-run` can be run without root; actual install/revert requires root.

## Verify

```bash
sudo ./verify.sh --esp /boot/efi
sudo ./verify.sh --esp /boot/efi --functional
```

`verify.sh` checks the `chain_target`, the fresh codec log (one `RESULT PASS`
per card, no FAIL/SKIP, matching `cards processed`), each card's gate and
fuse/status registers (`NVDEC=6/6`, `NVENC=0/2`), and the live `NVDEC0`
window. With `--functional` it also runs `h264_nvenc`, `hevc_nvenc`,
`h264_cuvid`, and `hevc_cuvid` on every GPU selected by UUID. It exits
non-zero on any failure.

## Disable without touching the rest of the stack

```bash
sudo ./install.sh --esp /boot/efi --revert
sudo reboot
```

This restores the original `tx.ini` and boot chain. NVUU, TPC, Gen3, and the
rest of the system remain configured as before. Re-running `install.sh`
re-enables the codec stage.

## Files

- `codec_clear_efi.c` — UEFI second stage (PCI scan, register verification,
  fuse-shadow write, log, shim chainload).
- `build.sh` — gnu-efi build (`-Wall -Wextra -Werror`).
- `install.sh` — build/install/update/revert helper.
- `verify.sh` — read-only production verifier with optional FFmpeg tests.

## Limits

- Requires the NVUU all-gates stage in the same boot; it is not standalone.
- Only `NVDEC0`/`NVENC0` are enabled; NVDEC1/2 remain unavailable.
- Only `10de:1e09` is targeted; other boards are not validated.
- x86_64 UEFI, legacy CF8/CFC PCI access, BAR0 below 4 GiB.
- Ubuntu shim path is hard-coded. Other distributions need a source change.
- Linux was tested; Windows driver/application behavior was not.
- Fuse changes are volatile and disappear on power loss.
- No display, RT, extra SM, or memory changes are made by this stage.
