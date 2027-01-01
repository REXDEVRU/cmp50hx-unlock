# CMP 50HX TPC/SM correctness screen (`cuda_check`)

Bit-exact correctness screen for a CMP 50HX after a TPC/SM unlock: INT32
mix, FP32 and FP64 FMA chains, shared-memory block reduction, global
`atomicAdd`, and a sustained FMA burn — every result recomputed on the host
and compared exactly. A defective or wrongly enabled TPC/SM surfaces as a
mismatch (`bad != 0`) or a CUDA launch error such as illegal memory access,
instead of silently wrong results. Use it per device after any
`u40x_tpc58_apply()` / NVUU `tpc_unlock` change and before trusting the new
SM count; it catches defective units that a mere SM census in
`nvidia-smi`/`ssdiag` cannot see.

Adapted (MIT) from ArseniiGoPro10's `cmp50hx-display-unlock` HS57 GPC4
screening tool — see `LICENSE.upstream` and the header in `cuda_check.cu`.
Local changes: device selectable (`argv[1]`) and a non-zero exit code when
any check fails.

## Build and run

Requires the CUDA toolkit (`nvcc`); TU102 is `sm_75`.

```bash
nvcc -O2 -arch=sm_75 -o cuda_check cuda_check.cu
./cuda_check        # device 0
./cuda_check 1      # device 1, ...
```

Expected healthy output (one line per check plus the summary):

```text
device=NVIDIA GeForce RTX 2080 Ti SM=58
INT32 mix: checked=16777216 bad=0 OK
FP32 fma chain: checked=16777216 bad=0 OK
FP64 fma chain: checked=16777216 bad=0 OK
SMEM reduce: blocks=65536 bad=0 sum=... expected=... OK
AtomicAdd: count=16777216 expected=16777216 bad=0 OK
Burn: ... ms, no launch errors
RESULT PASS total_bad=0 device=0 SM=58
```

Exit code is `0` only when every check is `OK`; any `FAIL`, launch error or
CUDA error exits non-zero. Pair it with the Vulkan RT hit-map
(`tools/rt-bench --mode hitmap`) when screening TPCs for RT defects that
compute kernels miss.

## No-nvcc variant: `ptx_check.py`

`ptx_check.py` runs the same style of screen without a CUDA toolkit: it
loads small inline PTX kernels (FP32/FP64 FMA chains, INT32 mix,
atomicAdd) through the driver API (`libcuda`) and compares every result
bit-exactly against a host recomputation (libm `fmaf`/`fma`). 1M elements
per kernel spread over 4096 blocks, so every SM is exercised. This is the
screen used to validate the 72 SM two-pass FLR unlock on dkpc
(2027-01-01, `RESULT PASS total_bad=0 SM=72`); use it where `nvcc` is not
installed. The card must be in its unlocked state from the normal boot
chain and the NVIDIA driver must be loaded. `ptx_smid.py` is the
bisect variant: it additionally stores `%smid` per thread and reports
which SM ids produced wrong results (stores that never land read back
as SMID 0 — the signature used to isolate dkpc card 2's defective
`GPC2.TPC0` in 2027-01).
