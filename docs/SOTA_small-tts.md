---
title: SOTA: small TTS
description: Survey of 2026 TTS models and methods in the 0.3M to 8M parameter class, measured against sanoTTS, Chotu-TTS and espeak-ng.
categories: [research, tts]
tags: [sanotts, chotu, tiny-voca, tts, embedded, quantization, licensing, kobo]
---

# SOTA: small TTS
> As of 2026-12-25. Mode: survey. Scope: Hugging Face and arXiv releases in the 0.3M to 8M parameter class, plus the runtimes and training recipes around them, measured against the plugin's sanoTTS, Chotu-TTS and espeak-ng engines at v0.6.27 (HEAD 3553755). Every source is dated; nothing cited is older than 18 months except the Pocket TTS paper.

## TL;DR

- The 1M to 5M class caught Kokoro-82M. micro-voca-english reaches UTMOS 4.53 and 0.70% mean WER at 2.29M parameters against Kokoro's 4.52 and 0.64% at 82M; tiny-voca-english reaches 4.55 and 0.66% at 4.54M.[^1][^2][^3]
- Chotu-TTS ships by default and is the quality baseline: RTF 0.34, 10.9 MB resident, 6.8 MB on disk, eight voices. It remains the smallest complete model with a published figure, mean UTMOS 4.35, but it is no longer the quality leader in its size class. The 1.16M nano-voca variant is reported at 4.53, and the 2.29M micro-voca at 4.53.[^1][^4][^5]
- The winning architecture is the one we already ship. tiny-voca uses a 25,862-parameter source-filter waveform head, the same family as the sanoTTS harmonic-plus-noise decoder and Chotu's source/filter head, not a neural vocoder.[^6][^7][^8]
- Autoregressive codec language models remain a dead end on device. M5-TTS, at 50M language-model parameters plus a codec, reaches RTF 0.653 on four Xeon Gold cores.[^9]
- The sub-300K frontier is intelligible but not natural. PAWP-300K reports 6.88% English WER at 281K parameters, and its 1.5M sibling scores UTMOS 2.84 on the leaderboard sets.[^10][^11]
- The integration tax is the front end, not the network. The tiny-voca lineage ships about 5.3 MB of lexicon and G2P data in a CMUdict-derived phoneme inventory, not the IPA map our sanoTTS lexicon G2P uses.[^1][^8]
- Licenses are workable. The tiny-voca family, Kokoro-7M-Distill, Inflect-Nano, nano-edge-tts and phonon-31m are Apache-2.0; Pocket TTS is CC-BY-4.0; the smaller phonon variants are CC-BY-NC and cannot ship.[^1][^12][^13][^14][^15][^16]

## Landscape

### Our baseline

| Engine | Parameters | Bytes on disk | Quality evidence | Device RTF |
|---|---:|---:|---|---:|
| espeak-ng | formant synthesis | about 1 MB binary, plus voice data | not natural by design | far below real time |
| sanoTTS int8 (kristin) | about 1.4M | 680 KB | UTMOS 4.12, upstream self-report | 0.077 on a Libra Colour |
| sanoTTS nano (heart-nano) | 104K | about 180 KB | UTMOS 2.74 (fr-nano) | not wired |
| Chotu-TTS v0.3 | 806K (reported as 792K) | 6.8 MB fp32, eight voices | mean UTMOS 4.35, self-report; listener preferred over kristin | 0.34 on a Libra Colour |

The sanoTTS numbers and the kristin RTF come from the previous evaluation and the device bench.[^6][^7] Chotu ships as the default quality backend: the port measures 0.34 RTF with 10.9 MB resident, and the build stays fp32 because int8 doubles the output level through the cepstral envelope.[^4][^5][^17]

### The public comparison

The most useful evidence is the Open TTS Leaderboard, which scores models on Seed-TTS, CV3-Eval, MiniMax, Neyshekar and ZTTS2-Mini with Qwen3-ASR WER and UTMOS22.[^3] Its live results endpoint returned errors during this survey, so the table below is the recomputation published on the micro-voca-english card, which claims the same code reproduced the official runs exactly on a check set. It is not an official leaderboard entry.[^1]

| Model | Parameters | Mean WER | UTMOS | License |
|---|---:|---:|---:|---|
| tiny-voca-english (oddadmix) | 4.54M | 0.66% | 4.55 | Apache-2.0 |
| micro-voca-english | 2.29M | 0.70% | 4.53 | Apache-2.0 |
| nano-voca-english | 1.16M | 0.82% | 4.53 | Apache-2.0 |
| n4ze3m/tiny-voca | 4.5M | 0.74% | 4.43 | Apache-2.0[^18] |
| Kokoro-82M | 82M | 0.64% | 4.52 | Apache-2.0 |
| Paradee-8M-v1.3 | 8M | 0.68% | 4.38 | Apache-2.0 |
| nano-edge-tts-standalone | 3.3M | 0.74% | 4.44 | Apache-2.0 |
| PiVo-1.4M | 1.4M | 0.86% | 4.33 | Apache-2.0 |
| PAWP-TTS-1.5M | 1.5M | 1.79% | 2.84 | CC-BY-4.0 |

One correction to the first pass: nano-voca-english returned HTTP 401 from the Hugging Face API and its files are not publicly downloadable as of 2026-12-24. Its row is reported by the micro-voca card, not verified here.[^1]

### Beyond the leaderboard

- **Kokoro-7M-Distill** is Kokoro-82M distilled to 7,477,702 parameters and 28.7 MB fp32, with one voice, RTF 0.022 on four CPU threads, Apache-2.0. It keeps the Kokoro graph, so the C runtime already in this repo is most of the integration work.[^12]
- **Inflect-Nano-v2** is a 3,966,721-parameter VITS model at 15.97 MB fp32, UTMOS 4.386, 10.72x real time on four CPU threads, with a blind community preference test of 63.9%.[^13]
- **Pocket TTS** ships English variants at 1.9M, 6.9M and 18.2M parameters including the decoder, streams on CPU, and reaches about 6x real time on two cores of a MacBook Air M4. It is CC-BY-4.0 and autoregressive at 12.5 Hz over continuous VAE frames.[^16][^19] A third-party 2.05M causal decoder replacement puts 4.8 s of audio through a Raspberry Pi Zero W in 3.9 s on CPU in ggml Q8_0.[^20]
- **Kitten TTS 2 Nano** is 17M parameters per language, eight languages, 17.4 MB int8 or 8.8 MB int4, Apache-2.0. It is the multilingual option at this size; the earlier Kitten Nano measures UTMOS 4.22 in the Inflect matrix, and Kitten 2 Nano publishes no naturalness figure.[^21][^13]
- **phonon-31m-en** is 31M parameters excluding the audio tokenizer, 41M stored, 64.5 MB q8, streaming, Apache-2.0. Its 4.5M, 6.8M and 13.3M siblings are CC-BY-NC, so they can inform but not ship.[^15]
- **MOSS-TTS-Nano** is 100M parameters, Apache-2.0, and too heavy for the device tier.[^22]
- **PiVo-1.4M** is a complete 1.4M-parameter stack with an 816,597-parameter FARGAN-derived vocoder at 16 kHz. It lands at UTMOS 4.33 and describes its own output as sometimes metallic.[^23]

### Methods worth taking

- **PAWP-TTS** ([arXiv:2611.29455](https://arxiv.org/abs/2611.29455)) is the reference for going below 1M: a deterministic front end, a non-autoregressive network at 24 kHz, a decoder-centric iSTFT head, and shared-basis weight programming. The 281K model keeps 6.88% English WER; the 1.49M model reports 1.50% CER.[^10]
- **WAND** halves the cost of autoregressive TTS with windowed attention plus distillation, cutting KV cache by up to 66.2% at near-constant per-step latency.[^24]
- **SPADE** halves transformer depth with WER-guided pruning and multi-level distillation, for up to 1.7x RTF at near-parity.[^25]
- **"Same Bit Width, Different Outcomes"** remains the quantization rule: per-tensor scales can fail even at 8 bits, and the decoder or vocoder is the most precision-sensitive stage.[^26]
- **"Hearing's Blind Spots"** profiles waveform decoding as the dominant CPU kernel cost and explores spending less compute where hearing masks it.[^27]
- **"Pushing CPU Speech Synthesis to the Wall"** reaches 2.71 audio-seconds per CPU-second on Kokoro with request-sized concurrency, which is a runtime tuning result rather than a model result.[^28]
- **Ninada** contributes a split-graph streaming VITS scheme across twelve scripts, relevant only if sub-sentence latency becomes a goal.[^29]
- **Paradee** remains the closest distillation reference at 8M parameters, and its ONNX Runtime baseline is the reason ONNX is not our deployment path.[^30]

### Ruled out or deferred

- **Hojo-TTS-Light V2** stays rejected for the reasons in the disposition note: a sequential frame loop, memory bandwidth, and a 2.41 GB checkpoint.[^31]
- **Irodori-TTS v5** is a 1.19B-parameter Japanese model in its "Small" variant, with no device path.[^32]
- **M5-TTS** at 50M plus codec is the clean negative result for codec language models.[^9]
- **small_tts** at 4.6M is non-commercial and needs 0.6 to 1.4 GB of RSS for its front-end dictionaries.[^33]
- **PAWP-300K** and other sub-300K models are not natural enough to displace espeak-ng on quality grounds; they are useful as architecture references.

## Findings

1. **The frontier moved, and it moved to our architecture.** The tiny-voca family matches Kokoro-82M's naturalness at 1/18 to 1/36 the parameters, using a source-filter head with 25,862 parameters instead of a neural vocoder.[^1][^2][^8] That is the same bet sanoTTS and Chotu already make.[^6][^34]

2. **Chotu's position needs restating.** The shipped build is 806K parameters, 6.8 MB fp32, 10.9 MB resident, RTF 0.34, and it is the smallest complete model with a published naturalness figure, 4.35.[^34][^4][^17] The 1.16M nano-voca row claims 4.53, and the public 2.29M micro-voca claims 4.53 with 0.70% WER.[^1] The quality gap is real but modest, and the smallest of those rivals is not currently downloadable.

3. **The public 2.29M model is the actionable candidate.** micro-voca-english has eight voices in four styles, ships an ONNX graph and a permissively licensed phonemizer, and reports about 370x real time on four x86 threads.[^1] At 12.4 MB fp32 plus 5.3 MB of G2P data it is roughly three times Chotu's disk footprint, which is within the budget the shipped engine established.

4. **The 4.5M tier buys the last decimal.** tiny-voca-english reaches 0.66% WER and 4.55 UTMOS at 21.4 MB fp32.[^2] That is Kokoro-class quality at one eighteenth of Kokoro's size, and it is the strongest argument that our Piper-lite tier should be a 4M to 8M neural model rather than a 60 MB voice.

5. **Source-filter decoding is the cost control.** The tiny-voca head predicts a cepstrum once per 256-sample frame; the sanoTTS nano decoder does the same through a 47K-parameter controls head.[^6][^8] The independent profiling work agrees that waveform decoding dominates CPU cost, which is why adding a neural vocoder would erase the size win.[^27]

6. **Word timing survives in this family.** tiny-voca predicts a duration for every phoneme, so the read-along highlight can use the same per-phoneme timing that drives sanoTTS today.[^8][^6] Pocket TTS, a flow language model over VAE frames, exposes no equivalent per-phoneme timing.[^16]

7. **The front end is the real porting cost.** The tiny-voca lineage ships a 3.45 MB lexicon and a 1.84 MB G2P model in a CMUdict-derived inventory, while our lexicon path speaks the Piper IPA map.[^1][^8] Either the inventory is mapped or the dizione data ships, and the 5.3 MB would dominate a 1 MB model.

8. **The quality gap is training data, not inference.** tiny-voca was trained from scratch on 17.6 hours of synthetic speech from Qwen3-TTS VoiceDesign, with durations from wav2vec2 forced alignment and adversarial spectral losses, on one RTX 4090 for 7.7 hours.[^8] That recipe is reproducible inside this project.

9. **Autoregressive codec models still do not fit.** M5-TTS needs four Xeon cores for RTF 0.653 at 50M parameters plus codec; Hojo was rejected for its sequential frame loop and memory bandwidth; Pocket TTS is the one autoregressive candidate worth measuring because its English model is 1.9M parameters.[^9][^31][^16]

10. **Sub-300K is intelligibility, not naturalness.** PAWP-300K's 6.88% English WER is respectable, but the family's own 1.5M model scores UTMOS 2.84.[^10][^11] That tier can only replace espeak-ng if the bar is intelligibility rather than naturalness.

11. **Quantization rules from the previous evaluation still hold.** Per-channel scales and a higher-precision decoder tail are the two audits; nothing in the new releases changes them.[^26]

12. **We have no device numbers for any 2026 candidate.** Chotu now has local measurements, but every figure for the candidates is vendor-reported on x86, Apple silicon or a Pi Zero W. The one ARMv7 datapoint for a non-Chotu model is ONNX Runtime at about RTF 2.59 for an 8M model, which is why a C port gates every adoption decision.[^30][^4]

## Comparison vs current repo

| Engine or candidate | Parameters | Bytes | UTMOS | Evidence on device | Disposition |
|---|---:|---:|---:|---|---|
| espeak-ng | formant | about 1 MB | not applicable | shipped, fastest | keep for language coverage |
| sanoTTS kristin int8 | about 1.4M | 680 KB | 4.12 | RTF 0.077, Libra Colour | shipped |
| sanoTTS heart-nano | 104K | about 180 KB | 2.74 | none | bottom rung, unwired |
| Chotu-TTS v0.3 | 806K | 6.8 MB fp32, 10.9 MB RAM | 4.35 | RTF 0.34, Libra Colour | shipped, quality baseline |
| micro-voca-english | 2.29M | 12.4 MB fp32 ONNX | 4.53 | none | benchmark first |
| tiny-voca-english | 4.54M | 21.4 MB fp32 ONNX | 4.55 | none | benchmark second |
| Kokoro-7M-Distill | 7.48M | 28.7 MB fp32 | not reported | RTF 0.022, x86 four threads | Piper-lite candidate |
| nano-edge-tts-standalone | 3.3M | 7 MB decoder plus text side | 4.44 | RTF 0.0127, M4 | method reference |
| Pocket TTS 2M | 1.9M | about 4.2 MB q8 | not reported | 0.81 RTF, Pi Zero W | watch, measure AR latency |
| PAWP 300K / 1.5M | 0.28M / 1.49M | 0.28 MB / 5.98 MB | 2.84 at 1.5M | none | architecture reference only |

## Benchmark plan

The port and measurement sequence lives in [tiny-voca evaluation plan](../dev/voca/PLAN.md). It starts with shared kernel work on the Chotu runtime, then a desktop ONNX reproduction, golden dumps per stage, a C port of the encoder, duration predictor, prosody heads and cepstral source-filter, a precision pass, and a Libra Colour bench against kristin and Chotu on the same harness.

## Recommendations

1. **Optimize the shared kernels before adding a model.** The shared kernel work is done and measured. Single-core RTF on the Libra fell from 0.311 to 0.254 through a KV ring buffer, a GEMM prefetch and `-O3`; with CPU1 online the predictor/vocoder pipeline reaches 0.192. Output is byte-identical to the pre-optimization build. The stock kernel leaves CPU1 offline, so the out-of-the-box number is 0.254; the dual-core path is a Chotu setting that defaults off. Plan, profile and measurements in [Chotu optimization](../dev/chotu-probe/OPTIMIZATION.md).[^5][^17]

2. **Benchmark micro-voca-english first.** It is public, Apache-2.0, has eight voices and published leaderboard-derived numbers, and it is the smallest verifiable model that beats Chotu on naturalness.[^1] Gates: desktop UTMOS at least 4.45 and WER at most 1.0%, then a C port with device RTF at most 0.7 and no buffer underrun on the tier that receives it.

3. **Re-check nano-voca-english before any port work.** Its reported 1.16M size is the direct replacement for Chotu, but the repository is inaccessible today. Do not plan around it until the files download.[^1]

4. **Evaluate Kokoro-7M-Distill for the Piper-lite tier.** The existing Kokoro C runtime makes this the cheapest quality upgrade above Chotu, and the graph is a configuration variant rather than a new architecture.[^12][^30]

5. **Measure Pocket TTS 2M latency on the device before committing.** It is the only autoregressive candidate in the right size class, it streams, and the Pi Zero W datapoint suggests the compute fits.[^16][^20] If its per-frame loop is too slow on the Libra, close it.

6. **Do not chase sub-300K quality or non-commercial phonon.** PAWP is an architecture reference, and the phonon 4.5M to 13.3M family cannot ship under CC-BY-NC.[^10][^15]

7. **Carry the training recipe into the parked distillation work.** Synthetic teacher audio with forced-alignment durations and adversarial spectral losses is what closed the gap at 1M to 5M parameters, and it is reproducible on the homelab GPU.[^8][^30]

## Coverage disclosure

- **Searched:** Hugging Face API by downloads, trending score, creation date since 2026-09-01 and keyword families (tiny, small, lightweight, on-device, streaming, micro, nano, harmonic-plus-noise, DDSP, Kokoro distill); raw model cards for every candidate; the Open TTS Leaderboard space metadata and model roster; arXiv API across five query families, each sorted by submission date and filtered to 2025 or later; the arXiv API for every cited ID; GitHub API for the Pocket TTS tree; and the local repository.
- **Not covered:** no candidate model was downloaded or executed; there is no device measurement for any candidate and no listening test beyond the owner's Chotu comparison; nano-voca-english returned HTTP 401 and could not be verified; the Open TTS Leaderboard results endpoint returned errors on every call and its results repository is private to this account, so cross-model numbers come from the micro-voca card; the Kyutai blog body is client-rendered and unreadable, so Pocket TTS claims come from its GitHub README and the fastdec card.
- **Dropped in verification:** the claim that nano-voca-english is publicly available (it is not); the plan to read leaderboard results live (not possible); treating sanoTTS UTMOS 4.12 as independent (it is upstream self-report); the earlier statement that Chotu had no device measurement (it ships with a measured 0.34 RTF).
- **Limitations:** UTMOS pipelines differ between cards; the micro-voca table is a local recomputation, not an official leaderboard entry; all candidate footprints are fp32 unless stated; vendor RTF figures use x86, Apple silicon or a Pi Zero W; the Chotu numbers are local, measured on the Libra Colour with `btservice` paused.

## References

[^1]: oddadmix. "micro-voca-english: a 2.29M-parameter eight-voice English TTS model." Hugging Face, 2026. [microvoca2026card](@microvoca2026card). https://huggingface.co/oddadmix/micro-voca-english (accessed 2026-12-24)
[^2]: oddadmix. "tiny-voca-english: a 4.54M-parameter English TTS model." Hugging Face, 2026. [tinyvocaenglish2026card](@tinyvocaenglish2026card). https://huggingface.co/oddadmix/tiny-voca-english (accessed 2026-12-24)
[^3]: Hugging Face Audio. "Open TTS Leaderboard." Hugging Face Space, 2026. [openttsleaderboard2026](@openttsleaderboard2026). https://huggingface.co/spaces/hf-audio/open_tts_leaderboard (accessed 2026-12-24)
[^4]: audiobook.koplugin. "TTS engine comparison." Local documentation, 2026. [tts_engine_comparison](@tts_engine_comparison). https://github.com/stradichenko/audiobook.koplugin/blob/master/docs/TTS_ENGINE_COMPARISON.md (accessed 2026-12-25)
[^5]: audiobook.koplugin. "Chotu-TTS v0.3: ARMv7 feasibility probe results." Local documentation, 2026. [chotu_results](@chotu_results). https://github.com/stradichenko/audiobook.koplugin/blob/master/dev/chotu-probe/RESULTS.md (accessed 2026-12-25)
[^6]: audiobook.koplugin. "SOTA: sanoTTS." Local documentation, 2026. [sanotts_sota](@sanotts_sota). https://github.com/stradichenko/audiobook.koplugin/blob/master/docs/SOTA_sanotts.md (accessed 2026-12-24)
[^7]: audiobook.koplugin. "sanoTTS kernel benchmarks." Local documentation, 2026. [snt_bench_results](@snt_bench_results). https://github.com/stradichenko/audiobook.koplugin/blob/master/dev/snt-bench-RESULTS.md (accessed 2026-12-24)
[^8]: n4ze3m. "tiny-voca: a 4.5M-parameter two-voice English TTS model trained from scratch." GitHub, 2026. [tinyvoca](@tinyvoca). https://github.com/n4ze3m/tiny-voca (accessed 2026-12-24)
[^9]: Wenhao Li, Jingbin Hu, Shengming Ling, Xiaming Ren, et al. "M5-TTS: A Mini-Scale Multilingual and Multi-Dialect Text-to-Speech Language Model with Multi-Token Prediction." arXiv, 2026. [li2026m5tts](@li2026m5tts). https://arxiv.org/abs/2611.10162 (accessed 2026-12-24)
[^10]: Firoj Paudel. "PAWP-TTS: Phoneme-Aware Weight Programming for Compact Bilingual English-Nepali Speech Synthesis." arXiv, 2026. [paudel2026pawp](@paudel2026pawp). https://arxiv.org/abs/2611.29455 (accessed 2026-12-24)
[^11]: Firoj Paudel. "PAWP-TTS 1.5M: compact bilingual English-Nepali streaming TTS." Hugging Face, 2026. [pawp2026card](@pawp2026card). https://huggingface.co/Firoj112/pawp-tts-1.5m (accessed 2026-12-24)
[^12]: oddadmix. "Kokoro-7M-Distill: Kokoro-82M distilled to 7.48M parameters." Hugging Face, 2026. [kokoro7m2026card](@kokoro7m2026card). https://huggingface.co/oddadmix/Kokoro-7M-Distill (accessed 2026-12-24)
[^13]: owensong. "Inflect-Nano-v2: fixed-voice English TTS under four million parameters." Hugging Face, 2026. [inflectnano2026card](@inflectnano2026card). https://huggingface.co/owensong/Inflect-Nano-v2 (accessed 2026-12-24)
[^14]: drmhse. "nano-edge-tts: a 1.75M-parameter harmonic-plus-noise decoder for Kokoro-82M." Hugging Face, 2026. [nanoedgetts2026card](@nanoedgetts2026card). https://huggingface.co/drmhse/nano-edge-tts (accessed 2026-12-24)
[^15]: Gradium. "phonon-31m English: on-device streaming text-to-speech." Hugging Face, 2026. [phonon2026card](@phonon2026card). https://huggingface.co/gradium/phonon-31m-en (accessed 2026-12-24)
[^16]: Kyutai. "Pocket TTS: a lightweight CPU text-to-speech runtime." GitHub, 2026. [pockettts2026repo](@pockettts2026repo). https://github.com/kyutai-labs/pocket-tts (accessed 2026-12-24)
[^17]: audiobook.koplugin. "Chotu-TTS v0.3 port status." Local documentation, 2026. [chotu_port_status](@chotu_port_status). https://github.com/stradichenko/audiobook.koplugin/blob/master/dev/chotu-probe/PORT_STATUS.md (accessed 2026-12-25)
[^18]: n4ze3m. "tiny-voca: a 4.5M-parameter two-voice English TTS model." Hugging Face, 2026. [tinyvoca_card2026](@tinyvoca_card2026). https://huggingface.co/n4ze3m/tiny-voca (accessed 2026-12-24)
[^19]: Simon Rouard, Manu Orsini, Axel Roebel, Neil Zeghidour, Alexandre Defossez. "Continuous Audio Language Models." arXiv, 2025. [rouard2025calm](@rouard2025calm). https://arxiv.org/abs/2509.06926 (accessed 2026-12-24)
[^20]: fdemelo. "pocket-tts-fastdec-2m: a causal convolutional replacement for the Mimi decoder." Hugging Face, 2026. [pocketttsfastdec2026card](@pocketttsfastdec2026card). https://huggingface.co/fdemelo/pocket-tts-fastdec-2m (accessed 2026-12-24)
[^21]: KittenML. "Kitten TTS 2 Nano: 17M parameters per language." Hugging Face, 2026. [kittentts2nano2026card](@kittentts2nano2026card). https://huggingface.co/KittenML/kitten-tts-2-nano (accessed 2026-12-24)
[^22]: OpenMOSS Team. "MOSS-TTS-Nano: a 0.1B-parameter multilingual TTS model." Hugging Face, 2026. [mossttsnano2026card](@mossttsnano2026card). https://huggingface.co/OpenMOSS-Team/MOSS-TTS-Nano-100M (accessed 2026-12-24)
[^23]: Empero Research. "PiVo-1.4M: a complete two-voice English TTS stack in 1.4M parameters." Hugging Face, 2026. [pivo2026card](@pivo2026card). https://huggingface.co/empero-ai/PiVo-1.4M (accessed 2026-12-24)
[^24]: Hanna Lee, Tan Dat Nguyen, Jaehoon Kang, Kyuhong Shim. "WAND: Windowed Attention and Knowledge Distillation for Efficient Autoregressive Text-to-Speech Models." arXiv, 2026. [lee2026wand](@lee2026wand). https://arxiv.org/abs/2604.08558 (accessed 2026-12-24)
[^25]: Tan Dat Nguyen, Jaehun Kim, Ji-Hoon Kim, Shukjae Choi, et al. "SPADE: Structured Pruning and Adaptive Distillation for Efficient LLM-TTS." arXiv, 2025. [nguyen2026spade](@nguyen2026spade). https://arxiv.org/abs/2509.20802 (accessed 2026-12-24)
[^26]: Se Un Park, Yutae Kim, Junyoung Park. "Same Bit Width, Different Outcomes: Post-Training Quantization of Text-to-Speech Across Architectures." arXiv, 2026. [park2026same](@park2026same). https://arxiv.org/abs/2609.28974 (accessed 2026-12-24)
[^27]: Aayush Gupta. "Hearing's Blind Spots: Toward Perceptual Compute Allocation in Neural Text-to-Speech." arXiv, 2026. [gupta2026blindspots](@gupta2026blindspots). https://arxiv.org/abs/2610.14056 (accessed 2026-12-24)
[^28]: Pakorn Nathong, Kunat Pipatanakul. "Pushing CPU Speech Synthesis to the Wall: Extreme Inference Tuning under Serverless Architecture and Billing." arXiv, 2026. [nathong2026pushing](@nathong2026pushing). https://arxiv.org/abs/2610.00063 (accessed 2026-12-24)
[^29]: Hemanth HM. "Ninada: Sub-Clause Split-Graph VITS Streaming and Capability-Routed 24 kHz Speech Synthesis Across Twelve Scripts." arXiv, 2026. [hm2026ninada](@hm2026ninada). https://arxiv.org/abs/2611.10035 (accessed 2026-12-24)
[^30]: Sahil Mahendrakar. "Paradee: Distilling Kokoro-82M into an 8M-Parameter Single-Voice Text-to-Speech Model." arXiv, 2026. [mahendrakar2026paradee](@mahendrakar2026paradee). https://arxiv.org/abs/2610.06817 (accessed 2026-12-24)
[^31]: audiobook.koplugin. "Hojo TTS Light V2: disposition." Local documentation, 2026. [hojo_disposition](@hojo_disposition). https://github.com/stradichenko/audiobook.koplugin/blob/master/dev/hojo/DISPOSITION.md (accessed 2026-12-24)
[^32]: Chihiro Arata. "Irodori-TTS v5 Technical Report." arXiv, 2026. [arata2026irodori](@arata2026irodori). https://arxiv.org/abs/2612.20156 (accessed 2026-12-24)
[^33]: Andrija Petrovic, Boris Delibasic, Milos Milicevic, Vasilije Todorovic. "Small Enough for One Core: Multilingual Streaming TTS with 4.6M Parameters." arXiv, 2026. [petrovic2026small](@petrovic2026small). https://arxiv.org/abs/2612.24460 (accessed 2026-12-24)
[^34]: KingNish. "Chotu-TTS v0.3: a 792K-parameter duplex-streaming English TTS model." Hugging Face, 2026. [chotu2026card](@chotu2026card). https://huggingface.co/KingNish/Chotu-TTS-v0.3 (accessed 2026-12-24)
