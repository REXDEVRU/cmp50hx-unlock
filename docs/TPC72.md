# Per-card TPC plan: 72 SM across cards with different cut maps (`--tpc-plan`)

`install.sh --tpc68` derives one explicit list from the first whole-GPC card
and applies a generic `all-off` pass to the remaining cards. That is enough
for a host whose non-FLR cards only need healthy `[OFF]` TPCs. This mode is
for the next step: a 3+ GPU host where every card needs its own explicit list
(for example a whole-GPC FLR card plus cards whose remaining TPCs are
`[DEF]`/`[DISABLE_CP]` and have been screened individually).

## How it works

`sudo bash ./install.sh --tpc-plan PLAN [--fb-20g] [--no-codec]` pins NVUU
`v2.3.0-rc7` and deploys **one BDF-pinned NVUU pass per plan section**:

| Pass | Config on ESP | EFI on ESP | `select_bdf` |
|---|---|---|---|
| 1 | `tx.ini` | `EFI/50HX/50HXUNLK-NVUU.EFI` (original rc7) | card 1 |
| 2..N | `t2.ini`..`t9.ini` | `EFI/50HX/50HXUNLK-NVUU2.EFI`..`NVUU9.EFI` (patched copies reading `\tN.ini`) | card N |

Each config contains only `select_bdf`, `gpc_unlock` (when present),
`tpc_unlock`, `quadro = false`, `i_know_what_i_am_doing = 5`,
`output = quiet`, optional `fb_gb = 20`, and `chain_target` pointing to the
next pass; the last pass chains to the codec+RT EFI (or to the Ubuntu shim
with `--no-codec`). `select_bdf` makes NVUU skip every card except the pinned
one, so a cut map for one card is never applied to another. Up to 9 cards are
supported. Pass order is the section order.

The NVUU pass keeps the proven all-gates payload, Row-0/1 re-sense and
volatile fuse-shadow writes. No OTP, `FUSE_WDATA`, `CMD_WRITE` or VBIOS write
is added. All state is volatile and disappears on a cold power cycle without
the NVUU boot entry.

## Plan format (strict)

```ini
# comment lines and blank lines are ignored
[0000:82:00.0]
gpc_unlock = GPC2
tpc_unlock = GPC0.TPC0,GPC1.TPC0,GPC2.TPC0,GPC2.TPC1,GPC2.TPC2,GPC2.TPC3,GPC2.TPC4,GPC2.TPC5
```

Rules enforced by `linux-gen3/tpc_plan.py` **before any ESP write**:

- full BDF sections `[dddd:bb:dd.f]`, no duplicate sections; 1..9 sections;
- only `tpc_unlock` (required) and `gpc_unlock` (optional) keys;
- `tpc_unlock` is an explicit comma-separated list of `GPCg.TPCt` with
  `g=0..5`, `t=0..5`, no duplicates; automatic modes (`all-off`,
  `all-off-def`, `all`) are rejected in this mode;
- `gpc_unlock` is a list of `GPCg`; every such GPC must have all six of its
  TPCs named in `tpc_unlock` (the rc7 whole-GPC post-FLR verifier requires a
  complete GPC);
- `validate --cover-system` requires the exact set of CMP 50HX
  (`10de:1e09`) cards currently present on the host (BDFs must match this
  boot; they are not transferred between machines or power cycles).

`install.sh` validates with `--cover-system` at the start of the NVUU stage and
refuses before touching the ESP on any error. It backs up existing
`tx.ini`/`t2.ini`..`t9.ini` into
`/opt/cmp50hx-unlock/backups/tpc-plan-configs-<ts>/`.

## Install and iteration

The first installation must be a full install (it installs the patched module
with patch 11 and `cmp50_preunlocked_handoff=1`):

```bash
sudo bash ./install.sh --tpc-plan docs/tpc-plans/llm-tpc72.conf --fb-20g
```

`--efi-only` is supported only **after** such a full install:
`check_nvuu_driver_stack` verifies the installed module's
`cmp50_preunlocked_handoff` parameter and the modprobe option before changing
the boot entry. It is the intended way to iterate a plan without rebuilding
modules:

```bash
sudo bash /opt/cmp50hx-unlock/install.sh \
  --tpc-plan /path/to/new-plan.conf --fb-20g --efi-only
```

`--tpc-plan` is mutually exclusive with `--tpc68`, `--repo-efi` and
`--no-efi`; `--no-codec` and `--fb-20g` work as in the normal installer.
A dry run (`--dry-run`) prints the per-card passes and their lists, but is
syntax-only: it exits before the host-coverage and patch-11 checks. Run
`python3 linux-gen3/tpc_plan.py validate --cover-system PLAN` explicitly.

## Screening DEF/CP TPCs (mandatory)

`[DEF]`/`[DISABLE_CP]` TPCs are often real manufacturing defects. Enabling a
bad one can produce an Xid 31/MMU fault, a hang, or silent wrong results
without any Xid in the kernel log. Never copy one card's TPC list to another
card, and never use `all-off-def` in a plan. Start with healthy `[OFF]` TPCs
only, then add candidates incrementally (one card at a time) and screen every
card after each cold boot.

On a headless Linux host without `nvcc`:

```bash
# map BDF -> GPU UUID
nvidia-smi --query-gpu=index,pci.bus_id,uuid --format=csv,noheader

# bit-exact compute screen (INT32, FP32/FP64 FMA, atomicAdd)
sudo env CUDA_VISIBLE_DEVICES=<uuid> \
  python3 tools/cuda_check/ptx_check.py 0
# expected: RESULT PASS total_bad=0 device=0 SM=<expected SM>

# on a mismatch/launch error: locate suspect SM ids
sudo env CUDA_VISIBLE_DEVICES=<uuid> \
  python3 tools/cuda_check/ptx_smid.py 0

# RT ray-query hit-map, per BDF (build first: bash tools/rt-bench/build.sh)
sudo tools/rt-bench/build/vk_rt_bench --mode hitmap \
  --shader tools/rt-bench/build/rayquery_hitmap.spv \
  --expect-pci 0000:82:00.0
# expected: hitmap: PASS 256x256 bad=0 ...

# codec+RT stage and functional codecs/NVJPG
sudo bash codec-fuse/verify.sh --functional
# expected: VERIFY PASS
```

Also check `journalctl -k -b` for new `NVRM: Xid` or uncorrected AER errors,
the live TPC/SM map with
`sudo python3 linux-gen3/cmp50hx-tpc-diag.py --verbose`, and the plan
configs on the ESP. Each chained NVUU pass rewrites `loader.log`, so after
the boot it normally shows only the last pass (`select_bdf matched ...` and
its TPC-EDIT result); earlier passes are confirmed by the final live TPC/SM
counts of every card and by the `tx.ini`/`t2.ini`..`t9.ini` configs (each
having its own `select_bdf`).

If a combination fails, bisect by explicit lists: test each candidate alone
on top of the healthy baseline, exclude failing candidates, and confirm the
surviving combination on a cold boot. A card whose candidate is defective
stays at its verified-healthy maximum; 72 SM cannot be promised for silicon
that fails the screen. For a whole-GPC FLR card all six TPCs of that GPC must
stay named (a partial GPC fails the rc7 verifier), so a defect there means
returning to a plan without that GPC unlock.

## Verify after reboot

```bash
sudo python3 /opt/cmp50hx-unlock/linux-gen3/cmp50hx-tpc-diag.py --verbose
sudo grep -aE 'ENUMERATE: tx-select-bdf matched|TPC-EDIT: RESULT|multi-GPU pass complete' /boot/efi/loader.log | tail -40
sudo bash /opt/cmp50hx-unlock/codec-fuse/verify.sh --functional
sudo nvidia-smi --query-gpu=pci.bus_id,pci.link.gen.current,pci.link.width.current --format=csv
nvidia-smi topo -p2p r; nvidia-smi topo -p2p w
```

Expected: each planned card shows its expected active TPC/SM count,
codec+RT verification passes on every card, PCIe remains Gen3 x16 where it was
verified before, and P2P reports OK between CMP cards. `loader.log` normally
shows only the last pass (each chained EFI rewrites it); the per-card
`select_bdf` configs on the ESP and the final TPC/SM counts cover the earlier
passes.
Upstream verified `--tpc68` on kernel 7.0.0-44; a host on another kernel (for
example 6.8) must be validated on hardware before trusting the result.

## Reference 3-GPU result (kernel 6.8.0-136, driver 610.43.03)

`docs/tpc-plans/llm-tpc72.conf` is the production plan for a three-card
20 GiB host. BDFs are current for that host only; re-validate on any other
boot/machine. Final state: **72 + 68 + 68 = 208 SM** (104 TPC) versus
62 + 66 + 60 = 188 SM before this plan:

- `0000:82:00.0` (72 SM, 36 TPC): whole-GPC2 FLR; healthy `GPC0.TPC0`,
  `GPC1.TPC0` plus all six screened `GPC2.TPC0..TPC5`.
- `0000:81:00.0` (68 SM, 34 TPC): healthy baseline plus screened
  `GPC3.TPC0`. Excluded: `GPC0.TPC3` (Xid 38 + Xid 109 at boot, `ptx_check`
  timeout) and `GPC4.TPC3` (`ptx_check` timeout, hit-map did not pass).
- `0000:02:00.0` (68 SM, 34 TPC): healthy baseline plus screened
  `GPC2.TPC5`, `GPC4.TPC0`, `GPC4.TPC5`. Excluded: `GPC2.TPC2` (silent FP32
  FMA errors, 256 bad of 1,048,576, no Xid) and `GPC0.TPC1` (passed the PTX
  screen and RT hit-map, but a real `llama-server` model load produced Xid 31
  MMU fault in GPC0; see below).

72 SM on every card was not possible on this silicon: two of 81's and two of
02's DEF/CP candidates failed screening. All enabled TPCs pass the bit-exact
PTX screen and Vulkan RT hit-map, codec+RT `verify.sh --functional` reports
`VERIFY PASS`, links stay Gen3 x16, P2P is OK and no NVRM Xid/AER appears.
**The `GPC0.TPC1` case shows that the synthetic screens are necessary but not
sufficient:** after the PTX/RT screens passed, loading the production
`llama-server` model (`muse-glimmer-1.5-30b-q8_0`, all three GPUs) triggered
Xid 31 on the GPC containing that TPC. Always finish screening by loading the
real workload (and a short generation) with the candidate enabled.
Removing the whole-GPC part would drop the 82 card back to 60 SM, so its six
DEF-classified TPCs must remain screened on every firmware/driver change.

## Rollback

Keep a snapshot of `/boot/efi` (at least `EFI/50HX`, `tx.ini`, `t2.ini`..
`t9.ini`, logs) before changing the boot chain. Restoring that snapshot and
rebooting returns the previous boot configuration; the installer's per-run
config backup is in `/opt/cmp50hx-unlock/backups/tpc-plan-configs-<ts>/`.
The NVUU boot entry stays the same; fallback firmware boot entries are not
removed by this mode. A full cold power cycle without the NVUU entry returns
the cards to their stock fuse-shadow state.
