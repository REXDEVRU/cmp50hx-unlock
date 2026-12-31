# CMP 50HX RT performance measurements

Measured on the reference three-GPU CMP 50HX host (`llm`, `10de:1e09`, NVIDIA
610.43.03, Linux 6.8.0-136-generic) after the production codec+RT EFI was
installed. `llama-server` and other GPU workloads were stopped for the runs.
The GPUs kept default clocks; the default power limit was 170 W and the
maximum software limit is 225 W. PCIe trained at `8.0 GT/s x16`.

No RTX 2080 Ti was available locally. Its numbers below are public Blender
Open Data medians (Blender 4.2.0, OPTIX), not a same-host measurement.

Raw files:

- [`blender-4.2.0-optix-170w.json`](blender-4.2.0-optix-170w.json) — two
  independent official Blender Benchmark runs per GPU at 170 W.
- [`blender-4.2.0-optix-225w.json`](blender-4.2.0-optix-225w.json) — one
  official Blender Benchmark run per GPU at 225 W (temporary raised limit).
- [`rt-microbench-170w.json`](rt-microbench-170w.json) and
  [`rt-microbench-225w.json`](rt-microbench-225w.json) — custom Vulkan
  ray-query microbenchmark at both power limits (three invocations per GPU).
- [`blender-4.2.0-rtx2080ti-reference.json`](blender-4.2.0-rtx2080ti-reference.json)
  — saved Blender Open Data API responses used for the external reference.

## Environment and method

| Item | Value |
|---|---|
| GPUs | 3× CMP 50HX, 20 GB each, 62 / 66 / 60 active SMs (TPC unlock) |
| Driver / kernel | NVIDIA 610.43.03 / `6.8.0-136-generic` |
| PCIe | Gen3 x16 on all three cards |
| Default / maximum power limit | 170 W / 225 W per GPU |
| Max clocks reported by driver | 2100 MHz SM, 7001 MHz memory |
| Blender benchmark | Official CLI 3.3.0, Blender 4.2.0, script 3.1.2, `--device-type OPTIX` |
| Scenes | `monster`, `junkshop`, `classroom` (local results, not submitted) |
| Scene selection | one GPU per run via `CUDA_VISIBLE_DEVICES=<GPU UUID>` |
| Microbenchmark | `tools/rt-bench/bench.sh`: 3 warmup + 5 measured rounds, 500 dispatches × 4096 invocations × 2 rays = 20,480,000 ray queries per measured invocation |

Blender Open Data defines Score as estimated Cycles samples per minute,
summed over all benchmark scenes. Our parser sums the `samples_per_minute`
field from the three raw per-scene JSON results. The public reference was
obtained with the official query API:

- all OS: **2798.3139** median, 111 results;
- Linux only: **2813.9029** median, 15 results;
- Windows only: **2792.8394** median, 96 results.

The query URLs and raw API rows are in
[`blender-4.2.0-rtx2080ti-reference.json`](blender-4.2.0-rtx2080ti-reference.json).
The public BOD median is a mixed-system, mixed-driver public distribution and
is **not power-limit normalized**. A reference RTX 2080 Ti VBIOS lists a
250 W board-power target and a 280 W limit
([TechPowerUp VBIOS 279059](https://techpowerup.com/vgabios/279059/279059));
partner cards can differ. Our
CMP 50 HX ran first at 170 W and then at its software maximum 225 W, so all
percentages below must be read with that power-limit difference in mind.

## Microbenchmark (custom Vulkan ray query)

`bench.sh` runs `vk_rt_bench`, which selects each GPU by PCI BDF and Vulkan
UUID, checks `resource0+0x21168 == 1` before submitting, and runs two
ray-query casts per invocation (one hit, one miss) against a single-triangle
TLAS. Each invocation reports the median of five measured rounds and verifies
every hit, miss, and zero-error count.

At 170 W:

| GPU | PCI | Median of 3 invocation medians, Mray/s | Invocation medians, Mray/s | Max/min | Stable |
|---|---|---|---:|---|---:|---|
| 0 | `0000:03:00.0` | **164.122** | 164.122 / 164.416 / 164.103 | 1.0019 | yes |
| 1 | `0000:81:00.0` | **158.922** | 158.928 / 158.811 / 158.922 | 1.0007 | yes |
| 2 | `0000:82:00.0` | **158.915** | 158.891 / 158.930 / 158.915 | 1.0002 | yes |

At 225 W:

| GPU | PCI | Median of 3 invocation medians, Mray/s | Invocation medians, Mray/s | Max/min | Stable |
|---|---|---|---:|---|---:|---|
| 0 | `0000:03:00.0` | **159.306** | 159.306 / 159.044 / 164.179 | 1.0323 | yes |
| 1 | `0000:81:00.0` | **158.948** | 158.948 / 159.140 / 158.824 | 1.0020 | yes |
| 2 | `0000:82:00.0` | **163.982** | 164.010 / 163.977 / 163.982 | 1.0002 | yes |

All runs were inside the 1.10 stability limit. The trivial single-triangle
TLAS does not show a consistent gain from 170 W to 225 W: it is a short
dispatch/latency-bound regression probe, not a saturated path tracer. Its
purpose is to prove the RT pipeline executes consistently and to catch
regressions.

## Blender Benchmark 4.2.0 (OptiX)

Each GPU was run separately with `CUDA_VISIBLE_DEVICES` set to its UUID; the
launcher's `devices` output showed `NVIDIA CMP 50HX` with type `OPTIX`, and
the benchmark JSON recorded `device_type: OPTIX` with only the selected GPU.
All three scenes completed with no error.

### Profile A: 170 W (two independent runs per GPU)

| GPU | Active SMs | Run 1 Score | Run 2 Score | Mean Score | vs 2080 Ti median |
|---|---:|---:|---:|---:|---:|
| 0 (`03:00.0`) | 62 | 2672.29 | 2638.55 | **2655.42** | 94.89% |
| 1 (`81:00.0`) | 66 | 2607.57 | 2727.92 | **2667.74** | 95.33% |
| 2 (`82:00.0`) | 60 | 2632.50 | 2755.83 | **2694.17** | 96.28% |
| **CMP 50 HX median of 6 runs** | — | — | — | **2655.42** | **94.89%** |
| **CMP 50 HX median of per-GPU means** | — | — | — | **2667.74** | **95.33%** |

The six local runs span 2607.57–2755.83 (93.18%–98.48% of the 2080 Ti public
median), showing roughly ±2.5% run-to-run variation around the mean. At
170 W, the median of all local runs is 94.37% of the Linux-only 2080 Ti
median (2813.90) and 95.08% of the Windows-only median (2792.84).

### Profile B: 225 W (temporary maximum power limit, one run per GPU)

| GPU | PCI | Active SMs | monster | junkshop | classroom | Total Score | vs 2080 Ti median |
|---|---|---:|---:|---:|---:|---:|---:|
| 0 | `0000:03:00.0` | 62 | 1186.20 | 832.02 | 774.06 | **2792.28** | 99.78% |
| 1 | `0000:81:00.0` | 66 | 1161.44 | 830.85 | 773.18 | **2765.47** | 98.83% |
| 2 | `0000:82:00.0` | 60 | 1187.86 | 826.74 | 769.31 | **2783.91** | 99.49% |
| **CMP 50 HX median** | — | 62 | 1186.20 | 830.85 | 773.18 | **2783.91** | **99.49%** |
| **RTX 2080 Ti, external public median** | — | 68 | — | — | — | **2798.31** | **100%** |

At 225 W the local median is 98.93% of the Linux-only 2080 Ti median and
99.68% of the Windows-only median. Raising the limit from 170 W to 225 W
improved the per-GPU mean score by 5.2% / 3.7% / 3.3% (median-of-means
+4.4%). During the 225 W suite `nvidia-smi` reported up to 1950 MHz SM
clocks, up to 227.6 W board power (sensor rounding around the 225 W limit),
and 59–60 °C peak temperatures; the GPUs were restored to the 170 W limit
after the measurements.

### Comparison and caveats

- At **170 W**, the CMP 50 HX median is **94.89%** of the public RTX 2080 Ti
  Blender 4.2.0 OptiX median, with single-run values from 93.18% to 98.48%.
- At **225 W** (the maximum software power limit), the CMP 50 HX median is
  **99.49%** of that same public median (2783.91 vs 2798.31), with all three
  cards between 98.83% and 99.78%.
- The 2080 Ti public median is not a controlled same-driver/same-power
  measurement. Its reference VBIOS target is 250 W (limit 280 W), above both
  CMP profiles; the public BOD set also mixes boards, clocks, OS and drivers.
  These numbers therefore show a performance class, not an exact
  architecture-normalized ratio.
- All three cards land close to the 2080 Ti result despite having 60/62/66
  active SMs instead of 68; GPU 0 (62 SMs) scored above GPU 1 (66 SMs) in
  both profiles, indicating clock/power/memory effects dominate SM-count
  differences at this scale.
- The benchmark is Cycles OptiX, which exercises RT and Tensor hardware
  together; it is not a pure per-RT-core microbenchmark. Peak device memory
  was about 945–957 MB (`monster`), 4.55–4.56 GB (`junkshop`) and
  1.01–1.02 GB (`classroom`), well within 20 GB.
- These results do not claim that CMP 50 HX equals an RTX 2080 Ti in every
  game or renderer. They show that after activation the hardware RT path is
  fully usable and located in the same performance class for this benchmark.

## Reproducing

```bash
cd tools/rt-bench
sudo ./verify.sh
sudo ./bench.sh --out /tmp/cmp50hx-rt-bench
# with the official launcher and Blender 4.2.0 cached under /root:
sudo ./blender_bench.sh \
  --launcher /root/rt-bench-tools/benchmark-launcher-cli \
  --out /tmp/cmp50hx-blender-bench
```

To reproduce the 225 W profile, temporarily raise the limit with
`sudo nvidia-smi -pl 225`, verify `power.limit` via `nvidia-smi`, run the
benchmark, and restore `sudo nvidia-smi -pl 170` afterwards.

The raw benchmark programs, shaders, scripts, result JSON, and reference JSON
are tracked in the repository; Blender, the launcher archive, scenes, and the
1.3 GB cache are intentionally not committed.
