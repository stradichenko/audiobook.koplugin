# Chotu-TTS kernel optimization plan

Opened 2026-12-25. Goal: take the shipped Chotu build from RTF 0.34 to 0.20 to 0.24 on the Libra Colour, so a 2.29M or 4.54M model from the tiny-voca family can reuse the same kernels and still keep up.

## Current budget

From `dev/chotu-probe/PORT_STATUS.md` (M6), per 8 s of audio on the MT8110, single core, fp32:

| stage | time | share |
|---|---:|---:|
| predictor | 1.91 s | 75% |
| vocoder | 0.62 s | 25% |
| total | 2.53 s | RTF 0.316 |

The probe's earlier split put the decoder at 73% of the predictor. The loop-order fix, walking one weight row against four frames instead of one frame at a time, is already in `kokoro/include/chotu_kernels.h` and is the reason the build lands at 0.34 rather than the first measured 0.52 to 0.57.

## What is already optimized

- `chotu_gemm_f32` is NEON (`vmlaq_f32`, four accumulators) and processes four frames per weight row. It is used by the predictor and the vocoder.
- The FFT has a precomputed twiddle table (`kokoro/src/kok_fft.c`), so the analysis/synthesis pair does not recompute cosines per butterfly.
- The model dimensions are small: decoder 160 wide, 4 heads of 40, 4 loops, window 122 plus 2 sinks, at 80 frames per second. The per-frame GEMM is about 256K multiply-accumulates per loop, or about 1.02M per frame over four loops.

## What is still scalar

1. **Attention.** In `kokoro/src/chotu_pred.c`, `block_forward` computes each score with a scalar `for (d = 0; d < hd; d++)` over 40 elements, then a second scalar loop for the weighted value sum. Per frame that is about 82K multiply-accumulates across four heads and four loops, roughly 8% of the GEMM arithmetic but scalar against a four-wide vector path, so its time share is larger. This is the main remaining target.
2. **Softmax and RoPE.** `softmax` calls `expf` per score and `rope` calls `cosf`/`sinf` per angle. Both are small in aggregate at 80 frames per second, but they sit on the critical path of every frame.
3. **The qkv split.** Three `memmove` calls per token per head move the packed GEMM output into separate q, k and v layouts. The call overhead is small but it is per frame and per loop.
4. **Layernorm and FiLM.** Both run scalar over `T * dim` elements per loop per chunk.

## Ranked changes

| # | Change | Where | Expected saving | Risk |
|---|---|---|---|---|
| 1 | NEON attention: four keys per vector, four accumulators for scores, vector weighted sum | `chotu_pred.c` block_forward | 0.3 to 0.5 s per 8 s | summation order changes, keep the correlation gate |
| 2 | Pipeline predictor and vocoder across chunks on the two cores | new worker in `chotu_server.c` | up to 0.62 s per 8 s | scheduling with KOReader; keep a single-thread fallback |
| 3 | Vectorize the vocoder's depthwise and pointwise convolutions and the harmonic source | `chotu_voc.c` | 0.1 to 0.2 s per 8 s, single-thread path only | gating tolerance |
| 4 | Write q, k and v directly from the GEMM instead of splitting | `chotu_pred.c`, `chotu_kernels.h` | 0.05 to 0.1 s per 8 s | layout changes across the port |
| 5 | Vectorize layernorm and FiLM, and table the RoPE angles per chunk | `chotu_pred.c` | 0.05 s per 8 s | none material |

Change 2 is the largest single win and the least arithmetic risk. The predictor and the vocoder are already staged per chunk: the predictor produces `pred` and `voc_in`, the vocoder consumes `voc_in`. Running chunk k+1's predictor while chunk k's vocoder renders keeps the audio order unchanged, because the vocoder output is still consumed in chunk order.

## Projected result

| configuration | predictor | vocoder | wall per 8 s | RTF |
|---|---:|---:|---:|---:|
| shipped | 1.91 | 0.62 | 2.53 | 0.316 |
| attention SIMD only | 1.50 | 0.62 | 2.12 | 0.265 |
| pipeline only | 1.91 | 0.62 | 1.91 | 0.239 |
| attention SIMD plus pipeline | 1.50 | 0.62 | 1.50 | 0.188 |
| plus the scalar cleanup | 1.45 | 0.62 | 1.45 | 0.181 |

Allow 10% for scheduling and synchronization overhead, which puts the realistic target at 0.20 to 0.24.

Once the pipeline is in, the vocoder is off the critical path: wall time is the predictor's 1.5 s, and the vocoder's 0.62 s runs underneath it. Change 3 then does not reduce wall time until the predictor drops below 0.62 s, so it only matters for the single-thread fallback.

## What this buys the voca candidates

The tiny-voca family reuses the transformer and source-filter structure. Scaling the optimized predictor by multiply-accumulates per frame:

| model | predictor MACs per second vs Chotu | projected predictor | projected RTF with pipeline |
|---|---:|---:|---:|
| micro-voca-english, 2.29M | about 2x | 2.9 to 3.2 s per 8 s | 0.36 to 0.42 |
| tiny-voca-english, 4.54M | about 4x | 5.8 to 6.4 s per 8 s | 0.72 to 0.82 |

That makes micro-voca a comfortable fit on tier A and tiny-voca-english borderline, which matches the candidate order in `dev/voca/PLAN.md`. The projection ignores the voca source-filter head, which is much cheaper than Chotu's ConvNeXt vocoder, so the real figures should be slightly better.

## Progress 2026-12-25

Implemented:

- **Attention SIMD.** `chotu_dot_f32` and `chotu_axpy_f32` in `kokoro/include/chotu_kernels.h`; the score dots, the value accumulation and the XSA self-subtraction in `block_forward` use them. The scalar path is unchanged for host builds.
- **Predictor/vocoder pipeline.** `chotu_server.c` runs the next chunk's predictor while the previous one renders, with a two-slot ring and a copy of each predictor result. `--no-pipeline` or `CHOTU_PIPELINE=0` selects the sequential path. `CHOTU_TIMING=1` prints predictor time, vocoder time, wall and VmHWM as JSON on stderr.
- **Build.** `-pthread` on the server in the Makefile and in `cross-build-chotu-tts.nix`, which now also builds `chotu_pred_gate` for ARM.

Verified:

- ARM gate under qemu (`-cpu cortex-a15`): `pred` and `audio` pass on all calls, with the same correlations as the host scalar build. `dec_in` fails from call 1 on both host and ARM; this predates the change and is recorded below.
- Pipelined and sequential output are byte-identical on host and on ARM under qemu, and the timing sidecar matches.

Measured, host x86 with two pinned cores, 25.5 s of audio:

| mode | wall | predictor | vocoder | RTF |
|---|---:|---:|---:|---:|
| sequential | 6.90 | 5.57 | 1.29 | 0.271 |
| pipelined | 4.95 | 4.80 | 1.51 | 0.194 |

Wall tracks the predictor in the pipelined run, which is what full overlap looks like.

Device measurement, test Kobo MT8110, 4.25 to 4.78 s clauses, fp32 blob:

| configuration | wall per clause | predictor | vocoder | RTF |
|---|---:|---:|---:|---:|
| stock, one core online, pipeline disabled | 1.327 | 0.982 | 0.335 | 0.311 |
| two cores online, sequential | 1.327 | 0.982 | 0.335 | 0.311 |
| two cores online, pipelined | 1.028 | 0.982 | 0.340 | 0.242 |

The pipeline takes the device from 0.311 to 0.242, a 22.6% gain. Peak RSS is 9536 KB sequential and 9676 KB pipelined, a 140 KB increase. Pipelined and sequential WAVs are byte-identical, and the gate's `pred` and `audio` stages pass on the hardware with the same correlations as qemu.

Two findings change the shipping picture:

1. **The stock kernel runs with engine 1 offline.** `/sys/devices/system/cpu/online` reads `0`, so `sysconf` sees one CPU and the pipeline disables itself. The measurement above required `echo 1 > /sys/devices/system/cpu/cpu1/online`, which was reverted afterwards. On the device as shipped, the pipeline is inert.
2. **The attention change is neutral within noise.** Sequential predictor is 0.982 s per 4.25 s of audio, against 1.91 s per 8 s (1.015 per 4.25 s) for the shipped build. The NEON path is correct and costs nothing, but it does not move the number.

Decision point: either the plugin onlines CPU1 while synthesising, which needs a power measurement, or the single-core path needs a further lever.

### Final result, same session

Three more changes followed the profile: the KV cache shift became a ring buffer, the inner GEMM got a software prefetch, and the cross build moved to `-O3 -funroll-loops`. Eight frames per weight row was tried and was neutral, so it is not part of the shipping change.

| configuration | RTF median | min | max | peak RSS |
|---|---:|---:|---:|---:|
| stock, one core online, sequential | 0.254 | 0.245 | 0.259 | 9680 KB |
| CPU1 online, pipelined | 0.192 | 0.188 | 0.199 | 9828 KB |

Output and the timing sidecar are byte-identical to the pre-optimization build (WAV md5 unchanged). The single-core path alone is an 18% improvement over 0.311; the pipeline supplies the rest when CPU1 is online.

Profile, single core, four clauses: all GEMMs 1.91 s, attention 0.83 s, everything else 1.51 s. The ring buffer removed about 0.4 s of cache shifting, and the prefetch plus `-O3` removed about 0.1 s from the projections. The remaining GEMM cost is the next target, and attention is still about 20% of the predictor.

Reaching 0.20 no longer requires a new model or the second core: the stock single-core path is 0.254, and the second core takes it to 0.192.

### The setting and its power cost

The second-core path ships behind a Chotu voice-menu setting, "Use both CPU cores (faster, more battery)", default off. When it is on, the queue brings CPU1 online before the server spawns and restores it when the servers stop; it never takes offline a core it did not bring online. The queue also runs one Chotu server, which is the shape every measurement here used.

A 20 s sample on the unplugged Libra, with the gauge's 26 mA steps: idle about -89 mA, synthesising on one core about -164 mA, synthesising with CPU1 online and the pipeline about -197 mA. The pipeline finishes a clause in 0.90 s against 1.19 s, so the energy per clause is roughly a wash, about 0.78 J on one core against 0.71 J on two. The gauge resolution is too coarse for a precise claim, and the default stays off.

Correction to the estimate above: attention is about 8% of the GEMM's multiply-accumulates. Its NEON path removes scalar overhead, but the gain is likely smaller than the first estimate. The pipeline is the measured win. If the device lands near 0.24, the next lever is GEMM weight reuse (eight frames per weight row), not more attention work.

Open item: the gate's `dec_in` comparison fails from call 1 while `pred` and `audio`, which are derived from the same buffer, pass. The likely cause is a speaker-term convention between the golden node and the port's buffer; the functional gates are clean.

## Measurement and gates

- Device: Libra Colour, `btservice` paused, user CPU time. On this device user CPU equals wall, so both are recorded.
- Corpus: the 12 sentences in `dev/snt-bench.sh`, plus the 90-chapter stress file.
- Report median and p95 RTF, peak RSS, and underruns in a 30-minute run.
- Gate after each change: audio correlation at least 0.99999 against the current build, stage gates still passing, no increase in peak RSS beyond 1 MB.
- Stop if RTF p95 is not below 0.9 on tier A after changes 1 and 2.

## Order

1. Profile the current build per stage to confirm the scalar-attention share. One day.
2. Change 1, attention SIMD. One to two days.
3. Change 2, the pipeline, behind a runtime switch. One day.
4. Changes 3 to 5 if the target is not met. One to two days.
5. Re-run the device bench and update `dev/chotu-probe/RESULTS.md` and `docs/TTS_ENGINE_COMPARISON.md`.
