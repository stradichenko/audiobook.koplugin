---
title: SOTA: sanoTTS
description: Evaluation of upstream sanoTTS updates and the on-device TTS ecosystem against the plugin's four engines.
categories: [research, tts]
tags: [sanotts, tts, embedded, quantization, licensing, dsp-decoder, kobo]
---

# SOTA: sanoTTS
> As of 2026-12-23. Mode: evaluate. Scope: upstream sanoTTS and the adjacent on-device TTS ecosystem, measured against audiobook.koplugin v0.6.25 (HEAD 5787dc1). Last evaluation: 2026-09-24. Every source is dated; nothing cited is older than 12 months.

## TL;DR

- There is no upstream code to port. Every runtime file this plugin vendors is byte-identical at upstream HEAD to our 2026-09-16 pin. The releases since then are voices, bindings and a new tiny engine, not fixes.[^1]
- The real update is a new voice family: 104k to 110k parameter nano voices with a harmonic-plus-noise decoder, published 2026-12-13 and 2026-12-23, at roughly 180 to 215 KB per voice against our 680 KB to 6.26 MB.[^2][^3]
- The port is cheaper than it looked. `snt_tiny.c` (MIT, new since our pin) already implements the harmonic-plus-noise synthesizer in C, one-to-one with `nano_dsp.py`. The missing pieces are an fp16 `.npz` loader, the 47k-parameter controls head, and wiring into `snt_nano`.[^1]
- The blocker is licensing, not engineering. The new voice packages carry no license grant, only a commercial-inquiry line; the repository license is GPL-3.0-or-later and the model cards say nothing more.[^2][^3]
- Two local defects surfaced that are worth fixing regardless of any upstream decision: the sanotts README misstated the license of the vendored pq8/front files (GPL-3.0, not MIT), and the persisted default voice is amy, which measures RTF 3.23 to 3.49 on the test Libra Colour while kristin measures 0.077.

## Landscape

### Upstream runtime: ampixa/sanoTTS

The project is a C inference runtime plus a voice catalogue. Its repository license is GPL-3.0-or-later with an MIT carve-out for an explicitly enumerated runtime subset (`snt_tts.c`, `snt_nano.c`, `snt_kernels_ref.c`, `snt_tiny.c`, their headers, the host and wasm ports, generated `nano_q8_meta.h`, and `mobile/`). `snt_front_q8.c`, `snt_piperlite_q8.c`, `snt_front_f32.c`, `snt_piperlite.c` and the voice blobs are not in the carve-out and remain GPL-3.0-or-later.[^1] That is compatible with this plugin's AGPL-3.0, but the notice had to name it correctly.

Engines in `mcu/src` at HEAD: `snt_tts.c` (classic int8), `snt_nano.c` (int8 front plus TinyVocos decoder), `snt_piperlite_q8.c` and `snt_front_q8.c` (our pq8 path), `snt_piperlite.c` and `snt_front_f32.c` (our f32 path), `snt_trellis.c` (research preview, predates our pin), and `snt_tiny.c` (new on 2026-12-15, a 26k-parameter engine with a full harmonic-plus-noise synthesizer).[^1]

The int16 integer chain is not shipped. `mcu/INT16_CHAIN.md` is still a design document, and the code guarded by `SNT_INT_CHAIN` is disabled upstream with the note that it "compiles, it is not correct".[^1]

### Voice families

- Classic piperlite: 1.4M to 1.8M parameters, 0.68 to 1.48 MB. This is our `int8` (kristin) and `pq8` (amy) path.
- heart: 888,097 parameters, 3.44 MB, harmonic-plus-noise decoder, 24 kHz. The old 2.27M package survives as `heart-2p27m`.[^2]
- Nano / DSP: 104k to 110k parameters, split as duration, acoustic, and a 47,234-parameter harmonic-plus-noise decoder. `heartnano-f16` is 104,215 parameters (75,504 B front plus 104,164 B fp16 decoder), 62-symbol vocabulary, 24 kHz. `fr-siwis-nano` is the French member at 214,725 B, 166-symbol piper-espeak vocabulary.[^2][^3]
- Tiny: `en-hfc-26k`, 26,435 parameters in one 53,254-byte file, 24 kHz, 166-symbol vocabulary, fixed arena of about 25 KB (25,648 B), runtime `snt_tiny`.[^4]

### Japanese: ayutaz/sanoTTS-jp

Code MIT, weights under `LicenseRef-sanoTTS-jp-Model-1.0` with output-use restrictions that propagate. Latest release v1.2.0 (2026-09-18) reduces static DIRAM by 49,320 B against v1.1.0 with bit-identical PCM; the weights and dictionary are unchanged from v1.0.0. Our vendored core is commit `96787e7`, which landed after the v1.2.0 tag, so the RAM work is already in our build. The unreleased master commit `79fd28f7` (2026-12-06) splits over-limit kanji sentences, but upstream tested it only under QEMU.[^5]

### Competing runtimes

- Kitten TTS 2 Pico: Apache-2.0, 7.2M parameters per language, 8.0 MB int8 or 4.0 MB int4, 8 languages, ONNX Runtime, 40 to 50 MB peak memory.[^6]
- tiny-voca: Apache-2.0, 4.5M parameters, English, trained from scratch, published 2026-12-20.[^7]
- audio.cpp: pure C++/ggml runtime with native sanoTTS voice support and an active December 2026 branch. The GitHub API reports no recognized license, so treat it as unlicensed until the LICENSE file is read.[^8]
- hn-fast: AArch64 Cortex-A72 NEON implementation of heart-nano, reporting 1.9 to 2.5 times the throughput of audio.cpp on a Pi 400. Same license caveat.[^9]

### Papers

The sanoTTS paper is the only published description of our engine family: 567,008 parameters, 679,832 int8 bytes, 0.22x real time on an ESP32-S3.[^10] The quantization survey is the most directly useful new work: per-tensor scales can be catastrophic even at 8 bits, the sensitive component is model-specific, and int8 through ONNX Runtime was slower than fp32 on both models they measured.[^11] T-Mimi gives the cleanest statement of the precision rule, keeping the final two transformer layers and final linear layers in FP32.[^12] I-Parakeet contributes integer-only techniques that transfer: an INT16 grid for normalization outputs, p99.9 calibration where activation maxima are heavy-tailed, and a minimax polynomial for Swish.[^13] `small_tts` is the closest new model in size class at 4.6M parameters, but it is non-commercial and its front-end dictionaries need 0.6 to 1.4 GB of RSS.[^14] Paradee, already tracked in this repo, adds a phase-lock post-filter that removes a residual buzz without training.[^15] Ninada contributes a streaming split-graph VITS scheme with halo and crossfade, relevant only if sub-sentence latency ever matters.[^16]

### Ruled out

- Supertonic 3: repository archived 2026-09-09, model license OpenRAIL-M. Never a component.[^17]
- rhasspy/piper: archived 2025-08-26. piper1-gpl is active at v1.9.2 (2026-12-15), but its changes since v1.9.0 touch phonemizer rule tables, Chinese alignment and server behavior, not the piperlite graph or the phoneme maps our engines use.[^18]
- The int16 chain: design only, explicitly not correct upstream.[^1]
- The 17-language nano expansion: tr and zh are explicitly non-commercial source datasets, ar names no license, and the voices need a 166-symbol front end our lexicon path does not speak.[^19][^20]

## Findings

1. **No upstream runtime change since our pin.** The blobs for `snt_tts.c`, `snt_nano.c`, `snt_piperlite_q8.c` and `snt_front_q8.c` at HEAD match commit `b2c226d7` exactly. Upgrading the pin buys voices and bindings, not fixes.[^1]

2. **The release wave since our last evaluation is voices.** `sanotts-v0.7.0` and `voices-v3` landed 2026-12-13, `sanotts-v0.7.1` with `en-hfc-26k` on 2026-12-15, and `sanotts-v0.8.0` with `voices-v4` on 2026-12-23. Only v0.7.1 and v0.8.0 have GitHub Release objects; v0.7.0 exists as a tag alone.[^19][^20][^4]

3. **The 110k nano family is the substantive change.** heart-nano is 104,215 parameters in about 180 KB, fr-nano is 214,725 B, and both output 24 kHz through the harmonic-plus-noise decoder. Upstream's own tables put fr-nano at WER 7.13% and UTMOS 2.74 against the classic fr-siwis at 11.23% and 1.88. These are author-run numbers, not independent.[^2][^3]

4. **The C synthesizer already exists.** `snt_tiny.c` implements the same FFT, minimum-phase cepstral path, 40 harmonic and 24 noise bands, splitmix64 noise and overlap-add as `nano_dsp.py`, and exposes `snt_tiny_render_controls()`. It is wired to the 26k tiny network, not to `snt_nano` or `dsp_decoder.npz`. The missing work is therefore the fp16 `.npz` loader, the 47k controls head, and the `snt_nano` wiring, not a from-scratch DSP port.[^1]

5. **The license split is narrower than we documented.** `LICENSE.MIT` covers an exhaustive list that excludes `snt_front_q8.c` and `snt_piperlite_q8.c`; those are GPL-3.0-or-later. Our README claimed MIT for all runtimes and blobs. AGPL-3.0 compatibility holds, but the notice was wrong and is now corrected in `sanotts/README.md`.[^1]

6. **The new voice packages have no license grant.** The model cards for `fr-siwis-nano`, `en-kristin-nano`, `en-amy-nano` and `en-hfc-26k` have no License section, only "for commercial use or licensing inquiries, contact Ampixa Labs". `meta.json` has no license key. The only affirmative repository-level license is GPL-3.0 on the Hugging Face card. pt/cs name CC0 as source-dataset provenance, not as a grant; tr and zh are explicitly non-commercial. Treat the new voices as repo-level GPL-3.0 with an unresolved commercial line, and get written terms before bundling.[^2][^3][^21]

7. **Upstream's quality evidence is self-reported and partly unaudited.** The vendor's own audit post states that no non-English voice has had a human listening test, and flags unresolved ambiguity about whether Gemini-derived training examples remain in v0.2 weights. Independent evidence for the ecosystem is thin: Hacker News coverage peaked at one point, and no third-party benchmark of any 2026-11 or 2026-12 voice exists.[^22]

8. **`en-hfc-26k` is the smallest complete C path, but it needs the 166-symbol front end.** 26,435 parameters, one 53,254-byte file, about 25 KB arena. The runtime is `snt_tiny`, and the vocabulary is the Piper espeak space, so it pairs with the espeak-ng binary we already bundle rather than the 62-symbol lexicon. A pure-JS port measured RTF 0.441 on an ARM64 handheld, which suggests real headroom in C, but no ARMv7 measurement exists.[^4][^23]

9. **sanoTTS-jp needs no re-pin.** We vendor `96787e7`, which is after the v1.2.0 tag commit, and the vendored stream code already carries the 139,264-byte arena. The weights and dictionary are unchanged from v1.0.0. The only open Japanese item is upstream's unreleased sentence splitter, which duplicates chunking our plugin already does.[^5]

10. **Kitten TTS 2 is not a viable middle rung on this hardware.** Apache-2.0 and small in bytes, but 8.0 MB int8 per language, 40 to 50 MB peak, and an ONNX Runtime dependency. Our own Paradee measurement recorded ORT at RTF about 2.59 on ARMv7 for an 8M model. Track, do not adopt.[^6][^24]

11. **A permissive from-scratch 4.5M model appeared: tiny-voca.** Apache-2.0, English, two voices, published 2026-12-20. It has no C runtime, so it is a training-side reference rather than an integration candidate.[^7]

12. **Supertonic is dead.** Repository archived 2026-09-09; the model license is OpenRAIL-M, which fails our redistribution rule. This closes a candidate that was still open at the last scan.[^17]

13. **The piper ecosystem moved without touching our path.** rhasspy/piper is archived; piper1-gpl is active and released v1.9.2 on 2026-12-15. Its changes are phonemizer rule tables and server behavior; nothing touches the piperlite graph, the phoneme ID maps or the espeak data our engines use.[^18]

14. **The quantization literature supports the design we already use, and suggests two audits.** Per-channel scales carry a 10.6 dB advantage over per-tensor; the decoder or vocoder is the most precision-sensitive stage; and protecting the final layers in higher precision recovers most of the quality at a fraction of fp32 size. The audits are: confirm every weight and activation scale we ship is per-channel, and confirm the decoder tail is fp16 or fp32 rather than int8.[^11][^12][^13]

15. **Two training-side ideas are worth carrying into our parked distillation work.** `small_tts` fixes the robotic low-voice artifact with a loss on the temporal spread of pitch and cepstral coefficients, which WER and speaker similarity did not detect. Paradee removes residual buzz with a phase-lock post-filter at inference time. Both target the exact artifact our A/B verdict recorded.[^14][^15]

16. **No sub-20M flow-matching or language-model TTS appeared in the window.** The sub-20M frontier is VITS and source-filter models, some distilled and some trained from scratch. There is no new architecture to bring; our four-engine shape is still the right one.[^14][^10]

17. **We remain the only e-reader integration.** GitHub repository and code searches for sanoTTS on Kobo, KOReader or e-readers return nothing. Adjacent ARM work exists on handhelds and Raspberry Pi, but no e-ink target.[^9][^23]

## Recent community-adopted models (recency merit)

- **sanoTTS 110k nano family** (`heart-nano` 104k, `fr-nano`, `amy-nano`, `kristin-nano`, `hfc-nano`): released 2026-12-13, from an established author with 571,348 Hugging Face downloads at repository level. [UNBENCHMARKED] no independent evaluation, and model-card numbers are self-reported.[^2][^3][^21]
- **en-hfc-26k**: released 2026-12-15, 53 KB, one third-party on-device datapoint (JS, RTF 0.441) but no independent quality benchmark. [UNBENCHMARKED][^4][^23]

## Comparison vs. current repo

Our shipped matrix, from `dev/snt-bench-RESULTS.md` and `ttsengine.lua:398-401`:

| Engine | Voice | Bytes on disk | Device RTF (Libra Colour) | Upstream successor | Successor bytes | Gap |
|---|---|---|---|---|---|---|
| int8 | kristin r7 | 680 KB | 0.077 (NEON, 1 core) | kristin-nano 110k | about 215 KB | needs DSP port; self-reported WER 4.57 / UTMOS 4.12 |
| pq8 | amy | 1.48 MB | 3.23 to 3.49 | amy-nano 110k | about 215 KB | amy is not real-time on ARMv7 |
| f32 | fr-siwis | 6.26 MB | not measured | fr-nano | 214,725 B | biggest size win, same teacher |
| nano | en_us_e12nano | 345 KB | not wired | heart-nano 104k | about 180 KB | engine exists, no Lua path |
| jp | saanotts-jp v4 int8 | 654 KB plus 13.7 MB dict | about 0.3 | unchanged | same | weights unchanged since v1.0.0 |

Local defects this run confirmed, independent of upstream:

- **Default voice vs. device reality.** `main.lua:377` and `piperqueue.lua:408` persist `amy` as the default, while `ttsengine.lua:425` and the README treat kristin as the default. A fresh install therefore lands on the one voice that measures RTF 3.2 to 3.5 on the test device. `dev/snt-bench-RESULTS.md:117-119` already names "flip the default voice to kristin" as the realistic product path.
- **Unpatched fp32 NEON edits.** `sanotts/mcu/src/snt_front_f32.c` (2 sites) and `snt_piperlite.c` (3 sites) carry `__ARM_NEON` code that no file in `sanotts/patches/` records. Packaging only fetches the core when `src/snt_tts.c` is missing, so a local tree keeps the edits and a clean clone or CI run builds without them.
- **nano is a complete engine with no user path.** `snt_server.c:33` supports `--engine nano`, `dev/snt-bench.sh:76-79` benches it, but no voice definition or menu entry exists and `package-for-kobo.sh:303-317` never copies `voice-nano`.
- **README drift.** `sanotts/README.md:14-21` lists three engines and omits the f32 engine; the manual rebuild block omits `snt_front_f32.c`, `snt_piperlite.c` and the French lexicon files, and still cites `snt_kernels_ref.c`.

### Local grounding

The measurements and provenance behind the comparison table live in four notes. [sanoTTS engine](../sanotts/README.md) documents the server, voices, patches and runtime flags; [sanoTTS kernel benchmarks](../dev/snt-bench-RESULTS.md) holds the device RTF matrix and the amy not-real-time finding; [sanoTTS-jp provenance](../sanotts-jp/PROVENANCE.md) pins the vendored Japanese core; and [Paradee plan](../dev/paradee/PLAN.md) records the ONNX Runtime baseline that rules out Kitten TTS on ARMv7.

## Recommendations

1. **Correct the licensing record, then keep it correct.** The sanotts README now states the real split (GPL-3.0-or-later for the pq8/front runtimes and voice blobs, MIT only for the enumerated upstream subset). Add the GPL-3.0 text or a clear source-offer pointer before the next release, and check the release zip's notices. This is documentation and packaging only.[^1]

2. **Flip the default sanoTTS voice to kristin.** One-line change at `main.lua:377` and `piperqueue.lua:408`, or migrate the persisted setting when it is still `amy`. It removes the worst first-run experience we ship and matches what the bench document already recommends.

3. **Bring the three upstream G2P lex fixes into `sanotts/nano_lex_g2p.c`.** Currency tenths scaling, the past-tense "lived" correction, and the optional unknown-word fallback hook. Diff size is about 1.3 KB. Gate with `dev/snt-g2p-gate.sh` and `dev/snt-ab.sh --ids` before accepting.

4. **Run a time-boxed DSP-voice spike, starting with fr-nano.** Targets: fp16 `.npz` loader, the 47k controls head, `snt_tiny_render_controls` as the synthesizer, and `snt_nano` wiring. fr-nano is the strongest case because it replaces 6.26 MB with 215 KB and our French lexicon already exists; heart-nano is second. Gates: byte or correlation A/B against upstream's Python reference, device RTF on the Libra, and a listening pass against the current voices. Do not merge the weights until step 5 resolves.

5. **Ask Ampixa for written terms on the new voice packs before bundling any of them.** The model cards offer only a commercial-inquiry line. If bundling is not granted, the sanoTTS-jp pattern already exists in this repo: ship the runtime and let the user download weights in-app. Either way the answer determines whether fr-nano or heart-nano can ship.

6. **Capture the fp32 NEON edits as patch 0005.** Otherwise CI and clean clones build a different binary from the one we bench, and the next person to reproduce the numbers will not be able to.

7. **Wire or remove the nano engine.** `voice-nano` is 345 KB that ships nothing and has no menu entry. Either wire it as an experimental fourth voice or delete the blobs; leaving it is the confusing middle.

8. **Track, no action this cycle:** `snt_tiny` plus `en-hfc-26k` as a possible bottom rung for the most memory-constrained Kindles; tiny-voca as a permissive training reference; audio.cpp and hn-fast as measurement rigs for NEON comparisons; upstream's Japanese sentence splitter, which our chunking already covers.[^4][^7][^8][^9][^5]

9. **Skip:** the int16 chain (upstream says it is incorrect), the 17-language nano expansion (license and vocabulary mismatch), Kitten TTS 2 (ONNX Runtime on ARMv7), Supertonic (dead), and the ESPHome component (still ships e12nano and has not moved to the new voices).[^1][^19][^6][^17]

## Coverage disclosure

- **Searched:** GitHub API (repository, commits, compare against pin, tags, releases, code search), Hugging Face API and raw model cards, arXiv API plus full text for five papers, SearXNG open-web queries, and the local repository including `sanotts/`, `sanotts-jp/`, `dev/` and the spike benchmarks. All arXiv IDs were re-verified through the API on 2026-12-23; none returned zero results.
- **Not covered:** no device measurement or listening test of any new voice; no execution of `snt_tiny` against a `dsp_decoder.npz`; no contact with Ampixa about licensing; no checksum verification of downloaded weights (sizes are as published); no independent benchmark of any 2026-11 or 2026-12 sanoTTS voice exists to consult. OLaPh and LatPhon were reviewed but have no release or license to evaluate.
- **Dropped in verification:** the claim that no C harmonic-plus-noise implementation exists (false; `snt_tiny.c` implements it); the per-voice CC0/GPL license map (unsupported by the model cards); the claim that the int16 chain landed (design only); and the recommendation to re-pin sanoTTS-jp to v1.2.0 (our vendored commit is already after it).
- **Limitations:** vendor quality numbers are self-reported and use automated predictors, not listener panels. All RTF numbers for our engines come from a single test device (`root@192.168.1.142`, Libra Colour / Monza), and the bench document notes that the MTK `btservice` daemon must be paused or int8 reads 0.157 instead of 0.077. Kitten TTS 2's and hn-fast's memory and speed claims are vendor-reported.

## References

[^1]: Ampixa Labs. "sanoTTS: tiny real-time neural text-to-speech runtime and voice catalogue." GitHub, 2026. [sanotts_repo](@sanotts_repo). https://github.com/Ampixa/sanoTTS (accessed 2026-12-23)
[^2]: Ampixa Labs. "heart-nano 104k voice package." Hugging Face, 2026. [sanotts_heartnano](@sanotts_heartnano). https://huggingface.co/ampixa/sanoTTS (accessed 2026-12-23)
[^3]: Ampixa Labs. "fr-siwis-nano voice package." Hugging Face, 2026. [sanotts_frnano](@sanotts_frnano). https://huggingface.co/ampixa/sanoTTS/tree/main/fr-siwis-nano (accessed 2026-12-23)
[^4]: Ampixa Labs. "sanotts-v0.7.1: en-hfc-26k." GitHub Releases, 2026. [sanotts_release_071](@sanotts_release_071). https://github.com/Ampixa/sanoTTS/releases/tag/sanotts-v0.7.1 (accessed 2026-12-23)
[^5]: ayutaz. "sanoTTS-jp: Japanese neural TTS for microcontrollers." GitHub, 2026. [sanotts_jp_repo](@sanotts_jp_repo). https://github.com/ayutaz/sanoTTS-jp (accessed 2026-12-23)
[^6]: KittenML. "Kitten TTS 2." GitHub, 2026. [kittentts](@kittentts). https://github.com/KittenML/KittenTTS (accessed 2026-12-23)
[^7]: n4ze3m. "tiny-voca: a 4.5M-parameter two-voice English TTS model trained from scratch." GitHub, 2026. [tinyvoca](@tinyvoca). https://github.com/n4ze3m/tiny-voca (accessed 2026-12-23)
[^8]: 0xShug0. "audio.cpp: C++/ggml audio inference engine." GitHub, 2026. [audiocpp](@audiocpp). https://github.com/0xShug0/audio.cpp (accessed 2026-12-23)
[^9]: tarelerulz. "hn-fast: heart-nano inference on Raspberry Pi." GitHub, 2026. [hnfast](@hnfast). https://github.com/tarelerulz/hn-fast (accessed 2026-12-23)
[^10]: Ashish Thapa. "sanoTTS: The Smallest Real-Time Neural TTS on a General-Purpose Microcontroller." arXiv, 2026. [thapa2026sanotts](@thapa2026sanotts). https://arxiv.org/abs/2608.21378 (accessed 2026-12-23)
[^11]: Se Un Park, Yutae Kim, Junyoung Park. "Same Bit Width, Different Outcomes: Post-Training Quantization of Text-to-Speech Across Architectures." arXiv, 2026. [park2026same](@park2026same). https://arxiv.org/abs/2609.28974 (accessed 2026-12-23)
[^12]: Haibin Wu et al. "T-Mimi: A Transformer-based Mimi Decoder for Real-Time On-Phone TTS." ICASSP, 2026. [wu2026tmimi](@wu2026tmimi). https://arxiv.org/abs/2601.20094 (accessed 2026-12-23)
[^13]: Taichi Nishimura. "I-Parakeet: Integer-Only Conformer ASR on Mobile NPU." arXiv, 2026. [nishimura2026iparakeet](@nishimura2026iparakeet). https://arxiv.org/abs/2609.30846 (accessed 2026-12-23)
[^14]: Andrija Petrović et al. "Small Enough for One Core: Multilingual Streaming TTS with 4.6M Parameters." arXiv, 2026. [petrovic2026small](@petrovic2026small). https://arxiv.org/abs/2612.24460 (accessed 2026-12-23)
[^15]: Sahil Mahendrakar. "Paradee: Distilling Kokoro-82M into an 8M-Parameter Single-Voice Text-to-Speech Model." arXiv, 2026. [mahendrakar2026paradee](@mahendrakar2026paradee). https://arxiv.org/abs/2610.06817 (accessed 2026-12-23)
[^16]: Hemanth HM. "Ninada: Sub-Clause Split-Graph VITS Streaming and Capability-Routed 24 kHz Speech Synthesis Across Twelve Scripts." arXiv, 2026. [hm2026ninada](@hm2026ninada). https://arxiv.org/abs/2611.10035 (accessed 2026-12-23)
[^17]: Supertone. "Supertonic 3." GitHub, 2026. [supertonic](@supertonic). https://github.com/supertone-oss-archive/supertonic (accessed 2026-12-23)
[^18]: OHF-Voice. "piper1-gpl." GitHub, 2026. [piper1gpl](@piper1gpl). https://github.com/OHF-Voice/piper1-gpl (accessed 2026-12-23)
[^19]: Ampixa Labs. "sanotts-v0.7.0 and voices-v3." GitHub Releases, 2026. [sanotts_release_070](@sanotts_release_070). https://github.com/Ampixa/sanoTTS/releases/tag/sanotts-v0.7.0 (accessed 2026-12-23)
[^20]: Ampixa Labs. "sanotts-v0.8.0 and voices-v4." GitHub Releases, 2026. [sanotts_release_080](@sanotts_release_080). https://github.com/Ampixa/sanoTTS/releases/tag/sanotts-v0.8.0 (accessed 2026-12-23)
[^21]: Ampixa Labs. "ampixa/sanoTTS voice catalogue." Hugging Face, 2026. [sanotts_hf](@sanotts_hf). https://huggingface.co/ampixa/sanoTTS (accessed 2026-12-23)
[^22]: Ashish Thapa. "294k does not equal 294k: sanoTTS errata and audit." Ampixa, 2026. [sanotts_blog](@sanotts_blog). https://ampixa.com/p/sanotts.html (accessed 2026-12-23)
[^23]: acoyfellow. "r36s-voice: en-hfc-26k on an ARM64 handheld." GitHub, 2026. [r36svoice](@r36svoice). https://github.com/acoyfellow/r36s-voice (accessed 2026-12-23)
[^24]: audiobook.koplugin. "Paradee port plan: Kokoro-family C runtime." GitHub, 2026. [paradee_plan](@paradee_plan). https://github.com/stradichenko/audiobook.koplugin/blob/master/dev/paradee/PLAN.md (accessed 2026-12-23)
