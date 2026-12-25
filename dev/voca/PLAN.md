# tiny-voca family: on-device evaluation plan

Status: planned, not started. Opened 2026-12-24, revised 2026-12-25 after Chotu-TTS shipped. See the [small TTS survey](../../docs/SOTA_small-tts.md).

## Goal

Decide whether a model from the tiny-voca family beats Chotu-TTS on sound at no worse than 0.7 RTF on the dual-core MTK tier, and whether it can replace sanoTTS kristin where memory is the binding constraint. The decision is made on device measurements against both incumbents, on the same text set and harness.

## Shipped baseline

| Engine | Device RTF | Peak RAM | Disk | Voices | Quality |
|---|---:|---:|---:|---:|---|
| espeak-ng | 0.015 | about 5 MB | 86 MB | many | robotic, the floor |
| sanoTTS int8 (kristin) | 0.063 | 1.4 MB | 5.5 MB | 1 | low, audible int8 floor |
| Chotu-TTS v0.3 | 0.34 | 10.9 MB | 6.8 MB | 8 | the quality baseline |

The rule that replaces "beat espeak-ng on speed": an engine only has to keep up on the tier that receives it. If its p95 RTF stays below 1.0 with the real playback buffer, and a 30-minute run produces no underrun, slower than espeak is acceptable. espeak-ng remains the fallback for every device that cannot hold that bound.

## Why this family

The tiny-voca lineage is the only public set that beats Chotu on published naturalness at a comparable size, and it uses the architecture this project already ships: a phoneme encoder, a duration predictor, prosody heads, and a source-filter waveform head with no neural vocoder. The public models are Apache-2.0, which fits the plugin's AGPL-3.0 distribution, and they predict per-phoneme durations, which the read-along highlight needs.

## Candidates

| Candidate | Params | Footprint | Published quality | Estimated device RTF | Role |
|---|---:|---:|---|---:|---|
| micro-voca-english | 2.29M | 12.4 MB fp32 ONNX, plus 5.3 MB G2P | UTMOS 4.53, mean WER 0.70% | 0.35 to 0.55 after kernel work | first target |
| tiny-voca-english | 4.54M | 21.4 MB fp32 ONNX | UTMOS 4.55, mean WER 0.66% | 0.7 to 0.95 after kernel work | step up, may not fit |
| nano-voca-english | 1.16M | 7.9 MB fp32 ONNX | UTMOS 4.53, mean WER 0.82% | 0.2 to 0.35 | best fit if released, HTTP 401 today |

Quality figures come from the micro-voca-english card's local recomputation of the Open TTS Leaderboard sets, not from an official leaderboard entry. The RTF estimates scale the Chotu predictor cost by MACs per frame: micro-voca is about 2x, tiny-voca-english about 4x, and its source-filter head is far cheaper than Chotu's ConvNeXt vocoder.

Order of work: micro-voca first because it is public and has eight voices. tiny-voca-english second only if the 2.29M graph is too small on prosody and the measured RTF leaves headroom. nano-voca is re-checked before any port work, never planned around.

## What is measured

Every candidate is measured on the same 240 Harvard sentences used by `dev/snt-bench.sh`, plus 20 paragraphs from a real book and the 90-chapter long-form stress file. Reported per engine:

- RTF: median and p95 over sentences, on each target device.
- Time to first audio for one sentence.
- Peak RSS after warm-up, from `/proc/<pid>/status`.
- UTMOS22 and WER (Whisper small.en and Qwen3-ASR, punctuation stripped) on the desktop reference.
- Word-timing drift: predicted phoneme boundary against forced alignment, per sentence.
- Non-finite or clipped samples, counted per run.
- Underruns in a 30-minute continuous playback with the production buffer depth.

Device matrix:

| Tier | Device | What must hold |
|---|---|---|
| A | Kobo Libra Colour, MT8110, two cores | RTF p95 below 0.9, no underrun |
| B | Kindle KT6 / MT8110 class, two cores | RTF p95 below 1.0, no underrun |
| C | single-core hard-float ARMv7 | RTF below 1.0 or the engine is not offered |
| D | soft-float Kindle (PW2 and older) | engine not offered, espeak-ng stays |

## Milestones

### W0: shared kernel work, two to four days

Status 2026-12-25: the shared kernel work is done and measured on the device. Single-core sequential RTF fell from 0.311 to 0.254 through the KV ring buffer, a GEMM prefetch and `-O3`; with CPU1 online the predictor/vocoder pipeline reaches 0.192 (0.188 to 0.199). Output and the timing sidecar are byte-identical to the pre-optimization build. Peak RSS is 9680 KB sequential and 9828 KB pipelined. The stock kernel keeps CPU1 offline, so the out-of-the-box number is 0.254; the dual-core path is a Chotu setting that defaults off. The W0 gate is met.

Do this before the port, because every candidate reuses the same kernels. Chotu's predictor is 1.91 s and its vocoder 0.62 s per 8 s of audio. The GEMM is already NEON and four-frame blocked. The remaining work is in [Chotu optimization](../chotu-probe/OPTIMIZATION.md): vectorize attention, remove the per-token split and layernorm overhead, table the vocoder's per-frame trigonometry, and pipeline the predictor against the vocoder across chunks on the two cores.

Gate: Chotu at 0.20 to 0.24 RTF on the Libra, byte-identical or correlation 1.000000 against the current build, no regression in the 90-chapter run.

### M0: desktop reference, one day

Fetch the ONNX graph and the dizione front end. Run the text sets through ONNX Runtime on the laptop. Reproduce the card's UTMOS and WER within 0.1 and 0.5 percentage points, and record RTF and peak RSS. No C work starts until this gate passes.

Gate: matching numbers, clean audio, no missing phonemes.

### M1: golden extraction, one day

Write `dev/voca/gen_voca_goldens.py`, modeled on `kokoro/tools/gen_chotu_goldens.py`. Promote intermediate tensors to graph outputs and dump inputs, states and outputs for ten sentences: phoneme embedding, encoder output, duration logits, frame features, prosody outputs, cepstrum, and waveform. Verify two runs are bit-identical.

Gate: deterministic dumps, every stage named and documented.

### M2: C port, five to eight days

Port in stage order: phoneme embedding, encoder, duration and pause predictor, frame transformer A with the prosody head, frame transformer B, cepstral head, source-filter renderer. Reuse the transformer and source-filter kernels optimized in W0, and the FFT from `kokoro/src/kok_fft.c`. Keep a scalar reference path and gate every stage against the goldens before relying on the vector path.

Gate: per-stage cosine similarity at least 0.9999, audio SNR at least 40 dB against the ONNX reference, no non-finite samples.

### M3: precision, two days

Start from fp32. The Chotu port showed that int8 through the cepstral envelope doubles the output level, and micro-voca has the same head shape, so do not assume an int8 bundle. Test fp16 weights and a per-channel int8 with a corrected envelope calibration separately, and keep whatever passes.

Gate: UTMOS drop at most 0.1, WER increase at most 0.3 percentage points, disk at most 16 MB including G2P data.

### M4: device bench, two days

Run the matrix above with `btservice` paused on the Kobo and the production audio pipeline for the underrun test. Include the 90-chapter stress run and the per-sentence p95.

Gate: RTF median at most 0.5 and p95 at most 0.9 on tier A, p95 below 1.0 on tier B, no underrun in 30 minutes, peak RSS at most 30 MB, first audio under 400 ms, no sentence above 2x the median.

### M5: listening and decision, one day

Twenty blind pairs against Chotu and kristin, same sentences, randomized order. Record preference and any artifact category. Write `dev/voca/RESULTS.md` in the format of `dev/snt-bench-RESULTS.md`.

Gate: at least 60% preference against Chotu before any menu entry. If it loses to Chotu, stop and keep Chotu.

## Risks and open questions

- **The front end is 5.3 MB.** dizione ships a 3.45 MB lexicon and a 1.84 MB G2P model in a CMUdict-derived inventory. Either map it onto the Piper IPA map and the existing lexicon path, or ship the data and accept the size. Decide at M1, not at M4.
- **ONNX ops may not map cleanly.** Rotary embeddings, dynamic shapes and the streaming state need checking before M2 is estimated.
- **The kernel estimates are MAC-based.** Chotu's measurement showed the loop order, not arithmetic, was the first bottleneck. Re-profile before trusting the candidate RTF column.
- **nano-voca is unavailable.** Do not assume its 1.16M size is reachable.
- **License audit.** Model and code are Apache-2.0. The training audio is synthetic, generated with Qwen3-TTS VoiceDesign. Confirm the dataset card and the generator's output terms before bundling any weights, and record the answer in `dev/voca/RESULTS.md`.

## Deliverables

- `dev/voca/gen_voca_goldens.py`
- `dev/voca/RESULTS.md`
- C sources under a new `voca/` directory, or inside `kokoro/src/` if kernel sharing wins out
- A `package-for-kobo.sh` branch and a voice menu entry, only after M5 passes
