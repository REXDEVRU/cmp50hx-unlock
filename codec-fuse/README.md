# CMP 50HX NVDEC/NVENC + RT/TTU second-stage EFI

Production-verified pre-OS activation of `NVDEC0`, `NVENC0`, and the RT/TTU
engines on CMP 50HX (`10de:1e09`). This directory contains the source, build
script, static verifier, guard test, and operator instructions for the second
UEFI stage that runs after an NVUU all-gates loader. The single top-level
[`install.sh`](../install.sh) builds and installs it as part of the default
one-click stack.

The stage first clears `OPT_NVDEC_DISABLE` (`0x21378`) from `0x7` to `0x6` and
`OPT_NVENC_DISABLE` (`0x21414`) from `0x3` to `0x0` on every detected card,
validates exact readback (`6/0`) and status (`6/2`), and only after that codec
guard succeeds on the same card enables the RT/TTU fence-shadow bit
`OPT_SM_TTU_EN` (`0x21168`, bit 0) = `1`. The RT write is fail-closed and is
rolled back if its readback is not `1`. The stage then leaves the values for
the OS driver and chainloads `\EFI\ubuntu\shimx64.efi`.

After the codec PASS it also checks NVJPG (`OPT_NVJPG_DISABLE` `0x21370` /
`STATUS_OPT_NVJPG` `0x21C0C`). Stock CMP 50HX ships NVJPG enabled (`0/1`), so
normally nothing is written; only the exact disabled pair (`1/0`) triggers
one repair write to `0` with exact readback and rollback, and any other
reading is logged and left untouched. The NVJPG outcome never gates
NVDEC/NVENC/RT (see `codec_shadow_logic.h`).

It performs no OTP burn, no VBIOS flash, and no `FUSE_WDATA`/`CMD_WRITE`
access. The changes are volatile and are re-applied by the boot chain on every
boot.

Full codec mechanism, register table, benchmarks, and limits:
[`../docs/NVDEC_NVENC_UNLOCK.md`](../docs/NVDEC_NVENC_UNLOCK.md).
Full RT mechanism, guard, validation evidence, benchmarks, and limits:
[`../docs/RT_UNLOCK.md`](../docs/RT_UNLOCK.md).

## Prerequisites

- The default [`install.sh`](../install.sh) provisions NVUU v2.3.0-rc6 TU10x
  all-gates at `\EFI\50HX\50HXUNLK-NVUU.EFI` automatically. A custom
  all-gates loader must perform the Row-0/1 fuse re-sense (`DEBUGCTRL |= 0x20`,
  `FUSE_CTRL = 3`) and leave `EN_SW_OVERRIDE=1`, `FUSE_WDATA=0`,
  `FLOORSWEEP_PLM=0xffffffff`, `DEBUGCTRL_PLM` bit 4 open, and PMGR gates
  `E5C4/E2B0/E2B4=0xffffffff` on each CMP 50HX. Without those conditions the
  codec and RT guards skip the writes instead of failing unsafely.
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
background and [RT_UNLOCK.md](../docs/RT_UNLOCK.md) for why the Row-0/1
re-sense in the NVUU TPC stage is required before the RT bit is writable.

## Build

The top-level installer builds the EFI automatically. To build it separately
for inspection:

```bash
cd codec-fuse
./build.sh
```

The build creates `50HXCODEC.EFI`. The reference build with Ubuntu 22.04
gnu-efi 3.0.13 produced
`1e63be8a8406872f5b0aac7993ed7b82ce33026e6db8882bf3742d0defcdbe80`;
other toolchains can produce a different binary hash from the same source.
The guard logic can be tested on the host without UEFI:

```bash
gcc -O2 -Wall -Wextra -Werror -o /tmp/test_rt_shadow_logic \
    test_rt_shadow_logic.c
/tmp/test_rt_shadow_logic
```

## Install (integrated into the single installer)

```bash
cd ..                       # repository / unpacked .run payload root
sudo bash ./install.sh      # full stack + NVUU all-gates + codec/RT stage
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
| `--efi-only` | update only EFI/NVUU/codec+RT (skip kernel/user-space stack) |
| `--no-codec` | install/update NVUU but leave `chain_target` at the Ubuntu shim (disables both codecs and RT) |
| `--repo-efi` | use the repository-built EFI instead of NVUU; codec+RT stage is skipped |
| `--fb-20g` | set `fb_gb = 20` in `tx.ini` for NVUU |
| `--dry-run` | print the planned EFI/NVUU/codec+RT actions without changing anything |

`--dry-run` can be run without root; real installation requires root.

## Verify

```bash
sudo bash /opt/cmp50hx-unlock/codec-fuse/verify.sh --functional
```

`verify.sh` checks the `chain_target`, the fresh codec and RT logs
(`BOOT_EPOCH` must be within 300 seconds of the current boot time) — one
`RESULT PASS` and one `RT RESULT PASS` per card, with no `FAIL`/`SKIP` and a
matching `cards processed` — each card's gate and fuse/status registers
(`NVDEC=6/6`, `NVENC=0/2`, `NVJPG=0/1`, `OPT_SM_TTU_EN=1`), and the live
`NVDEC0` window.
With `--functional` it also runs `h264_nvenc`, `hevc_nvenc`, `h264_cuvid`, and
`hevc_cuvid` on every GPU selected by UUID, plus `mjpeg_nvenc` when the
FFmpeg build exposes that encoder. It exits non-zero on any failure.

RT execution itself is checked separately with the headless Vulkan probe (it
needs Vulkan headers and `glslangValidator`):

```bash
sudo bash /opt/cmp50hx-unlock/tools/rt-bench/verify.sh
```

`--no-codec` installs leave `chain_target` at the Ubuntu shim; `verify.sh`
reports that the second stage is disabled and exits non-zero. An older
codec-only install (`OPT_SM_TTU_EN=0`, no RT log) fails the RT checks with a
hint to rerun `install.sh --efi-only` and reboot.

## Disable the codec+RT stage without touching the rest of the stack

```bash
sudo bash ./install.sh --efi-only --no-codec
sudo reboot
```

This keeps NVUU, TPC, Gen3, and the rest of the system configured, but points
`chain_target` back to `\EFI\ubuntu\shimx64.efi`. Restoring
`tx.ini.bak-pre-codec` manually on the ESP has the same effect; the next boot
then skips the second stage. Re-running `sudo bash ./install.sh --efi-only`
(or a full `sudo bash ./install.sh`) re-enables codecs and RT.

## Files

- `codec_clear_efi.c` — UEFI second stage (PCI scan, register verification,
  codec fuse-shadow write, NVJPG check/repair, RT guard/write, separate
  logs, shim chainload).
- `codec_shadow_logic.h` / `test_codec_shadow_logic.c` — pure NVJPG
  guard/readback logic and its host test (stock-enabled pair, exact disabled
  pair, implausible/poisoned reads).
- `rt_shadow_logic.h` — pure RT guard, readback, and boot-epoch timestamp
  helpers shared with the host test.
- `test_rt_shadow_logic.c` — host test: 12 guard/readback cases, 2 extras, and
  EFI_TIME-to-Unix-epoch/freshness checks.
- `build.sh` — gnu-efi build (`-Wall -Wextra -Werror`).
- `verify.sh` — read-only production verifier with optional FFmpeg tests.
- `../tools/rt-bench/` — headless Vulkan RT functional probe/microbenchmark
  and Blender Benchmark automation.
- `../install.sh` — the single installer that provisions NVUU, builds and
  installs this EFI, and manages `chain_target`.

## Limits

- Requires the NVUU all-gates stage (including its Row-0/1 re-sense) in the
  same boot; it is not standalone.
- TU102 contains one NVDEC and one NVENC, and both are enabled. NVDEC1/2 and
  NVENC1 do not exist; clearing every disable bit before boot yields no
  additional engines. The single NVJPG engine ships enabled (`0x21370=0`,
  status `1`); the stage verifies that pair and only repairs an exact
  disabled pair, without gating the codec/RT results on it.
- Only `10de:1e09` is targeted; other boards are not validated.
- x86_64 UEFI, legacy CF8/CFC PCI access, BAR0 below 4 GiB.
- Ubuntu shim path is hard-coded. Other distributions need a source change.
- Linux was tested; Windows driver/application behavior was not.
- Fuse changes are volatile and disappear on power loss.
- RT execution is enabled; display output, additional SMs, and memory changes
  are not made by this stage.
