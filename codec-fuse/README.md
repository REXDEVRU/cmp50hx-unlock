# CMP 50HX NVDEC/NVENC second-stage EFI

Production-verified pre-OS activation of `NVDEC0` and `NVENC0` on CMP 50HX
(`10de:1e09`). This directory contains the source, build script, verifier and
operator instructions for the second UEFI stage that runs after an NVUU
all-gates loader. The single top-level [`install.sh`](../install.sh) builds
and installs it as part of the default one-click stack.

The stage clears `OPT_NVDEC_DISABLE` (`0x21378`) from `0x7` to `0x6` and
`OPT_NVENC_DISABLE` (`0x21414`) from `0x3` to `0x0` on every detected card,
validates exact readback (`6/0`) and status (`6/2`), leaves the values for the
OS driver, and chainloads `\EFI\ubuntu\shimx64.efi`. It performs no OTP burn,
no VBIOS flash, and no `FUSE_WDATA`/`CMD_WRITE` access. The change is volatile
and is re-applied by the boot chain on every boot.

Full mechanism, register table, test evidence, audit notes, and limitations:
[`../docs/research/CMP50_CODEC_UNLOCK.md`](../docs/research/CMP50_CODEC_UNLOCK.md).

## Prerequisites

- The default [`install.sh`](../install.sh) provisions NVUU v2.3.0-rc6 TU10x
  all-gates at `\EFI\50HX\50HXUNLK-NVUU.EFI` automatically. A custom
  all-gates loader must leave `EN_SW_OVERRIDE=1`, `FUSE_WDATA=0`,
  `FLOORSWEEP_PLM=0xffffffff`, and PMGR gates `E5C4/E2B0/E2B4=0xffffffff` on
  each CMP 50HX.
- Ubuntu shim at `\EFI\ubuntu\shimx64.efi` on the same ESP (the path is
  currently hard-coded in the source).
- `gnu-efi` and a C toolchain to build (`sudo apt-get install build-essential gnu-efi`).
- Secure Boot off or a trusted way to execute the second-stage EFI.
- Root on the target Linux host for installation and BAR0 verification.

For multi-GPU hosts, the production NVUU configuration is:

```ini
tpc_unlock = all-off
quadro = false
chain_target = \EFI\50HX\50HXUNLK-CODEC.EFI
```

See the [TPC58 guide](../docs/TPC58.md#multi-gpu-hosts) for the NVUU
background.

## Build

The top-level installer builds the EFI automatically. To build it separately
for inspection:

```bash
cd codec-fuse
./build.sh
```

The build creates `50HXCODEC.EFI`. The reference build with Ubuntu 22.04
gnu-efi 3.0.13 produced `0239f2873dae755a1b145afd2be1b040616bc132d2e2951ade99e6e49afeaa22`;
other toolchains can produce a different binary hash from the same source.

## Install (integrated into the single installer)

```bash
cd ..                       # repository / unpacked .run payload root
sudo bash ./install.sh      # full stack + NVUU all-gates + codec stage
sudo reboot
sudo bash /opt/cmp50hx-unlock/codec-fuse/verify.sh --functional
```

By default the top-level `install.sh`:

1. provisions NVUU v2.3.0-rc6 TU10x all-gates, writes `tpc_unlock = all-off`
   and `quadro = false` into `tx.ini`, and creates the NVUU boot entry;
2. builds `50HXCODEC.EFI` and installs it as
   `\EFI\50HX\50HXUNLK-CODEC.EFI`;
3. saves the pre-codec `tx.ini` once as `tx.ini.bak-pre-codec` (if absent);
4. sets `chain_target = \EFI\50HX\50HXUNLK-CODEC.EFI`, preserving CRLF and
   unrelated keys/comments in an existing `tx.ini`.

Relevant top-level options:

| Option | Effect |
|---|---|
| `--efi-only` | update only EFI/NVUU/codec (skip kernel/user-space stack) |
| `--no-codec` | install/update NVUU but leave `chain_target` at the Ubuntu shim |
| `--repo-efi` | use the repository-built EFI instead of NVUU; codec stage is skipped |
| `--fb-20g` | set `fb_gb = 20` in `tx.ini` for NVUU |
| `--dry-run` | print the planned EFI/NVUU/codec actions without changing anything |

`--dry-run` can be run without root; real installation requires root.

## Verify

```bash
sudo bash /opt/cmp50hx-unlock/codec-fuse/verify.sh --functional
```

`verify.sh` checks the `chain_target`, the fresh codec log (one `RESULT PASS`
per card, no FAIL/SKIP, matching `cards processed`), each card's gate and
fuse/status registers (`NVDEC=6/6`, `NVENC=0/2`), and the live `NVDEC0`
window. With `--functional` it also runs `h264_nvenc`, `hevc_nvenc`,
`h264_cuvid`, and `hevc_cuvid` on every GPU selected by UUID. It exits
non-zero on any failure.

## Disable the codec stage without touching the rest of the stack

```bash
sudo bash ./install.sh --efi-only --no-codec
sudo reboot
```

This keeps NVUU, TPC, Gen3, and the rest of the system configured, but points
`chain_target` back to `\EFI\ubuntu\shimx64.efi`. Restoring
`tx.ini.bak-pre-codec` manually on the ESP has the same effect; the next boot
then skips the codec stage. Re-running `sudo bash ./install.sh --efi-only`
(or a full `sudo bash ./install.sh`) re-enables it.

## Files

- `codec_clear_efi.c` — UEFI second stage (PCI scan, register verification,
  fuse-shadow write, log, shim chainload).
- `build.sh` — gnu-efi build (`-Wall -Wextra -Werror`).
- `verify.sh` — read-only production verifier with optional FFmpeg tests.
- `../install.sh` — the single installer that provisions NVUU, builds and
  installs this EFI, and manages `chain_target`.

## Limits

- Requires the NVUU all-gates stage in the same boot; it is not standalone.
- TU102 contains one NVDEC and one NVENC, and both are enabled; NVDEC1/2 and
  NVENC1 do not exist. Clearing every disable bit to `NVDEC=0`, `NVENC=0`
  before boot still yields status `6/2` and no additional RM engines.
- Only `10de:1e09` is targeted; other boards are not validated.
- x86_64 UEFI, legacy CF8/CFC PCI access, BAR0 below 4 GiB.
- Ubuntu shim path is hard-coded. Other distributions need a source change.
- Linux was tested; Windows driver/application behavior was not.
- Fuse changes are volatile and disappear on power loss.
- No display, RT, extra SM, or memory changes are made by this stage.
