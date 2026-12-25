---
title: Index
description: Entry point for the audiobook.koplugin documentation graph.
categories: [index]
tags: [pkb, overview, koplugin]
---

# Index

This note maps the project's documentation by subject. The plugin itself is a KOReader extension for Kobo, Kindle and Android e-readers that plays audiobooks and read-along EPUBs, and that can synthesize narration on the device. Entries below link the design notes, field reports and benchmark records that explain how it works and why each decision was taken. Code-level facts belong in the source and in `README.md`; the notes here carry measurements, investigations and upstream evaluations that the code cannot express.

## TTS engines and voice quality

- [sanoTTS engine](sanotts/README.md): the int8 neural tier, its four engines, local patches, punctuation handling and word-timing sidecar.
- [SOTA: sanoTTS](docs/SOTA_sanotts.md): the 2026-12-23 evaluation of upstream sanoTTS, the DSP voice family, the license split and the port estimate.
- [SOTA: small TTS](docs/SOTA_small-tts.md): the 2026-12-24 survey of the 0.3M to 8M parameter class against sanoTTS, Chotu and espeak-ng, including the leaderboard comparison and the license position.
- [tiny-voca evaluation plan](dev/voca/PLAN.md): the port and device benchmark plan for the tiny-voca family against kristin and Chotu.
- [Chotu kernel optimization](dev/chotu-probe/OPTIMIZATION.md): the ranked plan to take Chotu from 0.34 to 0.2 RTF by vectorizing attention and pipelining the predictor against the vocoder.
- [sanoTTS kernel benchmarks](dev/snt-bench-RESULTS.md): device RTF matrix on the Libra Colour, NEON and threading gates, and the finding that amy is not real-time on ARMv7.
- [sanoTTS-jp provenance](sanotts-jp/PROVENANCE.md): the vendored Japanese core, its pinned commit and the files deliberately not bundled.
- [sanoTTS G2P gate corpora](dev/snt-g2p-corpus.md): provenance of the English, French and OOV corpora behind the lexicon G2P gates.
- [Kokoro-family C runtime](kokoro/README.md): the hand-written C runtime for Kokoro-family models and the model semantics pinned during its port.
- [Paradee plan](dev/paradee/PLAN.md): the Kokoro-family C port experiment and the ONNX Runtime baseline it replaces.
- [Hojo disposition](dev/hojo/DISPOSITION.md): why the Hojo TTS Light V2 candidate was not adopted.
- [Piper benchmark](dev/benchmark/README.md): the original Piper-on-ARM benchmark harness.
- [Piper benchmark results](dev/benchmark/RESULTS.md): the short-form result table for that harness, with the long-form run in [extended results](dev/benchmark/RESULTS_LONG.md).
- [French voice package](sanotts/voice-fr/README.md): provenance and checksums for the fp32 fr-siwis voice.
- [heart-nano voice package](sanotts/voice-nano/README.md): provenance for the nano voice blobs that are staged but not yet wired.
- [Platform-native TTS](docs/NATIVE_TTS.md): the generic backend that drives a device-native engine without shipping proprietary voices.
- [Android TTS](docs/ANDROID_TTS.md): feasibility and implementation notes for the Android speech engine path.

## Playback, audio routing and devices

- [Platform audio architecture](docs/PLATFORM_AUDIO.md): how TTS audio reaches the user on each platform, including Bluetooth stacks and failure modes.
- [audioout daemon plan](dev/audioout/PLAN.md): the owned audio output tier and the reason the daemon exists.
- [audioout instant-completion finding](dev/audioout/FINDING-2026-10-19-instant-completion.md): the October 2026 investigation into chunks completing without playback.
- [MBROLA MTK repeat bug](docs/MBROLA_MTK_REPEAT_BUG.md): the Bluetooth playback repeat observed on Kobo MTK devices and the fixes that did not work.
- [AirPods Pro 3 on Kindle](docs/AIRPODS_PRO3_KINDLE.md): field report for Bluetooth playback on a jailbroken Paperwhite 11.
- [Kobo USB host investigation](docs/kobo-usb-host-investigation-report.md): USB host mode findings on the Libra Colour.
- [USB host module](docs/usb-host-module/README.md): the kernel module notes that accompany that investigation.

## Library integrations and read-along

- [Audiobookshelf integration](docs/AUDIOBOOKSHELF.md): browsing, downloading and progress sync against an ABS server.
- [BookOrbit integration](docs/BOOKORBIT.md): the same pattern for a BookOrbit server and its Media Overlay books.
- [Alignment concept report](docs/ALIGNMENT_CONCEPT_REPORT.md): the audio-to-text alignment attempts and why they were abandoned.
- [EPUB Media Overlay navigation debug](docs/EPUB_MEDIA_OVERLAY_NAVIGATION_DEBUG.md): the July 2026 navigation investigation.

## Project records

- [Development report](docs/REPORT.md): the March 2026 TTS benchmarking and highlight-selection work.
- [Tests](tests/README.md): how to run the Lua and shell test suites.

## Reference

- [Glossary](glossary.md): definitions of the recurring TTS, audio and licensing terms.
