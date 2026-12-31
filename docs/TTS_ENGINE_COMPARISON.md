# TTS engine comparison

Every speech engine this plugin can drive, measured and described on one
footprint. Written 2026-12-25.

The point of the document is to answer, for any given device: which engine
should this reader get, and what does it cost. Where a number was measured
for this document it says so; where it comes from another source that is
named.

## Method

**Device.** Kobo Libra Colour (internal codename Monza, MediaTek MT8110
board, single core, 965 MB RAM). This is the device the plugin's benchmark
notes call "Libra Colour (Monza)".

**Corpus.** The same 12 English sentences the sanoTTS benchmarks use
(`dev/snt-bench.sh`), 89 words, about 45 to 50 seconds of audio depending on
the engine's speaking rate. Held identical across engines so the times are
comparable to each other even though the audio lengths differ.

**Measurement.** Wall clock around a full corpus pass, divided by the audio
produced. Engines that take a sentence per process (`espeak-ng`, `piper`)
include one model load per sentence, which is how the plugin actually invokes
them. Servers (`sanoTTS`, `Chotu-TTS`) are measured as one long-lived process
serving all 12 sentences, which is also how the plugin invokes them.

**Interference.** The stock MTK `btservice` daemon spins about 90% of the core
once Bluetooth has been used. It was sent `SIGSTOP` for every run here and
resumed afterwards, per `dev/snt-bench-RESULTS.md`. Without that, every number
on this device is roughly 2x worse.

**RTF** is wall seconds per second of audio. Lower is better; below 1.0 means
faster than realtime.

## The table

| engine | voice | device RTF | host RTF | audio rate | disk | peak RAM | voices | offline |
|---|---|---:|---:|---:|---:|---:|---:|:--:|
| espeak-ng | en-us | **0.015** | 0.059 | 22.05 kHz | 86 MB | ~5 MB | many | yes |
| espeak-ng + MBROLA | e.g. en1 | not measured | not measured | 16 kHz | included above | ~5 MB | many | yes |
| Piper | en_US-danny-low | **2.92** | 1.54 | 16 kHz | 131 MB | ~100 MB | 1 per model | yes |
| sanoTTS int8 | kristin | **0.063** | 0.014 | 22.05 kHz | 5.5 MB | 1.4 MB | 1 | yes |
| sanoTTS pq8 | amy | 3.31 * | 0.32 | 22.05 kHz | +1.5 MB | ~8 MB | 1 | yes |
| sanoTTS f32 | fr-siwis (French) | not measured | 0.49 | 22.05 kHz | +6.3 MB | ~8 MB | 1 | yes |
| sanoTTS nano | heart-nano | not measured | 0.008 | 24 kHz | not bundled | ~5 MB | 1 | yes |
| sanoTTS-jp | Japanese, BYO weights | not measured | not measured | 22.05 kHz | 14 MB + downloads | ~10 MB | 1 | yes |
| **Chotu-TTS v0.3** | af_heart (8 shipped) | **0.34** | **0.164** | 24 kHz | **6.8 MB** | **10.9 MB** | **8** | yes |
| Android system | user's engine | n/a | n/a | varies | 0 | n/a | varies | no |
| Kindle native (Ivona) | firmware | n/a | n/a | varies | 0 | n/a | 1 per locale | no |
| Pico / Flite / Festival | system | n/a | n/a | varies | 0 | n/a | 1 | yes |

Host RTF uses the same invocation shape as the device column: per-sentence
processes for `espeak-ng` and Piper (which is why Piper reads 1.54 there and
0.14 when one process is fed the whole corpus), one long-lived server for
sanoTTS and Chotu. The sanoTTS host figure is the repo's own measurement on
this machine (`dev/snt-bench-RESULTS.md`); a local rebuild for this document
hit missing port symbols and was not chased further.

* sanoTTS pq8 and f32 on this device are from `dev/snt-bench-RESULTS.md`
(2026-10-22, same device, 5 passes): int8 0.0774, pq8 3.3133. Those include
one model load per pass; the int8 figure measured for this table (0.063 over
one long-lived process) is the steady-state number.

Bold rows are the four engines measured fresh for this document with the
method above.

## What each row means in practice

**espeak-ng, RTF 0.015.** Effectively free: 45 seconds of speech in 0.68 s.
It is the fallback that always works, on every device, including the slowest
Kindle. It sounds robotic and there is no fixing that; it is a floor, not a
choice.

**Piper, RTF 2.92.** Three times slower than realtime on this device. A
reader using Piper must either wait between sentences or accept gaps; the
plugin's own benchmark found the best configuration still leaves gaps around
2.7 seconds. It needs roughly 100 MB of RAM, which is why the plugin refuses
to start it on low-memory devices. On this hardware it is not a candidate.

**sanoTTS int8, RTF 0.063.** Sixteen times faster than realtime, 1.4 MB
resident, 5.5 MB on disk. It is the reason neural speech is usable on this
class of device at all. The cost is voice quality: int8 quantisation leaves
audible damage, and there is one English voice.

**Chotu-TTS, RTF 0.34.** Three times faster than realtime, 10.9 MB resident,
6.8 MB on disk. Slower and heavier than sanoTTS in every way, but fast enough
that playback never waits, and on the reader's ear it is the best-sounding
engine in this table (see below).

**sanoTTS pq8 (amy) and f32 (fr) at RTF 3.3 and higher.** These are the
higher-quality sanoTTS voices and they do not fit this hardware: pq8 is 3.3x
slower than realtime, so it cannot keep up at all. The repo's own notes call
this a product decision rather than a kernel one. They are listed for
completeness.

## Quality

This is the part where numbers mislead, so here is what is and is not known.

**What the reader hears.** The project's owner listened to sanoTTS kristin and
Chotu-TTS on this device and judged Chotu "many times better in sound
quality". That judgement is the one that counts, because every UTMOS-style
figure in circulation is self-reported on a different test set and is not
comparable across papers.

**Objective measurements taken for this document**, on the same two sentences
from each engine:

| measure | Chotu-TTS | sanoTTS int8 | what it means |
|---|---:|---:|---|
| speech-to-silence ratio | 61 to 80 dB | 29 to 30 dB | how quiet the gaps between words are |
| spectral centroid | 1735 to 1858 Hz | 1126 to 2497 Hz | brightness, not quality |
| clipping | none | none | high signal integrity in both |
| sample rate | 24 kHz | 22.05 kHz | Chotu carries more high-frequency detail |

The silence ratio is the one with a plausible perceptual link: sanoTTS's
int8 floor sits only 29 dB below speech, which is audible as a faint
roughness or "hash" under quiet passages. Chotu's vocoder synthesises its own
noise from a learned bank instead of decoding a quantised codec, and its floor
is 30 to 50 dB lower. That is a real difference and it is consistent with the
listening judgement.

**What is not known.** No MOS, CMOS, or UTMOS measurement was taken locally.
A DTW-aligned MFCC distance between the two engines was attempted and produced
118 to 135 dB, which is not a valid MCD figure (honest values are 3 to 8 dB);
that measurement was wrong and is reported here only so nobody repeats it.

**Self-reported figures, for orientation only, not comparable**:
Chotu-TTS 4.35 UTMOS, Paradee-8M 4.41, Piper lessac-medium 4.36, sanoTTS amy
about 4.10 equivalent. Different test sets, different scoring implementations;
treat the ordering as noise.

## Licences

| engine | licence | note |
|---|---|---|
| espeak-ng | GPL-3.0 | bundled as a separate binary |
| MBROLA | non-commercial | voices have their own terms |
| Piper engine | GPL-3.0 | bundled as a separate binary |
| Piper voices | per voice, often MIT or CC | the bundled danny-low is MIT |
| sanoTTS core | MIT | |
| sanoTTS voices | per voice | bundled ones are redistributable |
| sanoTTS-jp | user downloads | weights and dictionary are the user's, with their own terms |
| **Chotu-TTS v0.3** | **Apache-2.0** | model and code, commercial use allowed |

## Which engine for which device

| device class | recommendation | why |
|---|---|---|
| Fast Kobo (Libra Colour, Sage, modern Clara) | **Chotu-TTS**, sanoTTS as the lighter option | Chotu at RTF 0.34 never waits, sounds best, 10.9 MB is affordable |
| Older Kobo (Clara-class single core) | sanoTTS int8 | Piper cannot keep up; Chotu's 0.34 leaves less headroom on a slower core |
| KT6-class Kindle (Piper fails) | sanoTTS int8 first, Chotu where RAM allows | both fit; sanoTTS is the safer default at 1.4 MB |
| Very old Kindle (512 MB, soft-float) | espeak-ng | nothing neural is safe there |
| Android | system engine, or sanoTTS | Chotu is untested on Android |

Chotu-TTS is the quality tier and now ships enabled. It is not forced as the
default backend anywhere: the plugin keeps whatever backend the reader last
selected, and the RTF degrade ladder still drops to espeak-ng if a device
cannot keep up. The cost of choosing it is 5x the CPU and 8x the RAM of
sanoTTS, which is the difference between smooth and stuttering on a slow
device, so on old hardware sanoTTS remains the right pick.

## Reproducing this table

Device RTF, all four bold engines:

```sh
# on the device, with btservice paused
P=$(pidof btservice); kill -STOP $P
sh /tmp/devbench.sh          # chotu + sanotts
sh /tmp/bench_es.sh          # espeak-ng
sh /tmp/bench_pi.sh          # piper
kill -CONT $P
```

The scripts and the corpus live in `/tmp` on the test device after a run;
`dev/chotu-probe/` has the runtime side and `dev/snt-bench.sh` has the sanoTTS
harness this table's corpus comes from.

Host RTF: `kokoro/build/chotu_tts` for Chotu, `piper` 1.4.2 for Piper,
`espeak-ng` 1.52 for espeak, `sanotts/snt_server` for sanoTTS, same corpus,
median of 3 passes.

## Corrections

- 2026-12-25: first version. Earlier claims in conversation that Chotu "wins
  on noise floor, sample rate and voice variety" were accurate but overstated
  their practical weight; this document states what each difference is worth.
