# Chotu-TTS v0.3 — ARMv7 feasibility probe results

**Date:** 2026-12-24
**Device:** test Kobo, MediaTek MT8110 (the Clara/Libra Colour class, same SoC
family as the Kindle 11th gen KT6 tier), 965 MB RAM, 2 cores, NEON + VFPv4.
**Binary:** `cross-build-chotu-probe.nix`, static musl armv7, `-O2 -mfpu=neon`.
**Kernel style:** per-output-channel int8 weights, per-row dynamic activation
quantisation, plain C with NEON intrinsics. No assembly, no twiddle caching,
no threading.

## Result

| group | ms per 10 s of audio | share |
|---|---:|---:|
| encoder | 122 | 4.6% |
| decoder (80 Hz, 4 loops) | 1906 | 72.7% |
| head (160 -> 88) | 18 | 0.7% |
| vocoder | 577 | 22.0% |
| **total** | **2622** | **RTF 0.262, 3.8x realtime** |

Single-threaded, and stable across the parameters that matter:

| parameter | RTF |
|---|---:|
| frames per chunk 1 / 4 / 8 / 16 / 32 | 0.274 / 0.265 / 0.263 / 0.264 / 0.264 |
| phonemes per second 8 / 13 / 20 | 0.259 / 0.263 / 0.269 |
| 30 s of audio, F=8 | 0.264 |

The device was not idle during the runs (load average about 5.5 from KOReader
and the SSH session), so these are pessimistic rather than optimistic.

## What it means

1. **The gate is passed with margin.** The M1 criterion was RTF under 0.5 on
   this class; the unoptimized baseline is 0.262 and does not depend on chunk
   size, so the streaming shape the plugin will use is not a risk.
2. **int8 helps, but less than on x86.** The decoder is 1906 ms in int8 against
   2656 ms in fp32, a 1.4x gain on ARMv7 (4.1x on the host). The device has no
   int8 dot-product instruction, so per-output-channel int8 stays worthwhile
   but is not the lever it is on a desktop.
3. **The decoder is the port.** 73 percent of the time is the 80 Hz transformer
   block, matching the host profile (97 percent predictor, 3 percent vocoder)
   in ordering if not in ratio. Optimisation effort goes there.
4. **The vocoder figure is a lower bound in the probe's favour.** It runs the
   analysis/synthesis pair with `cosf`/`sinf` recomputed per butterfly and
   omits the harmonic source and overlap-add, so the real cost is comparable
   but the constant is not representative. Twiddle caching alone should cut
   the FFT share substantially.

## Next step

Port the predictor to C against `kokoro/goldens/chotu-v03/` and re-run this
probe's numbers through the real model. If the port lands at or below 0.26
single-threaded, the Kindle tier gets neural speech at roughly 4x realtime.
