# Chotu-TTS v0.3 port status

Updated 2026-12-24.

## Done

**M0 goldens.** `kokoro/tools/gen_chotu_goldens.py` dumps every stage of three
sentences, call by call, from the released fp32 ONNX: embedding, encoder out,
duration head, decoder input (including the speaker term), raw 88-wide head
output, vocoder input, head2 and audio. Output lives in
`kokoro/goldens/chotu-v03/` (gitignored). The same tool reports the model's
cost split: 97 percent predictor, 3 percent vocoder on host.

**M1 device probe.** `dev/chotu-probe/` reproduces the model's arithmetic and
times it on the test Kobo (MediaTek MT8110): RTF 0.262 single-threaded, 3.8x
realtime, stable for chunk sizes 1 to 32 and phoneme rates 8 to 20. The gate
was "under 0.5"; this passes with margin. See `dev/chotu-probe/RESULTS.md`.

**M2 exporter.** `kokoro/tools/export_chotu_blobs.py` turns the ONNX into
`chotu_model.bin` (name-addressed tensors, config dims, int8 with per-row
scales) plus a manifest and a C header of tensor names. Two export modes:
`--fp32` for gating, default for the shipping build. fp32 round-trips
bit-exact; int8 tensors verify within their per-row quantisation bound.

**M3 predictor.** `kokoro/src/chotu_pred.c` (with `chotu_meta.c` and
`chotu_pred.h`) implements the streaming predictor: embedding, the looped
XSA-SWA encoder and 80 Hz decoder, durations, the expansion with position
features, and the raw head output. State (KV caches, both positions) is
caller-owned, so a sentence can be split across any number of calls.

Gate: `kokoro/build/chotu_pred_gate <model.bin> <goldens> <voice.bin> <sentence> <max_chunk>`.

| build | result |
|---|---|
| fp32, sentences 0/1/2 | PASS: every stage, every call, max abs error 1.7e-5 |
| int8, same | correlation 0.9999 per stage, one call at 0.982 |

Bugs found and fixed while gating (all in the port, not the model): layer norm
applied in place to the residual stream, the value buffer overwritten by the
post-attention projection, Gemm-exported weights transposed when they should
not be, and the output split applied before the gate could see the raw head.

**M4 vocoder.** `kokoro/src/chotu_voc.c` implements the released chain: the
feature stack, the im2col stem with a 3-frame history and a 1-frame lookahead,
four causal ConvNeXt blocks with per-block FiLM, ChannelNorm, the head stack
with the erf GELU, the harmonic source with continuous phase, the mel and
aperiodicity tables, the noise and creak banks, and the 512-point
analysis/synthesis pair with a 212-sample overlap-add tail.

Gate (fp32, sentences 0/1/2, every call): audio correlation 0.99999 and above,
max sample error 4e-3, sample counts exact.

One convention difference worth recording: the released graph's own FFT
inverse negates the imaginary bins for its radix-16x32 tables. With the
runtime's standard radix-2 transform the Hermitian extension must not be
negated; getting this wrong decorrelates the audio completely while keeping
its energy, which is how it was found.

## int8 is rejected

Exported with int8 projection weights, the predictor still correlates 0.9999
and the sample waveform decorrelates (a phase shift from a slightly different
F0, which alone would be harmless). What rules it out is the level: the
cepstral envelope is exp(mcep x phi), so the int8 error in the 48 mel
cepstra, multiplied through the 514-bin basis, doubles the output RMS
(0.088 fp32 against 0.180 int8) and drops the spectral correlation to 0.91.
Encoder-only, decoder-only and vocoder-only quantisation all reproduce it,
because the block weights are tied across loops and the envelope sees every
error. `--int8` remains available for experiments; the default export and the
shipping build are fp32 (3.7 MB against 1.5 MB).

Device cost of the fp32 build: the probe measured the decoder at 2656 ms fp32
against 1906 ms int8 per 10 s of audio, so the projection is RTF ~0.34 rather
than 0.26. Still about 3x realtime and well inside the 0.5 gate.

## Next

**Cleanup before release.** The stage dumps in `chotu_pred.c` and
`chotu_voc.c` are environment-gated debugging aids; they should move behind a
compile-time switch before this ships.

**M5 CLI and G2P.** `kokoro/src/chotu_tts.c` takes text, phonemises through
`sanotts/nano_lex_g2p.c`, maps to the shared vocabulary, streams the predictor
and vocoder in chunks, and writes a 24 kHz WAV. Against the Python reference
at the same chunking: sample correlation 0.999999, max sample error 1.3e-3,
identical duration. Host RTF 0.119 at 8 phonemes per chunk.

**M6 device RTF (done).** Static armv7 musl binary, run on the test Kobo
(MediaTek MT8110) with KOReader and btservice running. Measured with user CPU
time, which equals wall time on this device, so these are clean single-core
numbers, not contention artifacts.

| chunk | RTF | predictor | vocoder |
|---|---:|---:|---:|
| 8 | 0.333 | 2.04 s | 0.62 s |
| 16 | 0.316 | 1.91 s | 0.62 s |
| 32 | 0.317 | 1.91 s | 0.62 s |

Per 8 s of audio. Host equivalent (x86, 1 thread): RTF 0.280.

The first device measurement was RTF 0.52 to 0.57, and the profile split said
the predictor was 79 percent. Rewriting the matmul's loop order was the fix:
the original walked frames on the outside, so it re-read the whole 1 MB of
decoder weights once per frame. One weight row against four frames brings the
weights into registers and the frame block into L1, and took the predictor
from 3.5 s to 1.9 s per 8 s. SIMD alone would not have found that; the
arithmetic was never the limit.

Device output against host output for the same text: identical length, sample
correlation 1.000000, spectral correlation 1.000000, RMS 0.0962 on both.

**M7 plugin (done, pending a listening A/B).**

Server: `kokoro/src/chotu_server.c` speaks the `snt_server` line protocol, so
the queue, FIFO piping and async machinery apply unchanged. Verified on the
test Kobo: two JSON lines produced 5.79 s and 3.86 s of audio, and the device
WAV is sample-identical to the host's (correlation 1.000000, RMS 0.0978 both).

Plugin glue, wired through every branch `SANOTTS` touches: backend enum and
detection in `ttsengine.lua`, command construction and the JSON-line branch in
`piperqueue.lua`, backend entry and voice menu in `menubuilder.lua`, RTF
degrade ladder in `synccontroller.lua`, and a `--with-chotu` packaging block
in `package-for-kobo.sh`.

Verified on the device with KOReader's UI stack stubbed out: detection finds
the server, model and voice; `setBackend` sets the 24 kHz sample rate; the
built command runs and writes a playable WAV; the voice menu lists the shipped
voices and the selection callback fires.

Listening verdict (2026-12-25): the owner compared both on the device and
judged Chotu "many times better" than sanoTTS in sound quality, and asked for
it to ship despite being slower. The bundle default is now on
(`--with-chotu` is the default; `--no-chotu` skips it).

Measured comparison against every other engine:
`docs/TTS_ENGINE_COMPARISON.md`. On the test device Chotu runs at RTF 0.34
with 10.9 MB resident; sanoTTS int8 at 0.063 with 1.4 MB; Piper at 2.92 with
~100 MB; espeak-ng at 0.015.

## Device bug report, 2026-12-25

Two defects found on the device, both fixed.

**Sentences cut mid-word.** `synth_clause` accumulated a whole clause into a
scratch sized for one chunk (5.4 s at chunk 16) and silently `break`-ed at
the cap. Fixed by writing each chunk to the file as the vocoder produces it.
The CLI never had this bug, which is why the earlier CLI tests passed and the
server path failed.

**Read-along highlight running ahead.** The plugin places word highlights from
a `.timing` sidecar when the engine writes one, and falls back to a
character-count estimate otherwise. `chotu_server` wrote none, so every
sentence used the estimate. Fixed by writing the sidecar in `snt_server`'s
exact format, with word spans derived from the predictor's own per-phoneme
frame durations (`chotu_pred_result.dur_frames`), split at the space id.

Verified on the device through the real FIFO pipeline the plugin uses:
13 words, spans from 0 ms to the exact audio end, every span landing on
speech. `piperqueue.lua` parses it and builds 13 real spans, last one ending
at 4000 ms on a 4000 ms WAV.

## Decision points the user set

- If a stage makes end-user results worse, stop and fix, or document and stop.
- int8 versus fp32 is decided by the audio gate, not by the numbers above; a
  call at 0.982 correlation is a warning, not a verdict.
