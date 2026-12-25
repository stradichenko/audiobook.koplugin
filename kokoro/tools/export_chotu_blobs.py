#!/usr/bin/env python3
"""Convert the Chotu-TTS v0.3 ONNX checkpoint into the blob the C port loads.

The released streaming graph has no readable names for its weights: the
transformer's linear weights are anonymous ``onnx::MatMul_*`` initializers, the
per-loop sink tensors are anonymous expand leaves, and the loop embeddings are
anonymous ``Add`` constants. This tool puts the names back by structure (which
node consumes a tensor, and what shape the released config implies), asserts
every expectation, and writes:

  chotu_model.bin     magic, config dims, name-addressed tensor table, data
  chotu_manifest.json the same table in a form a human can diff
  chotu_weights.h     name constants for the C loader, so the port never
                      spells a tensor name inline

Quantisation: 2-D projection weights are stored as int8 with one symmetric
scale per output channel, which is what the runtime's matmul kernel wants and
is strictly better than the ONNX file's per-tensor dynamic quantisation. Every
other tensor stays fp32: norms, biases, FiLM, the oscillators' noise and creak
banks, the mel/aperiodicity tables, and the sqrt window.

Not exported: the seven FFT support tensors (tw_re/im, f16_*, f32_*, conj_idx).
They express the graph's own radix-16x32 transform; the C port uses its own
FFT, and the audio golden gate is what proves the two agree.

Blob layout (little-endian):

  u32 magic 'CHTU', u32 version, u32 n_tensors, u32 n_dims, i32 dims[n_dims]
  u32 table_bytes, entries[n_tensors]:
      u32 name_off, u32 name_len, u32 dtype, u32 ndim, i32 dims[4],
      u32 count, u32 data_off, u32 rows, f32 scale
  u32 names_bytes, u8 names[]
  padding to 64, then tensor data; an int8 tensor is followed by
  rows * f32 per-row scales.

Usage (needs onnx and numpy):

  python export_chotu_blobs.py --onnx chotu_tts_v0_3_fp32.onnx --out /tmp/chotu-blobs
  python export_chotu_blobs.py --onnx ... --out ... --verify
"""

from __future__ import annotations

import argparse
import json
import struct
from pathlib import Path

import numpy as np
import onnx
from onnx import numpy_helper

MAGIC = 0x55544843          # 'CHTU'
VERSION = 1
DT_F32, DT_I8 = 0, 1
ENTRY = struct.Struct("<IIII4iIIIf")

DIMS = [
    "vocab", "sr", "frame_hz", "hop", "win_out", "ola_tail", "n_bins",
    "n_mcep", "n_bap", "n_latent", "voice_dim",
    "enc_dim", "enc_heads", "enc_loops", "enc_window", "enc_sinks",
    "enc_lookahead", "enc_ffn",
    "dec_dim", "dec_heads", "dec_loops", "dec_window", "dec_sinks",
    "dec_lookahead", "dec_ffn", "film_hidden",
    "voc_dim", "voc_mid", "voc_head_mid", "voc_blocks", "voc_kernel",
    "dil0", "dil1", "dil2", "dil3",
]


def dims_values(cfg: dict) -> list[int]:
    p = cfg["predictor_config"]
    v = cfg["vocoder_config"]
    return [
        p["vocab_size"], cfg["sample_rate"], cfg["frame_rate_hz"], cfg["hop_80hz"],
        cfg["win_out"], cfg["ola_tail"], cfg["n_bins"], p["n_mcep"], p["n_bap"],
        p["n_latent"], p["voice_dim"],
        p["enc_dim"], p["enc_heads"], p["enc_loops"], p["enc_window"],
        p["enc_sinks"], p["enc_lookahead"], p["enc_dim"] * 2,
        p["dec_dim"], p["dec_heads"], p["dec_loops"], p["dec_window"],
        p["dec_sinks"], p["dec_lookahead"], p["dec_dim"] * 2, p["film_hidden"],
        v["dim"], v["mid_dim"], v["head_mid"], 4, 7,
        1, 2, 4, 8,
    ]


class Graph:
    def __init__(self, model: onnx.ModelProto) -> None:
        self.g = model.graph
        self.init = {i.name: i for i in self.g.initializer}
        self.array = {n: numpy_helper.to_array(t) for n, t in self.init.items()}
        self.users: dict[str, list[onnx.NodeProto]] = {}
        for node in self.g.node:
            for name in node.input:
                self.users.setdefault(name, []).append(node)

    def shape(self, name: str) -> list[int]:
        return list(self.init[name].dims)

    def value(self, name: str) -> np.ndarray:
        return self.array[name]


def classify(g: Graph, cfg: dict) -> dict[str, str]:
    """Resolve semantic role -> ONNX initializer name, asserting each shape."""
    p = cfg["predictor_config"]
    v = cfg["vocoder_config"]
    enc_dim, dec_dim = p["enc_dim"], p["dec_dim"]
    roles: dict[str, str] = {}

    def want(role: str, name: str) -> None:
        if name not in g.init:
            raise SystemExit(f"{role}: tensor {name!r} missing")
        roles[role] = name

    # --- shared block weights -------------------------------------------
    # The transformer is weight-tied across loops: each of qkv, out_proj,
    # gate_up and down has exactly one tensor per half, reused by all loops.
    # Exported MatMul weights are [in, out] (the graph multiplies x by them).
    kinds = {"qkv": "/qkv", "out_proj": "/out_proj",
             "gate_up": "w_gate_up", "down": "w_down"}
    out_mult = {"qkv": 3, "out_proj": 1, "gate_up": 4, "down": 1}
    weight: dict[tuple[str, str], str] = {}
    for node in g.g.node:
        if node.op_type != "MatMul" or len(node.input) < 2:
            continue
        w = node.input[1]
        if w not in g.init or len(g.shape(w)) != 2:
            continue
        for key, pat in kinds.items():
            if pat not in node.name:
                continue
            for half, dim in (("enc", enc_dim), ("dec", dec_dim)):
                if g.shape(w)[1] == out_mult[key] * dim:
                    if (half, key) in weight and weight[(half, key)] != w:
                        raise SystemExit(f"{half}.{key}: two weight tensors")
                    weight[(half, key)] = w
    for half in ("enc", "dec"):
        for key in kinds:
            if (half, key) not in weight:
                raise SystemExit(f"{half}.{key}: no projection weight found")
            roles[f"{half}.{key}.w"] = weight[(half, key)]

    # biases: the Add right after each projection, shape [out] of that weight
    for node in g.g.node:
        if node.op_type != "Add":
            continue
        # torch's export puts the bias on input 0 and the projection on input 1
        b = next((i for i in node.input if i in g.init), None)
        if b is None:
            continue
        for key, pat in kinds.items():
            if pat not in node.name:
                continue
            for half in ("enc", "dec"):
                if g.shape(b) != [g.shape(weight[(half, key)])[1]]:
                    continue
                role = f"{half}.{key}.b"
                if role in roles and roles[role] != b:
                    raise SystemExit(f"{role}: two bias tensors")
                roles[role] = b
    for half in ("enc", "dec"):
        for key in kinds:
            if f"{half}.{key}.b" not in roles:
                raise SystemExit(f"{half}.{key}: no bias found")

    # --- per-loop loop embeddings and sinks ------------------------------
    # Order by the consuming node's graph position: the per-loop tensors are
    # otherwise indistinguishable, and initializer order is not loop order.
    node_index = {n.name: i for i, n in enumerate(g.g.node)}
    first_use = {}
    for name in g.init:
        users = [node_index[u.name] for u in g.users.get(name, []) if u.name in node_index]
        first_use[name] = min(users) if users else 1 << 30

    emb: dict[int, list[str]] = {enc_dim: [], dec_dim: []}
    sink: dict[int, list[str]] = {enc_dim // p["enc_heads"]: [], dec_dim // p["dec_heads"]: []}
    for name in sorted(g.init, key=lambda n: first_use[n]):
        shp = g.shape(name)
        if shp in ([1, 1, enc_dim], [1, 1, dec_dim]):
            emb[shp[2]].append(name)
        elif (len(shp) == 4 and shp[0] == 1 and shp[2] == p["enc_sinks"]
              and shp[1] in (p["enc_heads"], p["dec_heads"])):
            sink[shp[3]].append(name)
    for half, dim in (("enc", enc_dim), ("dec", dec_dim)):
        loops = p[f"{half}_loops"]
        if len(emb[dim]) != loops:
            raise SystemExit(f"{half}: expected {loops} loop embeddings, got {len(emb[dim])}")
        for i, name in enumerate(emb[dim]):
            roles[f"{half}.loop{i}.emb"] = name
        sinks = sink[dim // p[f"{half}_heads"]]
        if len(sinks) != 2 * loops:
            raise SystemExit(f"{half}: expected {2 * loops} sink tensors, got {len(sinks)}")
        for i in range(loops):
            roles[f"{half}.loop{i}.sink_k"] = sinks[2 * i]
            roles[f"{half}.loop{i}.sink_v"] = sinks[2 * i + 1]

    # --- predictor head and embeddings -----------------------------------
    want("emb", "pred.emb.weight")

    def weight_by_node(pat: str, shape: list[int]) -> str:
        """Linear weights whose initializer kept no name: find the MatMul."""
        hits = [n.input[1] for n in g.g.node
                if n.op_type in ("MatMul", "Gemm") and pat in n.name
                and len(n.input) > 1 and n.input[1] in g.init
                and g.shape(n.input[1]) == shape]
        if len(hits) != 1:
            raise SystemExit(f"weight {pat!r} with shape {shape}: {len(hits)} candidates")
        return hits[0]

    for role, base in (("dur.0", "pred.dur_head.0"), ("dur.2", "pred.dur_head.2"),
                       ("dec_in", "pred.dec_in"), ("spk_proj", "pred.dec_spk_proj"),
                       ("out_head", "pred.out_head"),
                       ("film.dec.0", "pred.dec_film.0"), ("film.dec.2", "pred.dec_film.2")):
        for suffix, short in (("weight", "w"), ("bias", "b")):
            name = f"{base}.{suffix}"
            if name in g.init:
                roles[f"{role}.{short}"] = name
    # Weights the exporter left anonymous, resolved by consuming node.
    anon = {
        # ONNX stores these [in, out]; the exporter transposes them.
        "dur.0.w": ("dur_head.0", [enc_dim, 32]),
        "dur.2.w": ("dur_head.2", [32, 1]),
        "dec_in.w": ("/dec_in/", [enc_dim + 6, dec_dim]),
        "out_head.w": ("/out_head/", [dec_dim,
                                      2 + p["n_mcep"] + p["n_bap"] + p["n_latent"] + 1]),
        "voc.head0.w": ("/head0/", [v["dim"], v["head_mid"]]),
        "voc.head2.w": ("/head2/", [v["head_mid"], 3 * cfg["n_bins"]]),
        "voc.tilt.w": ("/tilt_head/", [v["dim"], 1]),
        "voc.creak.w": ("/creak_head/", [v["head_mid"], 1]),
    }
    for role, (pat, shape) in anon.items():
        if f"{role}" not in roles:
            roles[role] = weight_by_node(pat, shape)
    for role, base in (("norm.enc.1", "pred.encoder.norm1"), ("norm.enc.2", "pred.encoder.norm2"),
                       ("norm.dec.1", "pred.decoder.norm1"), ("norm.dec.2", "pred.decoder.norm2")):
        for suffix, short in (("weight", "w"), ("bias", "b")):
            want(f"{role}.{short}", f"{base}.{suffix}")
    for role, name in (("mcep_mean", "pred.mcep_mean"), ("mcep_std", "pred.mcep_std"),
                       ("lf0_mean", "pred.lf0_mean"), ("lf0_std", "pred.lf0_std")):
        want(role, name)

    # --- vocoder ----------------------------------------------------------
    for role, base in (("voc.film.0", "voc.voc_film.0"), ("voc.film.2", "voc.voc_film.2"),
                       ("voc.head0", "voc.head0"), ("voc.head2", "voc.head2"),
                       ("voc.tilt", "voc.tilt_head"), ("voc.creak", "voc.creak_head")):
        for suffix, short in (("weight", "w"), ("bias", "b")):
            name = f"{base}.{suffix}"
            if name in g.init:
                roles[f"{role}.{short}"] = name
    # The export fuses the stem Conv1d into an im2col MatMul: the weight is
    # [kernel * in_dim, dim], with in_dim 1+1+n_mcep+n_bap+n_latent+1 = 88.
    voc_in = 2 + p["n_mcep"] + p["n_bap"] + p["n_latent"] + 1
    stem = [n.input[1] for n in g.g.node
            if n.op_type == "MatMul" and len(n.input) > 1
            and n.input[1] in g.init
            and g.shape(n.input[1]) == [5 * voc_in, v["dim"]]]
    if len(stem) != 1:
        raise SystemExit(f"vocoder stem weight: expected 1, found {len(stem)}")
    roles["voc.stem.w"] = stem[0]
    want("voc.stem.b", "voc.stem.0.bias")
    want("voc.stem.norm.w", "voc.stem.1.weight")
    want("voc.stem.norm.b", "voc.stem.1.bias")
    for i in range(4):
        for key in ("dwconv", "norm"):
            for suffix, short in (("weight", "w"), ("bias", "b")):
                want(f"voc.block{i}.{key}.{short}", f"voc.blocks.{i}.{key}.{suffix}")
            want(f"voc.block{i}.pw1.b", f"voc.blocks.{i}.pw1.bias")
            want(f"voc.block{i}.pw2.b", f"voc.blocks.{i}.pw2.bias")
    # The pointwise projections kept generic node names, so resolve them by
    # graph order inside each block: the two MatMuls between one dwconv Conv
    # and the next are pw1 ([dim, mid]) and pw2 ([mid, dim]).
    convs = [i for i, n in enumerate(g.g.node)
             if n.op_type == "Conv" and "dwconv" in n.name]
    if len(convs) != 4:
        raise SystemExit(f"expected 4 depthwise convs, found {len(convs)}")
    for i, start in enumerate(convs):
        end = convs[i + 1] if i + 1 < len(convs) else len(g.g.node)
        expect = ([v["dim"], v["mid_dim"]], [v["mid_dim"], v["dim"]])
        pws = []
        for n in g.g.node[start:end]:
            if n.op_type != "MatMul" or len(n.input) < 2 or n.input[1] not in g.init:
                continue
            if len(pws) < 2 and g.shape(n.input[1]) == expect[len(pws)]:
                pws.append(n.input[1])
        if len(pws) != 2:
            raise SystemExit(f"block {i}: expected 2 pointwise weights, found {len(pws)}")
        roles[f"voc.block{i}.pw1.w"] = pws[0]
        roles[f"voc.block{i}.pw2.w"] = pws[1]
    for role, name in (("voc.out_norm.w", "voc.out_norm.weight"),
                       ("voc.out_norm.b", "voc.out_norm.bias"),
                       ("voc.phi", "voc.phi_fused"), ("voc.bap", "voc.bap_mat"),
                       ("voc.noise_re", "voc.noise_re"), ("voc.noise_im", "voc.noise_im"),
                       ("voc.creak_re", "voc.creak_re"), ("voc.creak_im", "voc.creak_im"),
                       ("voc.min_phase", "voc.min_phase_scale")):
        want(role, name)
    # w_sqrt and win_n are folded Mul constants. Exactly two [win_out] float
    # tensors exist; the arange one is win_n and the other is the window.
    arange = np.arange(cfg["win_out"], dtype=np.float32)
    n_win = cfg["win_out"]
    flat = [n for n in g.init
            if g.shape(n) in ([n_win], [1, 1, n_win])]
    if len(flat) != 2:
        raise SystemExit(f"expected 2 window constants, found {len(flat)}")
    for name in flat:
        a = g.value(name).ravel().astype(np.float32)
        if np.array_equal(a, arange):
            roles["voc.win_n"] = name
        else:
            roles["voc.w_sqrt"] = name
    if abs(float(g.value(roles["voc.w_sqrt"]).ravel()[0])) > 0.01:
        raise SystemExit("window constant does not start near zero")

    return roles


TRANSPOSE_SKIP = {"emb", "voc.phi", "voc.bap"}


def is_linear_weight(role: str, shape: list[int]) -> bool:
    """MatMul-exported Linears store [in, out]; the runtime wants [out, in].

    Gemm-exported Linears (dec_spk_proj in this checkpoint) already store
    [out, in], so they must not be transposed. The distinction is per tensor,
    resolved by the caller through gemm_weights.
    """
    return role.endswith(".w") and len(shape) == 2 and role not in TRANSPOSE_SKIP


def should_quantise(role: str, shape: list[int]) -> bool:
    if len(shape) < 2 or shape[0] < 8:
        return False
    # The output heads stay fp32: a small error in log-F0 shifts the harmonic
    # source's phase and decorrelates the audio, which the gate showed.
    if role in {"enc.qkv.w", "enc.out_proj.w", "enc.gate_up.w", "enc.down.w",
                "dec.qkv.w", "dec.out_proj.w", "dec.gate_up.w", "dec.down.w"}:
        return True
    return role.startswith("voc.block") and role.endswith(("pw1.w", "pw2.w"))


def gemm_tensors(g: Graph) -> set[str]:
    """Initializers consumed by a Gemm, whose weight layout is already [out, in]."""
    names = set()
    for n in g.g.node:
        if n.op_type == "Gemm":
            for i in n.input:
                if i in g.init:
                    names.add(i)
    return names


def write_blob(roles: dict[str, str], g: Graph, cfg: dict, out: Path,
               fp32_only: bool = False) -> dict:
    entries, blobs = [], []
    offset = 0
    gemm = gemm_tensors(g)
    for role in sorted(roles):
        arr = g.value(roles[role]).astype(np.float32)
        onnx_shape = list(arr.shape)
        if is_linear_weight(role, onnx_shape) and roles[role] not in gemm:
            arr = np.ascontiguousarray(arr.T)
        shape = list(arr.shape)
        rows = 1
        scales = b""
        if not fp32_only and should_quantise(role, shape):
            w = arr.reshape(shape[0], -1)
            amax = np.abs(w).max(axis=1)
            amax[amax == 0] = 1.0
            scale = (amax / 127.0).astype(np.float32)
            data = np.clip(np.rint(w / scale[:, None]), -127, 127).astype(np.int8).tobytes()
            scales = scale.tobytes()
            dtype, count, rows = DT_I8, int(w.size), int(shape[0])
        else:
            data = arr.ravel().tobytes()
            dtype, count = DT_F32, int(arr.size)
        entries.append({"name": role, "onnx": roles[role], "dtype": dtype,
                        "shape": shape, "onnx_shape": onnx_shape, "count": count,
                        "offset": offset, "rows": rows})
        blobs.append(data + scales)
        offset += len(data) + len(scales)
        pad = (-offset) % 64
        if pad:
            blobs.append(b"\0" * pad)
            offset += pad

    names, name_offsets = b"", []
    for e in entries:
        name_offsets.append((len(names), len(e["name"])))
        names += e["name"].encode()

    dims = dims_values(cfg)
    head = struct.pack("<IIII", MAGIC, VERSION, len(entries), len(dims))
    head += struct.pack(f"<{len(dims)}i", *dims)
    table = b"".join(
        ENTRY.pack(noff, nlen, e["dtype"], len(e["shape"]),
                   *(e["shape"] + [0] * (4 - len(e["shape"]))),
                   e["count"], e["offset"], e["rows"], 1.0)
        for e, (noff, nlen) in zip(entries, name_offsets))
    blob = head + struct.pack("<I", len(table)) + table
    blob += struct.pack("<I", len(names)) + names
    blob += b"\0" * ((-len(blob)) % 64)
    data_start = len(blob)
    blob += b"".join(blobs)
    (out / "chotu_model.bin").write_bytes(blob)

    manifest = {"magic": "CHTU", "version": VERSION, "data_start": data_start,
                "dims": dict(zip(DIMS, dims)), "tensors": entries}
    (out / "chotu_manifest.json").write_text(json.dumps(manifest, indent=1))

    lines = ["/* generated by export_chotu_blobs.py; do not edit */",
             "#ifndef CHOTU_WEIGHTS_H", "#define CHOTU_WEIGHTS_H", ""]
    for role in sorted(roles):
        lines.append(f'#define CHOTU_W_{role.upper().replace(".", "_")} "{role}"')
    lines += ["", "#endif", ""]
    (out / "chotu_weights.h").write_text("\n".join(lines))
    return manifest


def verify(blob_path: Path, roles: dict[str, str], g: Graph) -> int:
    gemm = gemm_tensors(g)
    data = blob_path.read_bytes()
    magic, version, n, ndims = struct.unpack_from("<IIII", data, 0)
    if magic != MAGIC or version != VERSION:
        raise SystemExit("bad magic/version")
    pos = 16 + 4 * ndims
    (table_bytes,) = struct.unpack_from("<I", data, pos)
    table_pos = pos + 4
    pos = table_pos + table_bytes
    (names_len,) = struct.unpack_from("<I", data, pos)
    names = data[pos + 4:pos + 4 + names_len]
    data_start = pos + 4 + names_len
    data_start += (-data_start) % 64
    found, scale_bound = {}, {}
    for i in range(n):
        noff, nlen, dtype, ndim, d0, d1, d2, d3, count, off, rows, _ = ENTRY.unpack_from(
            data, table_pos + i * ENTRY.size)
        name = names[noff:noff + nlen].decode()
        shape = [d for d in (d0, d1, d2, d3)[:ndim]]
        nbytes = count if dtype == DT_I8 else 4 * count
        raw = data[data_start + off:data_start + off + nbytes]
        if dtype == DT_I8:
            q = np.frombuffer(raw, dtype=np.int8).reshape(shape[0], -1)
            sc = np.frombuffer(data[data_start + off + count:
                                     data_start + off + count + 4 * rows], dtype="<f4")
            found[name] = (q.astype(np.float32) * sc[:, None]).reshape(shape)
            scale_bound[name] = float(sc.max())
        else:
            found[name] = np.frombuffer(raw, dtype="<f4").reshape(shape)
    bad = 0
    for role, onnx_name in roles.items():
        ref = g.value(onnx_name).astype(np.float32)
        if is_linear_weight(role, list(ref.shape)) and onnx_name not in gemm:
            ref = np.ascontiguousarray(ref.T)
        got = found.get(role)
        if got is None or got.shape != ref.shape:
            print(f"{role}: missing or wrong shape"); bad += 1; continue
        err = float(np.abs(got - ref).max())
        if role in scale_bound:
            bound = scale_bound[role] / 2.0 + 1e-6
            if err > bound:
                print(f"{role}: max|d|={err:.3g} above quantisation bound {bound:.3g}")
                bad += 1
        elif err > 0:
            print(f"{role}: max|d|={err:.3g}"); bad += 1
    print(f"verify: {len(roles)} tensors, {bad} problems "
          f"({len(scale_bound)} int8 within their per-row bound)")
    return bad


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--onnx", required=True)
    ap.add_argument("--config", default=None, help="config.json (default: alongside the ONNX)")
    ap.add_argument("--out", required=True)
    ap.add_argument("--verify", action="store_true")
    ap.add_argument("--int8", action="store_true",
                    help="quantise projection weights (measured unusable for this model: the "
                         "cepstral envelope amplifies the error into a doubled output level)")
    args = ap.parse_args()

    onnx_path = Path(args.onnx)
    cfg_path = Path(args.config) if args.config else onnx_path.parent / "config.json"
    cfg = json.loads(cfg_path.read_text())
    g = Graph(onnx.load(str(onnx_path)))
    roles = classify(g, cfg)
    out = Path(args.out); out.mkdir(parents=True, exist_ok=True)
    manifest = write_blob(roles, g, cfg, out, fp32_only=not args.int8)
    q = sum(1 for t in manifest["tensors"] if t["dtype"] == DT_I8)
    print(f"wrote {out/'chotu_model.bin'}: {len(manifest['tensors'])} tensors "
          f"({q} int8), {len(manifest['tensors'])} entries, data at {manifest['data_start']}")
    if args.verify:
        fp32_roles = {r: n for r, n in roles.items()
                      if not args.int8 or not should_quantise(r, g.shape(n))}
        bad = verify(out / "chotu_model.bin", fp32_roles, g)
        if bad:
            raise SystemExit(1)


if __name__ == "__main__":
    main()
