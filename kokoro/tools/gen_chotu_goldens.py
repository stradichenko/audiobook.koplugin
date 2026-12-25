#!/usr/bin/env python3
"""Dump Chotu-TTS v0.3 stage goldens for the C port.

The model is a streaming graph: one call consumes a window of phonemes and a
set of recurrent states, and returns an audio chunk plus the advanced states.
This tool runs the shipped ONNX the same way the reference backend does, but
with the intermediate tensors promoted to graph outputs, and writes them next
to the call's inputs and states. The C port is gated stage by stage against
these dumps, the same way kokoro/tools/gen_goldens.py gates the Kokoro port.

It also profiles one call and reports how the wall time splits between the
predictor (phoneme encoder plus 80 Hz decoder) and the vocoder, which is what
decides where the on-device optimization effort goes.

Usage (needs onnx, onnxruntime, numpy and the chotu-tts package):

    python gen_chotu_goldens.py --out /tmp/chotu-goldens
    python gen_chotu_goldens.py --out /tmp/chotu-goldens \\
        --model chotu_tts_v0_3_fp32.onnx --text "The little button broke."

The model and the voice vectors are the HF release; download them once:

    huggingface-cli download KingNish/Chotu-TTS-v0.3 \\
        chotu_tts_v0_3_fp32.onnx vocab.json voices/af_heart.bin \\
        --local-dir /tmp/chotu-model
"""

from __future__ import annotations

import argparse
import json
import statistics
import time
from pathlib import Path

import numpy as np
import onnx
import onnxruntime as ort

from chotu_tts.cli.textnorm import text_to_phoneme_ids
from chotu_tts.cli.voices import load_voice

# Boundary tensors, in graph order. Names come from the torch export and are
# stable for the released file. Each entry is a stage the C port reproduces.
STAGES = [
    ("emb", None),          # phoneme embedding, resolved below
    ("dur", None),
    ("enc", None),          # encoder output feeding dur_head, resolved below
    ("dec_in", None),
    ("pred", "/out_head/Add_output_0"),   # [T, 88] frame features
    ("voc_in", "/Concat_99"),             # [1, 88, T] vocoder input
    ("head2", "/head2/Add_output_0"),     # [1, T, 771] source/filter params
    ("audio", "audio_chunk"),
]


def _find(graph: onnx.GraphProto, op: str, contains: str, which: str) -> str:
    for n in graph.node:
        if n.op_type == op and contains in n.name:
            return n.output[0] if which == "out" else n.input[0]
    raise SystemExit(f"no {op} node named like {contains!r} in the graph")


def _add_consumer(graph: onnx.GraphProto, tensor: str) -> str:
    for n in graph.node:
        if n.op_type == "Add" and tensor in n.input:
            return n.output[0]
    raise SystemExit(f"no Add consumes {tensor!r}")


def build_probe(model_path: Path, out_path: Path) -> dict[str, str]:
    m = onnx.load(str(model_path))
    g = m.graph
    resolved: dict[str, str] = {
        "emb": _find(g, "Gather", "emb", "out"),
        "enc": _find(g, "MatMul", "dur_head", "in"),
        "dur": _find(g, "MatMul", "dur_head", "out"),
        # dec_in is the projection plus the speaker term; the second Add is
        # the one that actually feeds the decoder block.
        "dec_in": _add_consumer(g, _find(g, "Add", "dec_in", "out")),
    }
    for stage, name in STAGES:
        if name:
            resolved[stage] = name
    existing = {o.name for o in g.output}
    for stage in STAGES:
        name = resolved[stage[0]]
        if name not in existing:
            g.output.append(onnx.helper.make_tensor_value_info(name, onnx.TensorProto.FLOAT, None))
    onnx.save(m, str(out_path))
    return resolved


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", default=None, help="fp32 ONNX (default: the package's cached file)")
    ap.add_argument("--vocab", default=None)
    ap.add_argument("--voice", default="af_heart")
    ap.add_argument("--voice-file", default=None)
    ap.add_argument("--out", required=True)
    ap.add_argument("--text", action="append", default=None)
    ap.add_argument("--chunk-size", type=int, default=2)
    ap.add_argument("--lookahead", type=int, default=2)
    ap.add_argument("--chunk-growth", type=int, default=8)
    args = ap.parse_args()

    texts = args.text or [
        "The little button broke.",
        "He walked home in the rain, thinking about the letter she never sent.",
        "It was a bright cold day in April, and the clocks were striking thirteen.",
    ]

    from chotu_tts import get_onnx_model_path, get_vocab_path, get_voice_path

    model_path = Path(args.model or get_onnx_model_path("int8_all"))
    vocab_path = Path(args.vocab or get_vocab_path())
    voice_path = Path(args.voice_file or get_voice_path(args.voice))
    if not model_path.exists():
        raise SystemExit(f"model not found: {model_path}")

    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    probe_path = out / "probe.onnx"
    resolved = build_probe(model_path, probe_path)

    sess = ort.InferenceSession(str(probe_path), providers=["CPUExecutionProvider"])
    inputs = list(sess.get_inputs())
    fixed = {"phoneme_chunk", "voice_vec", "commit_len"}
    state_names = [i.name for i in inputs if i.name not in fixed]
    out_names = [o.name for o in sess.get_outputs()]
    audio_name = "audio_chunk"
    boundary_index = 0
    for idx, node in enumerate(onnx.load(str(probe_path)).graph.node):
        if resolved["voc_in"] in node.output:
            boundary_index = idx
            break

    voice_vec = load_voice(str(voice_path), dim=224).reshape(1, -1)
    manifest = {"model": str(model_path), "voices": {"name": args.voice, "path": str(voice_path)},
                "stages": resolved, "chunk_size": args.chunk_size,
                "lookahead": args.lookahead, "chunk_growth": args.chunk_growth,
                "sentences": []}

    for si, text in enumerate(texts):
        ids = text_to_phoneme_ids(text, vocab_path, args.voice)
        states = {}
        for inp in inputs:
            if inp.name in fixed:
                continue
            shape = [d if isinstance(d, int) else 1 for d in inp.shape]
            dtype = np.int64 if "int64" in inp.type else np.float32
            states[inp.name] = np.zeros(shape, dtype=dtype)
        np.save(out / f"s{si}_ids.npy", np.asarray(ids, dtype=np.int32))

        pos = 0
        chunk = args.chunk_size
        call = 0
        entry = {"text": text, "ids": ids, "calls": []}
        while pos < len(ids):
            commit = min(chunk, len(ids) - pos)
            window = ids[pos:min(len(ids), pos + commit + args.lookahead)]
            feeds = {
                "phoneme_chunk": np.array([window], dtype=np.int64),
                "voice_vec": voice_vec,
                "commit_len": np.array([commit], dtype=np.int64),
                **states,
            }
            res = sess.run(None, feeds)
            by_name = dict(zip(out_names, res))
            np.save(out / f"s{si}_c{call}_chunk.npy", feeds["phoneme_chunk"])
            np.save(out / f"s{si}_c{call}_commit.npy", feeds["commit_len"])
            for stage, _ in STAGES:
                np.save(out / f"s{si}_c{call}_{stage}.npy", by_name[resolved[stage]])
            audio = np.asarray(by_name[audio_name]).reshape(-1)
            entry["calls"].append({
                "commit": commit,
                "window": window,
                "audio_samples": int(audio.size),
                "stage_shapes": {s: list(np.shape(by_name[resolved[s]])) for s, _ in STAGES},
            })
            new_states = dict(zip(out_names[1:], res[1:]))
            states = {k: new_states.get(f"new_{k}", v) for k, v in states.items()}
            pos += commit
            chunk += args.chunk_growth
            call += 1
        entry["audio_seconds"] = round(sum(c["audio_samples"] for c in entry["calls"]) / 24000, 3)
        manifest["sentences"].append(entry)

    # Stage split: time the full graph against a copy that stops at the
    # vocoder input. ORT prunes every node unreachable from the outputs, so
    # the second session runs the predictor alone.
    pred_path = out / "predictor_only.onnx"
    m = onnx.load(str(probe_path))
    g = m.graph
    del g.output[:]
    g.output.append(
        onnx.helper.make_tensor_value_info(resolved["voc_in"], onnx.TensorProto.FLOAT, None)
    )
    onnx.save(m, str(pred_path))

    ids = text_to_phoneme_ids(texts[0], vocab_path, args.voice)
    window = ids[: min(len(ids), args.chunk_size + args.lookahead)]
    base = {
        "phoneme_chunk": np.array([window], dtype=np.int64),
        "voice_vec": voice_vec,
        "commit_len": np.array([args.chunk_size], dtype=np.int64),
    }
    for inp in inputs:
        if inp.name in fixed:
            continue
        shape = [d if isinstance(d, int) else 1 for d in inp.shape]
        dtype = np.int64 if "int64" in inp.type else np.float32
        base[inp.name] = np.zeros(shape, dtype=dtype)

    full_sess = ort.InferenceSession(str(probe_path), providers=["CPUExecutionProvider"])
    pred_sess = ort.InferenceSession(str(pred_path), providers=["CPUExecutionProvider"])
    full_ms, pred_ms = [], []
    for _ in range(20):
        t = time.perf_counter(); full_sess.run(None, base); full_ms.append((time.perf_counter() - t) * 1e3)
        t = time.perf_counter(); pred_sess.run(None, base); pred_ms.append((time.perf_counter() - t) * 1e3)
    full_med, pred_med = statistics.median(full_ms), statistics.median(pred_ms)
    manifest["profile"] = {
        "call_ms": {"full": round(full_med, 3), "predictor": round(pred_med, 3),
                    "vocoder_derived": round(full_med - pred_med, 3)},
        "share": {"predictor": round(pred_med / full_med, 3),
                  "vocoder": round((full_med - pred_med) / full_med, 3)},
        "audio_seconds_per_call": round(manifest["sentences"][0]["calls"][0]["audio_samples"] / 24000, 4),
    }

    (out / "manifest.json").write_text(json.dumps(manifest, indent=2))
    print(json.dumps({"out": str(out), "sentences": len(texts),
                      "profile": manifest["profile"], "stages": resolved}, indent=2))


if __name__ == "__main__":
    main()
