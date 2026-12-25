---
title: Glossary
description: Short definitions of the TTS, audio and licensing terms used across the documentation.
categories: [index]
tags: [pkb, glossary, terminology]
---

# Glossary

Terms are listed alphabetically. Each entry gives a one- or two-sentence definition followed by links to the notes that cover it in depth.

**Acoustic student**: the small neural network in a distilled piperlite-style model that predicts an acoustic latent from the duration model's phoneme timings; growing its hidden width buys prosody headroom but not audio cleanliness. See [SOTA: sanoTTS](docs/SOTA_sanotts.md), [sanoTTS engine](sanotts/README.md).

**BYO weights**: bring-your-own-weights delivery, where the plugin ships only the runtime and the user downloads model data in-app, keeping restricted model licenses from attaching to the plugin's distribution. See [sanoTTS-jp provenance](sanotts-jp/PROVENANCE.md), [SOTA: sanoTTS](docs/SOTA_sanotts.md).

**Dizione**: the permissively licensed phonemizer used by the tiny-voca family, combining a CMUdict-derived lexicon, a small neural grapheme-to-phoneme model, and text-normalization rules in about 5.3 MB of data; its phoneme inventory differs from the Piper IPA map. See [SOTA: small TTS](docs/SOTA_small-tts.md), [tiny-voca evaluation plan](dev/voca/PLAN.md).

**DSP voice**: a sanoTTS voice whose decoder emits harmonic-plus-noise controls rather than a neural waveform, at roughly 104k to 110k parameters. See [Harmonic-plus-noise decoder](glossary.md), [SOTA: sanoTTS](docs/SOTA_sanotts.md).

**Duration student**: the network that predicts per-phoneme frame counts in a distilled TTS model; its outputs drive both timing and the word-timing sidecar. See [sanoTTS engine](sanotts/README.md), [sanoTTS kernel benchmarks](dev/snt-bench-RESULTS.md).

**Flow-matching TTS**: a generator that produces continuous audio latents by integrating a learned velocity field in a few steps instead of sampling a discrete codec; it buys quality and streaming latency at the cost of an iterative decode loop. See [SOTA: small TTS](docs/SOTA_small-tts.md), [SOTA: sanoTTS](docs/SOTA_sanotts.md).

**Harmonic-plus-noise decoder**: a source-filter vocoder that synthesizes speech from a harmonic wavetable plus a noise component, controlled by 40 harmonic and 24 noise bands; cheaper than a neural decoder at equal intelligibility but less natural. See [SOTA: sanoTTS](docs/SOTA_sanotts.md), [sanoTTS-jp provenance](sanotts-jp/PROVENANCE.md).

**Int8 quantization**: storing weights and activations in 8-bit integers with per-channel scales, which cuts model size and fits ARM integer kernels; the decoder stage near the waveform stays the most precision-sensitive part. See [SOTA: sanoTTS](docs/SOTA_sanotts.md), [sanoTTS kernel benchmarks](dev/snt-bench-RESULTS.md).

**Lexicon G2P**: grapheme-to-phoneme conversion from a pronunciation dictionary instead of espeak-ng, used by the nano engine to avoid a copyleft front end at runtime. See [sanoTTS engine](sanotts/README.md), [sanoTTS G2P gate corpora](dev/snt-g2p-corpus.md).

**NEON**: ARM's 32-bit SIMD instruction set; the sanoTTS kernels vectorize only the disjoint lane axis so integer results stay byte-identical to the scalar reference. See [sanoTTS kernel benchmarks](dev/snt-bench-RESULTS.md), [sanoTTS engine](sanotts/README.md).

**Phoneme ID map**: the mapping from IPA phonemes to integer token ids that a TTS model was trained on; ids above a voice's vocabulary must be dropped before synthesis. See [sanoTTS engine](sanotts/README.md), [SOTA: sanoTTS](docs/SOTA_sanotts.md).

**Piperlite**: the small VITS variant used by sanoTTS and this plugin's pq8 and f32 engines, with a duration model, an acoustic student and a neural decoder. See [sanoTTS engine](sanotts/README.md), [Paradee plan](dev/paradee/PLAN.md).

**RTF (real-time factor)**: synthesis wall time divided by audio duration; below 1 is faster than playback, and the plugin's degrade ladder escalates when rolling RTF crosses 1.2. See [sanoTTS kernel benchmarks](dev/snt-bench-RESULTS.md), [Platform audio architecture](docs/PLATFORM_AUDIO.md).

**sanoTTS**: Ampixa Labs' tiny neural TTS runtime and voice catalogue, the low-resource tier between Piper and espeak-ng in this plugin. See [sanoTTS engine](sanotts/README.md), [SOTA: sanoTTS](docs/SOTA_sanotts.md).

**sanoTTS-jp**: the Japanese sibling project whose MIT runtime this plugin vendors while leaving the restricted weights and dictionary to the user. See [sanoTTS-jp provenance](sanotts-jp/PROVENANCE.md), [SOTA: sanoTTS](docs/SOTA_sanotts.md).

**Source-filter synthesizer**: a waveform generator that shapes a pulse train at the predicted pitch and a noise source through a time-varying filter whose cepstrum is predicted once per frame, so no neural vocoder runs at audio rate; sanoTTS nano and the tiny-voca family both use one. See [SOTA: small TTS](docs/SOTA_small-tts.md), [SOTA: sanoTTS](docs/SOTA_sanotts.md).

**UTMOS**: a learned mean-opinion-score predictor for speech naturalness, reported on a 1 to 5 scale; useful for ranking models but not a substitute for a listening test, and not comparable across different prediction pipelines. See [SOTA: small TTS](docs/SOTA_small-tts.md).

**VITS**: the end-to-end TTS architecture (prior encoder, flow, decoder) that Piper and piperlite instantiate; its ONNX graph cannot be loaded by unrelated runtimes, which is why Kitten TTS was rejected. See [Paradee plan](dev/paradee/PLAN.md), [Piper benchmark](dev/benchmark/README.md).
