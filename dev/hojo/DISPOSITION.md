# Hojo TTS Light V2: disposition

Evaluated 2026-12-23. Sources: the GitHub repository (HojoAI/Hojo-TTS-Light-V2,
created 2026-12-11), the Hugging Face weights for both model variants, and the
technical report (arXiv 2612.20795, dated 2026-12-13). Everything was read
statically; none of their code was executed.

**Verdict: do not bring this in as a backend.** The design is wrong for the
devices in two independent ways, and none of the inference code is portable
without a C rewrite that would still face the same two limits. We take one
small hardening change and keep the 40M line on the watch list.

## What the project is

Two models and one PyTorch plus ONNX Runtime inference stack. The rest of the
tree is training code (RL datasets, LoRA, wandb), including two `.bak` copies
of `modeling.py`.

| | V2 | 40M-V2 |
|---|---|---|
| Backbone | 86.5M Qwen3-style LM, 28 layers, 7 kept | 31.3M LM |
| Head | 70.5M DiT, 1 to 4 steps | 30.9M spectral decoder |
| Frame rate | 12.5 Hz, 64-dim continuous latents | 50 Hz discrete tokens |
| Output | 24 kHz | 24 kHz |
| Voices | zero-shot cloning from reference audio + transcript | 17 baked voices in `voice.npz` |
| Bundle | 2.41 GB | 236 MB |
| Runtime | torch + ORT | ORT only |
| License | Apache-2.0, codec MIT (X-Codec-2.0), TTS code Apache-2.0 (CuteTTS) | Apache-2.0 |

Published efficiency: RTF 0.032 and 11.9 ms first audio on an RTX 4090. On an
Intel Xeon Platinum 8352V at 2.10 GHz with 4 ORT intra-op threads: RTF 0.71,
105.1 ms first audio. The report has no ARM or embedded measurement. Its own
limitations section says the model may struggle with "extremely long sentences
or highly prosody-shifting utterances", which is audiobook prose.

## Why no on-device backend

Two limits bind, and neither of them is parameter count alone.

**The frame loop is sequential.** These models are autoregressive per frame.
At 12.5 Hz the LM runs 12.5 forward passes per second of audio, each waiting
on the previous. The 40M runs at 50 Hz. Our own engines are non-autoregressive:
kokoro predicts durations, F0 and N in one pass per sentence, and sanoTTS does
one pass per utterance. On a slow core, NAR amortizes over a whole sentence
while AR pays the slowest stage every 80 or every 20 milliseconds.

**Memory bandwidth.** The AR loop streams every weight once per frame. Per
second of generated audio, at int8:

| Model | Weights streamed per audio second |
|---|---|
| V2 at 12.5 Hz | 157 MB x 12.5 = 1.96 GB/s |
| 40M at 50 Hz | 75.5 MB x 50 = 3.8 GB/s |
| hypothetical 40M at 12.5 Hz | 0.94 GB/s |

A Kobo-class SoC has single-digit GB/s of theoretical bandwidth shared with
the display and audio path. The model saturates the bus before a sentence
finishes, and that is before any compute cost.

The 40M's published numbers show the memory wall from the other side: peak RSS
of about 750 MB for a short sentence and 1.2 GB long-form, because ORT promotes
the bf16 weights to fp32 in memory. For scale, the sanoTTS voice we ship is a
392 KB q8 blob at RTF 0.153 on a Kobo Libra Color.

The V2 checkpoint makes the point moot: 2.41 GB of weights, of which about
1.45 GB is ONNX graphs, and the "CPU" path still imports torch and loads the
full safetensors package before swapping in ORT graphs.

## Item disposition

| Item | What it is | Disposition |
|---|---|---|
| V2 weights and inference | 2.41 GB, cloning-only, en/zh | Reject |
| 40M ONNX as a backend | 236 MB, 17 voices, no torch | Reject for devices, revisit only after a redesign |
| 40M as a desktop benchmark reference | compare quality against kokoro-82M | Open, not run (see below) |
| `onnx/cpu/engine.py` streaming engine | 80 ms frames, stop head, chunked VAE decode | Not applicable. Playback is per-sentence WAV clips with a clock (dev/audioout/PLAN.md) |
| `utils/dit_sampler.py` `CachedEuler`, `precompute_dit_conditions` | hoists time and speaker modulation out of the per-frame loop | Keep as an idea if a diffusion head ever lands in our runtime |
| `torch.isfinite(pcm).all()` guard | rejects non-finite PCM before it is emitted | Taken, see below |
| Stop head plus min/max length and text-budget caps | robust generation loop | Pattern reference only, we have explicit durations |
| Text normalizer (`nemo_text_processing`, `lingua`) | text normalization stack | No. Heavier and worse than textparser.lua |
| Segment manager, tokenizer, ONNX capacity graphs | GLM-style plumbing | No |
| Training code, Stop-Aware RL, LoRA | training recipe | No, we do not train |
| `voice.npz` baked speaker embeddings | precompute a voice offline and ship the embedding | Relevant only if cloning is ever added |

## The change we took

Our final float-to-int16 conversions did not gate non-finite samples. NaN
survives the clamps and reaches the cast, which is undefined behaviour and can
leave a full-scale click in the WAV. The conversions now map non-finite
samples to silence.

- `kokoro/src/kok_tts.c`: `write_wav`, NaN check before the clamps.
- `sanotts/snt_server.c`: `wav_cb` and the two engine output paths (pq8 and
  piperlite f32), same check.

The else-if chain is equivalent to the old pair of independent clamps for every
finite value, so output for valid audio is bit-identical.

The same hole exists in `snt_trellis_pcm16` in the vendored sanoTTS checkout
(`sanotts/mcu/`, git-ignored, pinned to the ampixa/sanoTTS snapshot). That copy
is not in the shipped server build and would be overwritten on the next
snapshot refresh, so it is an upstream candidate for ampixa/sanoTTS rather than
a local edit.

Verified 2026-12-23:

- `gcc -std=c99 -Wall -Wextra -fsyntax-only` on `snt_server.c` with the
  project's include set and `-DFSD_FAST_MATH`: clean.
- `make -C kokoro test`: text gate PASS.
- Guard semantics checked with a standalone harness on an identical code path:
  `0.5, -0.5, 2.0, -2.0, NaN, +Inf, -Inf` produced
  `16384, -16384, 32767, -32767, 0, 0, 0`.

## Watch list

The family stays interesting because 12.5 Hz continuous latents are the right
direction for streaming. What would change the verdict:

- a 12.5 Hz 40M-class release with quantized weights, which halves the
  bandwidth and drops RSS from 750 MB to a few hundred;
- any non-autoregressive member of the family, which is the real bar;
- an int8 ONNX export without the bf16 to fp32 promotion.

Even all three together leave an AR model competing for a bus-limited device.
Treat "marginal" as the ceiling until something in the family is NAR.

## Open item

The quality comparison was not run: Hojo 40M ONNX against our kokoro output on
a fixed passage, on the laptop, comparing prosody across a long sentence. It is
the only question the numbers cannot answer. It costs a Python environment and
236 MB of weights, and it should stay open until a Hojo model plausibly fits a
device, or until we want a cloning reference voice for server-side generation.
