# Chotu-TTS v0.3 ARM feasibility probe

Answers one question before any port work: can a 792K-parameter streaming TTS
run fast enough on an ARMv7 e-reader to replace espeak-ng on the slow tier?

The reference model is ONNX with dynamic INT8 matmuls, and there is no
onnxruntime build for armv7hf, so the probe reproduces the model's arithmetic
at the released shapes and times it with the kernel style the port will ship
(per-output-channel int8 weights, dynamically quantised activations).

## What it measures

| group | shape | rate |
|---|---|---|
| encoder | dim 96, window 60, 4 loops, ffn 192 | ~13 phonemes/s |
| decoder | dim 160, window 122, 4 loops, ffn 320 | 80 frames/s |
| head | 160 -> 88 | 80 frames/s |
| vocoder | ConvNeXt 120/240, 4 blocks, FFT 512 | 80 frames/s |

The model's own cost split (from `kokoro/tools/gen_chotu_goldens.py` on host)
is 97 percent predictor and 3 percent vocoder, so the decoder block is the
number that decides.

## Build

Host (for a sanity run and to compare kernel variants):

    cc -O2 -std=c99 -o probe chotu_arm_probe.c -lm

Device (static musl, armv7, NEON; the builder does the compile):

    nix-build cross-build-chotu-probe.nix --no-out-link

## Run

    ./chotu-probe <audio-seconds> <frames-per-chunk> <phonemes-per-second>

Defaults are 10 s, 8 frames, 13 phonemes/s. Sweep frames-per-chunk over 1, 4,
8 and 16: the decoder's attention cost per frame grows with the chunk, while
the per-call overhead shrinks.

## Reading the result

The printed RTF is wall seconds per audio second, single-threaded, with a
pessimistic kernel: plain C loops, no assembly, no per-layer tuning. The real
port should land at or below this, so a passing probe number is a safe bound.

The vocoder figure is a lower bound in one direction: the probe runs the
analysis/synthesis pair and the head matmuls but not the harmonic source
synthesis or the overlap-add, which together are roughly the same order as the
FFT work it does include.
