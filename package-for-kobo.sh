#!/usr/bin/env bash
# Package espeak-ng + Piper TTS + plugin for Kobo deployment
# Everything lives inside audiobook.koplugin/ — just copy to your plugins dir
# Usage: bash package-for-kobo.sh [--with-piper] [--piper-voice VOICE]
# Output: kobo-tts-bundle/audiobook.koplugin/
#
# Options:
#   --with-piper         Also bundle Piper TTS neural engine (~24 MB)
#   --with-sanotts       Also bundle sanoTTS neural engine (0.7-6.3 MB voices, on by default; --no-sanotts to skip)
#   --piper-voice VOICE  Download a specific Piper voice (default: en_US-danny-low)
#                        Use "low" quality for smaller size (~15 MB), "medium" for better quality (~60 MB)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUNDLE_DIR="$SCRIPT_DIR/kobo-tts-bundle"
PLUGIN_DEST="$BUNDLE_DIR/audiobook.koplugin"
ESPEAK_DEST="$PLUGIN_DEST/espeak-ng"
PIPER_DEST="$PLUGIN_DEST/piper"

# Parse arguments
WITH_PIPER=false
WITH_SANOTTS=true
WITH_SANOTTS_JP=true
# Chotu-TTS ships by default: on the reading ear it is the best-sounding
# engine in the bundle, at RTF ~0.34 and 6.8 MB on disk (see
# docs/TTS_ENGINE_COMPARISON.md).  It is a selectable backend, never forced:
# the plugin keeps selecting whatever the user last chose.
WITH_CHOTU=true
PIPER_VOICE="en_US-danny-low"
while [[ $# -gt 0 ]]; do
    case $1 in
        --with-piper)
            WITH_PIPER=true
            shift
            ;;
        --with-sanotts)
            WITH_SANOTTS=true
            shift
            ;;
        --no-sanotts)
            WITH_SANOTTS=false
            shift
            ;;
        --with-sanotts-jp)
            WITH_SANOTTS_JP=true
            shift
            ;;
        --with-chotu)
            WITH_CHOTU=true
            shift
            ;;
        --no-chotu)
            WITH_CHOTU=false
            shift
            ;;
        --no-sanotts-jp)
            WITH_SANOTTS_JP=false
            shift
            ;;
        --piper-voice)
            PIPER_VOICE="$2"
            WITH_PIPER=true
            shift 2
            ;;
        *)
            echo "Unknown option: $1"
            exit 1
            ;;
    esac
done

echo "=== Building espeak-ng for armv7l via Nix cross-compilation ==="
ESPEAK_OUT=$(nix-build "$SCRIPT_DIR/cross-build-espeak.nix" --no-out-link)
echo "Nix store path: $ESPEAK_OUT"

echo "=== Packaging bundle ==="
chmod -R u+w "$BUNDLE_DIR" 2>/dev/null || true
rm -rf "$BUNDLE_DIR"
mkdir -p "$ESPEAK_DEST/bin" "$ESPEAK_DEST/lib" "$ESPEAK_DEST/share/espeak-ng-data/lang/gmw" "$ESPEAK_DEST/share/espeak-ng-data/voices"

# Plugin Lua files first
for f in absbrowse.lua abscache.lua absclient.lua abssync.lua androidmediasession.lua androidplayer.lua androidtts.lua audiobook_gettext.lua audiobookplayer.lua benchmarkrunner.lua btmanager.lua btmediacontrol.lua btui.lua bugreport.lua chotucpu.lua debuglog.lua downloader.lua epubmediaoverlay.lua highlightmanager.lua m4bparser.lua audioout.lua main.lua mediaaligner.lua mediaengine.lua mediasync.lua menubuilder.lua _meta.lua piperqueue.lua sessionrecorder.lua synccontroller.lua textparser.lua transcoder.lua ttsengine.lua updater.lua utils.lua wavutils.lua; do
    if [ -f "$SCRIPT_DIR/$f" ]; then
        cp "$SCRIPT_DIR/$f" "$PLUGIN_DEST/"
    fi
done

# Plugin-local gettext catalogs (French, Spanish)
if [ -d "$SCRIPT_DIR/l10n" ]; then
    mkdir -p "$PLUGIN_DEST/l10n"
    cp -r "$SCRIPT_DIR/l10n/"* "$PLUGIN_DEST/l10n/"
    echo "Bundled l10n/"
fi

# ffmpeg binary for audio file decoding (ARMv7l, tracked in git)
if [ -f "$SCRIPT_DIR/bin/ffmpeg" ]; then
    mkdir -p "$PLUGIN_DEST/bin"
    cp "$SCRIPT_DIR/bin/ffmpeg" "$PLUGIN_DEST/bin/"
    chmod +x "$PLUGIN_DEST/bin/ffmpeg"
    echo "Bundled bin/ffmpeg"
fi

# ── Legacy decoder + espeak for 2007-2011 speaker Kindles (refs #85) ──
# The regular armhf binaries cannot run on the soft-float 2.6.x firmware
# of the Kindle 2/3/DXG/4/Touch/PW1 generation.  These static musl builds
# (see cross-build-*-legacy.nix) can.  Prefer the verified vendored
# binaries; build from source only when they are missing.
LEGACY_FFMPEG_SRC="$SCRIPT_DIR/bin/ffmpeg-legacy"
LEGACY_ESPEAK_SRC="$SCRIPT_DIR/espeak-ng-legacy/bin/espeak-ng"
if [ ! -f "$LEGACY_FFMPEG_SRC" ]; then
    echo "bin/ffmpeg-legacy missing; building via nix..."
    LEGACY_FFMPEG_OUT=$(nix-build "$SCRIPT_DIR/cross-build-ffmpeg-legacy.nix" --no-out-link 2>/dev/null || true)
    if [ -n "$LEGACY_FFMPEG_OUT" ] && [ -f "$LEGACY_FFMPEG_OUT/bin/ffmpeg" ]; then
        mkdir -p "$SCRIPT_DIR/bin"
        cp "$LEGACY_FFMPEG_OUT/bin/ffmpeg" "$LEGACY_FFMPEG_SRC"
        chmod +x "$LEGACY_FFMPEG_SRC"
    fi
fi
if [ -f "$LEGACY_FFMPEG_SRC" ]; then
    mkdir -p "$PLUGIN_DEST/bin"
    cp "$LEGACY_FFMPEG_SRC" "$PLUGIN_DEST/bin/"
    chmod +x "$PLUGIN_DEST/bin/ffmpeg-legacy"
    echo "Bundled bin/ffmpeg-legacy"
else
    echo "WARNING: bin/ffmpeg-legacy unavailable; 2011-and-earlier Kindles keep the ffmpeg-pipe failure path"
fi
# NOTE: the legacy espeak-ng MUST come from the same nixpkgs pin as the
# Kobo espeak-ng build; both read the bundled share/ voice data and the
# data format version has to match.  Bump both pins together.
if [ ! -f "$LEGACY_ESPEAK_SRC" ]; then
    echo "espeak-ng-legacy missing; building via nix..."
    LEGACY_ESPEAK_OUT=$(NIXPKGS_ALLOW_UNSUPPORTED_SYSTEM=1 nix-build "$SCRIPT_DIR/cross-build-espeak-legacy.nix" --no-out-link 2>/dev/null || true)
    if [ -n "$LEGACY_ESPEAK_OUT" ] && [ -f "$LEGACY_ESPEAK_OUT/bin/espeak-ng" ]; then
        mkdir -p "$SCRIPT_DIR/espeak-ng-legacy/bin"
        cp "$LEGACY_ESPEAK_OUT/bin/espeak-ng" "$LEGACY_ESPEAK_SRC"
        chmod +x "$LEGACY_ESPEAK_SRC"
    fi
fi
if [ -f "$LEGACY_ESPEAK_SRC" ]; then
    mkdir -p "$PLUGIN_DEST/espeak-ng-legacy/bin"
    cp "$LEGACY_ESPEAK_SRC" "$PLUGIN_DEST/espeak-ng-legacy/bin/"
    chmod +x "$PLUGIN_DEST/espeak-ng-legacy/bin/espeak-ng"
    echo "Bundled espeak-ng-legacy (uses the bundled espeak-ng/share data)"
else
    echo "WARNING: espeak-ng-legacy unavailable; TTS on 2011-and-earlier Kindles falls back to the failure path"
fi

# Standalone bug report script (for users who cannot access the plugin menu)
if [ -f "$SCRIPT_DIR/generate-report.sh" ]; then
    cp "$SCRIPT_DIR/generate-report.sh" "$PLUGIN_DEST/"
    chmod +x "$PLUGIN_DEST/generate-report.sh"
fi

# Android TTS helper (Java source + build script; .dex built in CI or by user)
mkdir -p "$PLUGIN_DEST/android"
for f in TtsHelper.java MediaSessionHelper.java build-dex.sh; do
    if [ -f "$SCRIPT_DIR/android/$f" ]; then
        cp "$SCRIPT_DIR/android/$f" "$PLUGIN_DEST/android/"
    fi
done
# Include pre-built .dex if available (CI builds them)
for f in tts_helper.dex media_session_helper.dex; do
    if [ -f "$SCRIPT_DIR/android/$f" ]; then
        cp "$SCRIPT_DIR/android/$f" "$PLUGIN_DEST/android/"
    fi
done

# Kindle GStreamer WAV player (pre-compiled ARM binary for Cat 2 Kindles)
if [ -f "$SCRIPT_DIR/kindle/gst-play" ]; then
    mkdir -p "$PLUGIN_DEST/kindle"
    cp "$SCRIPT_DIR/kindle/gst-play" "$PLUGIN_DEST/kindle/"
    chmod +x "$PLUGIN_DEST/kindle/gst-play"
    echo "Bundled kindle/gst-play"
fi

# Native-glibc variant for audio-less Kindles (PW4-class) whose old-glibc
# libgstmixersink.so cannot be loaded through the bundled ld-linux.  Built with
# koxtoolchain so it runs under the system linker like KinAMP.  Only used as a
# fallback when the compat gst-play above fails its probe (see ttsengine.lua).
if [ -f "$SCRIPT_DIR/kindle/gst-play-native" ]; then
    mkdir -p "$PLUGIN_DEST/kindle"
    cp "$SCRIPT_DIR/kindle/gst-play-native" "$PLUGIN_DEST/kindle/"
    chmod +x "$PLUGIN_DEST/kindle/gst-play-native"
    echo "Bundled kindle/gst-play-native"
fi

# Soft-float native-glibc variant for PW2/PW3/PW4-class devices on firmware
# < 5.16.3, where the hard-float kindlehf binary cannot load.  Built with
# koxtoolchain kindlepw2 (arm-kindlepw2-linux-gnueabi).  Probed before the
# hard-float native variant (see ttsengine.lua/mediaengine.lua).
if [ -f "$SCRIPT_DIR/kindle/gst-play-native-pw2" ]; then
    mkdir -p "$PLUGIN_DEST/kindle"
    cp "$SCRIPT_DIR/kindle/gst-play-native-pw2" "$PLUGIN_DEST/kindle/"
    chmod +x "$PLUGIN_DEST/kindle/gst-play-native-pw2"
    echo "Bundled kindle/gst-play-native-pw2"
fi

# espeak-ng binary + library (inside plugin dir)
cp "$ESPEAK_OUT/bin/espeak-ng" "$ESPEAK_DEST/bin/"
# Find the actual versioned .so file (e.g. libespeak-ng.so.1.52.0.1) without hardcoding version
ESPEAK_SO=$(find "$ESPEAK_OUT/lib" -name 'libespeak-ng.so.*.*.*' ! -type l | head -1)
if [ -z "$ESPEAK_SO" ]; then
    echo "ERROR: Could not find libespeak-ng.so.*.*.* in $ESPEAK_OUT/lib/"
    exit 1
fi
ESPEAK_SO_NAME=$(basename "$ESPEAK_SO")
echo "Found espeak-ng library: $ESPEAK_SO_NAME"
cp "$ESPEAK_SO" "$ESPEAK_DEST/lib/"
(cd "$ESPEAK_DEST/lib" && ln -sf "$ESPEAK_SO_NAME" libespeak-ng.so.1 && ln -sf libespeak-ng.so.1 libespeak-ng.so)

# Bundle cross-compiled glibc (Kobo's system glibc 2.11 is too old)
# The bundled ld-linux-armhf.so.3 will be used as the dynamic linker
GLIBC_STORE=$(nix-shell -p binutils --run "readelf -l $ESPEAK_OUT/bin/espeak-ng" 2>/dev/null \
    | grep -oP '/nix/store/[^/]+' | head -1)
echo "Bundling glibc from: $GLIBC_STORE"
for lib in ld-linux-armhf.so.3 libc.so.6 libm.so.6 libdl.so.2 libpthread.so.0 librt.so.1 libresolv.so.2; do
    if [ -f "$GLIBC_STORE/lib/$lib" ]; then
        cp "$GLIBC_STORE/lib/$lib" "$ESPEAK_DEST/lib/"
        echo "  + $lib"
    fi
done
chmod +x "$ESPEAK_DEST/lib/ld-linux-armhf.so.3"

# Bundle GCC runtime libs (libstdc++, libgcc_s) needed by libespeak-ng
GCC_STORE=$(find /nix/store -maxdepth 1 -name "*armv7l*gcc*-lib" -type d 2>/dev/null | head -1)
if [ -n "$GCC_STORE" ]; then
    GCC_LIB="$GCC_STORE/armv7l-unknown-linux-gnueabihf/lib"
    echo "Bundling GCC runtime from: $GCC_LIB"
    for lib in libstdc++.so.6 libgcc_s.so.1; do
        src="$GCC_LIB/$lib"
        # Dereference symlinks so we copy the actual file
        if [ -L "$src" ]; then
            src=$(readlink -f "$src")
        fi
        if [ -f "$src" ]; then
            cp "$src" "$ESPEAK_DEST/lib/$lib"
            echo "  + $lib"
        fi
    done
else
    echo "WARNING: Could not find armv7l GCC lib store path"
fi

# Copy full espeak-ng-data (all languages bundled)
if [ -d "$ESPEAK_OUT/share/espeak-ng-data" ]; then
    cp -r "$ESPEAK_OUT/share/espeak-ng-data/"* "$ESPEAK_DEST/share/espeak-ng-data/"
    # Nix store files are read-only; make them writable so subsequent
    # packaging steps (e.g. voice stub updates) don't fail with EPERM.
    chmod -R u+w "$ESPEAK_DEST/share/espeak-ng-data/"
    echo "Bundled full espeak-ng-data (all languages)"
fi

chmod +x "$ESPEAK_DEST/bin/espeak-ng"

# ── sanoTTS engine (int8 neural TTS, low-resource tier) ──────────────
# ~700 KB voice + static server. Slots between Piper and espeak-ng in the
# backend tiers; runs real-time on single-core Kobos with ~5 MB RAM.
echo ""
echo "=== Bundling sanoTTS engine ==="
if [ "$WITH_SANOTTS" = true ]; then
    SANO_DEST="$PLUGIN_DEST/sanotts"
    SANO_COMMIT="b2c226d7ee983d1a2ba3bbfcbcbffbc10f584afa"
    SANO_TAR_URL="https://github.com/ampixa/sanoTTS/archive/${SANO_COMMIT}.tar.gz"

    # Build the static armv7hf server with the pinned sanoTTS mcu core.
    SANO_CORE_DIR="$SCRIPT_DIR/sanotts/mcu"
    if [ ! -f "$SANO_CORE_DIR/src/snt_tts.c" ]; then
        echo "Fetching sanoTTS mcu core (MIT) at pinned commit..."
        SANO_TGZ=$(mktemp /tmp/sanotts-mcu-XXXX.tar.gz)
        curl -sL --max-time 120 -o "$SANO_TGZ" "$SANO_TAR_URL"
        rm -rf "$SANO_CORE_DIR"
        tar xzf "$SANO_TGZ" -C "$SCRIPT_DIR/sanotts" --strip-components=1 "sanoTTS-${SANO_COMMIT}/mcu"
        rm -f "$SANO_TGZ"
    fi

    # The R7 (int8) engine's duration scale is a compile-time constant in the
    # pinned core.  Patch it to a runtime value so the speed control reaches
    # that engine too.  Skipped when already applied, so a local tree that was
    # patched once is not patched twice.
    SANO_PATCH="$SCRIPT_DIR/sanotts/patches/0001-int8-length-scale.patch"
    if [ -f "$SANO_PATCH" ] && ! grep -q "snt_length_scale" "$SANO_CORE_DIR/src/snt_tts.c"; then
        echo "Applying sanoTTS core patch: runtime length scale for the int8 engine..."
        ( cd "$SANO_CORE_DIR" && patch -p1 < "$SANO_PATCH" )
    fi

    # Read the int8 engine's per-token durations back out so the kristin
    # voice publishes real word timing like the pq8/f32 engines.
    SANO_PATCH2="$SCRIPT_DIR/sanotts/patches/0002-int8-duration-readout.patch"
    if [ -f "$SANO_PATCH2" ] && ! grep -q "dur_out" "$SANO_CORE_DIR/include/snt_tts.h"; then
        echo "Applying sanoTTS core patch: int8 duration read-out..."
        ( cd "$SANO_CORE_DIR" && patch -p1 < "$SANO_PATCH2" )
    fi

    # ARMv7 NEON kernels + pthread par port (ports/arm-neon/, see the patch
    # header for the bit-exactness argument and the vpadalq_s16 note).  The
    # NEON code is #ifdef'd with scalar fallbacks; SNT_THREADS selects
    # threading at runtime (unset = serial, no worker).
    SANO_PATCH3="$SCRIPT_DIR/sanotts/patches/0003-arm-neon-kernels.patch"
    if [ -f "$SANO_PATCH3" ] && ! grep -q "__ARM_NEON" "$SANO_CORE_DIR/src/snt_piperlite_q8.c"; then
        echo "Applying sanoTTS core patch: ARM NEON kernels + pthread par port..."
        ( cd "$SANO_CORE_DIR" && patch -p1 < "$SANO_PATCH3" )
    fi

    # pq8 decoder dual-core split (per-output-channel snt_par_run ranges,
    # per-core rowbuf scratch; bit-exact by construction, see the patch
    # header).  Runtime-selected via SNT_THREADS; unset stays fully serial.
    SANO_PATCH4="$SCRIPT_DIR/sanotts/patches/0004-arm-pq8-par.patch"
    if [ -f "$SANO_PATCH4" ] && ! grep -q "snt_par_run" "$SANO_CORE_DIR/src/snt_piperlite_q8.c"; then
        echo "Applying sanoTTS core patch: pq8 decoder dual-core split..."
        ( cd "$SANO_CORE_DIR" && patch -p1 < "$SANO_PATCH4" )
    fi

    echo "Cross-compiling snt_server (static musl, armv7hf)..."
    SANO_OUT=$(nix-build "$SCRIPT_DIR/cross-build-snt-server.nix" --no-out-link)
    if [ -f "$SANO_OUT/bin/snt_server" ]; then
        mkdir -p "$SANO_DEST/voice" "$SANO_DEST/voice-amy" "$SANO_DEST/voice-fr"
        cp "$SANO_OUT/bin/snt_server" "$SANO_DEST/snt_server"
        cp "$SCRIPT_DIR/sanotts/voice/front_q8.bin" "$SANO_DEST/voice/front_q8.bin"
        cp "$SCRIPT_DIR/sanotts/voice/model_q8.bin" "$SANO_DEST/voice/model_q8.bin"
        cp "$SCRIPT_DIR/sanotts/voice-amy/front_meta_q8.bin" "$SANO_DEST/voice-amy/front_meta_q8.bin"
        cp "$SCRIPT_DIR/sanotts/voice-amy/front_weights_q8.bin" "$SANO_DEST/voice-amy/front_weights_q8.bin"
        cp "$SCRIPT_DIR/sanotts/voice-amy/meta_q8.bin" "$SANO_DEST/voice-amy/meta_q8.bin"
        cp "$SCRIPT_DIR/sanotts/voice-amy/weights_q8.bin" "$SANO_DEST/voice-amy/weights_q8.bin"
        # fr-siwis: fp32 pair converted from upstream's fp16 package by
        # tools/convert-sanotts-voice.py
        cp "$SCRIPT_DIR/sanotts/voice-fr/front_meta.bin" "$SANO_DEST/voice-fr/front_meta.bin"
        cp "$SCRIPT_DIR/sanotts/voice-fr/front_weights_f32.bin" "$SANO_DEST/voice-fr/front_weights_f32.bin"
        cp "$SCRIPT_DIR/sanotts/voice-fr/dec_meta.bin" "$SANO_DEST/voice-fr/dec_meta.bin"
        cp "$SCRIPT_DIR/sanotts/voice-fr/dec_weights_f32.bin" "$SANO_DEST/voice-fr/dec_weights_f32.bin"
        echo "Bundled sanoTTS engine + voices (kristin 700 KB + amy 1.5 MB + fr 6.3 MB)"
    else
        echo "ERROR: sanoTTS server build produced no binary" >&2
        exit 1
    fi
else
    echo "Skipping sanoTTS (--no-sanotts)"
fi

# ── Chotu-TTS engine (fp32 neural, 8 voices) ─────────────────────────
# The runtime is built here; the model blob is exported from the pinned
# ONNX checkpoint at package time, so adopting a future upstream revision is
# one command.  The voice vectors are 896 bytes each.
echo ""
echo "=== Bundling Chotu-TTS engine ==="
if [ "$WITH_CHOTU" = true ]; then
    CHOTU_DEST="$PLUGIN_DEST/chotu"
    CHOTU_ONNX_URL="https://huggingface.co/KingNish/Chotu-TTS-v0.3/resolve/main/chotu_tts_v0_3_fp32.onnx"
    CHOTU_CFG_URL="https://huggingface.co/KingNish/Chotu-TTS-v0.3/resolve/main/config.json"
    CHOTU_CACHE="${CHOTU_CACHE:-$SCRIPT_DIR/chotu}"
    mkdir -p "$CHOTU_CACHE"
    if [ ! -f "$CHOTU_CACHE/chotu_tts_v0_3_fp32.onnx" ]; then
        echo "Downloading the pinned Chotu-TTS v0.3 fp32 checkpoint (3.7 MB)..."
        curl -sL --max-time 300 -o "$CHOTU_CACHE/chotu_tts_v0_3_fp32.onnx" "$CHOTU_ONNX_URL"
        curl -sL --max-time 60 -o "$CHOTU_CACHE/config.json" "$CHOTU_CFG_URL"
    fi
    # The exporter needs onnx and numpy only.  A dedicated venv keeps it off
    # the Kokoro port venv (which drags in torch, ~2 GB) so the release
    # workflow can build this without a full port setup.
    CHOTU_VENV="$CHOTU_CACHE/venv"
    if [ ! -x "$CHOTU_VENV/bin/python" ]; then
        echo "Creating the Chotu export venv (onnx, numpy)..."
        python3 -m venv "$CHOTU_VENV"
        "$CHOTU_VENV/bin/pip" install -q --disable-pip-version-check onnx numpy
    fi
    echo "[$(date +%T)] Exporting the model blob..."
    timeout 900 "$CHOTU_VENV/bin/python" kokoro/tools/export_chotu_blobs.py \
        --onnx "$CHOTU_CACHE/chotu_tts_v0_3_fp32.onnx" \
        --config "$CHOTU_CACHE/config.json" \
        --out "$CHOTU_CACHE/blobs" --verify
    echo "[$(date +%T)] Cross-compiling chotu_server (static musl, armv7hf)..."
    # Bounded: an unbounded build here is what took the v0.7.0 release run to
    # GitHub's 6 hour limit with no output to show for it.
    CHOTU_OUT=$(timeout 2700 nix-build "$SCRIPT_DIR/dev/chotu-probe/cross-build-chotu-tts.nix" --no-out-link)
    echo "[$(date +%T)] chotu_server built: $CHOTU_OUT"
    if [ -f "$CHOTU_OUT/bin/chotu_tts" ]; then
        mkdir -p "$CHOTU_DEST/voices"
        cp "$CHOTU_CACHE/blobs/chotu_model.bin" "$CHOTU_DEST/chotu_model.bin"
        # The server and the CLI are the same sources with different mains;
        # the server is what the plugin drives.
        cp "$CHOTU_OUT/bin/chotu_tts" "$CHOTU_DEST/chotu_tts"
        cp "$CHOTU_OUT/bin/chotu_server" "$CHOTU_DEST/chotu_server"
        for v in af_heart am_michael bf_emma bm_lewis; do
            curl -sL --max-time 60 -o "$CHOTU_DEST/voices/$v.bin" \
                "https://huggingface.co/KingNish/Chotu-TTS-v0.3/resolve/main/voices/$v.bin"
        done
        echo "Bundled Chotu-TTS (model 3.7 MB + 4 voice vectors)"
    else
        echo "ERROR: Chotu-TTS build produced no binary" >&2
        exit 1
    fi
else
    echo "Skipping Chotu-TTS (--no-chotu)"
fi

# ── sanoTTS-jp engine (Japanese, bring-your-own-weights) ─────────────
# Ships ONLY the static server binary; the int8 weights (654 KB) and the
# Japanese pronunciation dictionary (13.1 MB) are downloaded by the user
# in-app from the pinned sanoTTS-jp release. No model data is ever bundled.
echo ""
echo "=== Bundling sanoTTS-jp engine (binary only) ==="
if [ "$WITH_SANOTTS_JP" = true ]; then
    JP_DEST="$PLUGIN_DEST/sanotts-jp"
    echo "Cross-compiling snt_jp_server (static musl, armv7hf)..."
    JP_OUT=$(nix-build "$SCRIPT_DIR/cross-build-snt-jp-server.nix" --no-out-link)
    if [ -f "$JP_OUT/bin/snt_jp_server" ]; then
        mkdir -p "$JP_DEST"
        cp "$JP_OUT/bin/snt_jp_server" "$JP_DEST/snt_jp_server"
        echo "Bundled sanoTTS-jp engine (weights + dictionary are user downloads)"
    else
        echo "ERROR: sanoTTS-jp server build produced no binary" >&2
        exit 1
    fi
else
    echo "Skipping sanoTTS-jp (--no-sanotts-jp)"
fi

# ── MBROLA support (bundled with espeak-ng when mbrolaSupport=true) ───
echo ""
echo "=== Bundling MBROLA binary and default voices ==="

# Build and bundle the cross-compiled mbrola binary.
# It is NOT in espeak-ng's closure, so we build it separately.
echo "Building mbrola binary for armv7l..."
MBROLA_NIX=$(cat <<'NIX'
let
  nixpkgsSrc = fetchTarball "https://github.com/NixOS/nixpkgs/archive/255a186666b6130ddddf8ad749887102a0820914.tar.gz";
  pkgs = import nixpkgsSrc {};
  crossPkgs = pkgs.pkgsCross.armv7l-hf-multiplatform;
in
  crossPkgs.mbrola
NIX
)
MBROLA_OUT=$(nix-build -E "$MBROLA_NIX" --no-out-link 2>/dev/null)
if [ -n "$MBROLA_OUT" ] && [ -f "$MBROLA_OUT/bin/mbrola" ]; then
    cp "$MBROLA_OUT/bin/mbrola" "$ESPEAK_DEST/bin/mbrola.bin"
    chmod +x "$ESPEAK_DEST/bin/mbrola.bin"
    echo "Bundled mbrola binary from $MBROLA_OUT"
else
    echo "WARNING: Could not build/find mbrola binary"
fi

# Build and bundle the compiled C wrapper (replaces shell script to avoid
# /bin/sh subprocess issues when espeak-ng calls execlp("mbrola"))
# Uses musl static linking so no glibc version or dynamic linker issues.
echo "Building mbrola-wrapper binary..."
MBROLA_WRAPPER_OUT=$(nix-build "$SCRIPT_DIR/cross-build-mbrola-wrapper-musl.nix" --no-out-link)
cp "$MBROLA_WRAPPER_OUT/bin/mbrola-wrapper" "$ESPEAK_DEST/bin/mbrola"
chmod +x "$ESPEAK_DEST/bin/mbrola"
echo "Bundled mbrola-wrapper binary (musl static)"

# Copy MBROLA voice definition files (stubs in espeak-ng-data/voices/mb/)
if [ -d "$ESPEAK_OUT/share/espeak-ng-data/voices/mb" ]; then
    mkdir -p "$ESPEAK_DEST/share/espeak-ng-data/voices/mb"
    cp -r "$ESPEAK_OUT/share/espeak-ng-data/voices/mb/"* "$ESPEAK_DEST/share/espeak-ng-data/voices/mb/"
    echo "Bundled MBROLA voice definitions"
fi

# Download default MBROLA voice databases
MBROLA_DATA_DEST="$ESPEAK_DEST/share/mbrola"
mkdir -p "$MBROLA_DATA_DEST"
MBROLA_BASE_URL="https://raw.githubusercontent.com/numediart/MBROLA-voices/master/data"

# Default bundled voices: UK English (en1: the recommended MTK voice and the
# only one the MTK menu offers), 2 US English, 1 French, 1 German, 1 Spanish,
# 1 Chinese, 1 Portuguese
DEFAULT_MBROLA_VOICES="en1 us1 us2 fr1 de1 es1 cn1 pt1"
for voice in $DEFAULT_MBROLA_VOICES; do
    voice_dir="$MBROLA_DATA_DEST/$voice"
    mkdir -p "$voice_dir"
    if [ ! -f "$voice_dir/$voice" ]; then
        echo "Downloading MBROLA voice: $voice ..."
        curl -sL --max-time 60 -o "$voice_dir/$voice" "$MBROLA_BASE_URL/$voice/$voice"
        if [ -f "$voice_dir/$voice" ] && [ -s "$voice_dir/$voice" ]; then
            echo "  + $voice ($(wc -c < "$voice_dir/$voice" | awk '{print $1}') bytes)"
        else
            echo "  ERROR: Failed to download $voice"
            rm -f "$voice_dir/$voice"
        fi
    else
        echo "  + $voice (cached)"
    fi
done


# ── BlueALSA (BT audio bridge for BlueZ Kobo) ─────────────────────────
echo ""
echo "=== Building BlueALSA for armv7l (glibc 2.19 compatible) ==="

# Use Debian Jessie sysroot build for compatibility with older Kobo devices
# (Clara 2E has glibc 2.19; the Nix cross-compilation uses a newer glibc).
# The build script downloads Jessie packages, creates a sysroot, and builds
# bluez-alsa against it. Output lands in .build-bluealsa-compat/out/.
echo "Running build-bluealsa-compat.sh..."
if ! bash "$SCRIPT_DIR/build-bluealsa-compat.sh"; then
    echo "ERROR: BlueALSA compat build failed. Falling back to Nix cross-build."
    BLUEALSA_OUT=$(nix-build "$SCRIPT_DIR/cross-build-bluealsa.nix" --no-out-link)
else
    BLUEALSA_OUT="$SCRIPT_DIR/.build-bluealsa-compat/out"
fi
echo "BlueALSA output path: $BLUEALSA_OUT"

BLUEALSA_DEST="$PLUGIN_DEST/bluealsa"
mkdir -p "$BLUEALSA_DEST/bin" "$BLUEALSA_DEST/lib/alsa-lib" \
         "$BLUEALSA_DEST/etc/alsa/conf.d" "$BLUEALSA_DEST/share/dbus-1/system.d"

# Daemon binary
cp "$BLUEALSA_OUT/bin/bluealsa" "$BLUEALSA_DEST/bin/"
chmod +x "$BLUEALSA_DEST/bin/bluealsa"

# ALSA plugins (loaded by system aplay to route audio to BT)
cp "$BLUEALSA_OUT/lib/alsa-lib/libasound_module_pcm_bluealsa.so" "$BLUEALSA_DEST/lib/alsa-lib/"
cp "$BLUEALSA_OUT/lib/alsa-lib/libasound_module_ctl_bluealsa.so" "$BLUEALSA_DEST/lib/alsa-lib/"

# ALSA config (defines "bluealsa" PCM device)
cp "$BLUEALSA_OUT/etc/alsa/conf.d/20-bluealsa.conf" "$BLUEALSA_DEST/etc/alsa/conf.d/"

# D-Bus policy (allows root to use org.bluealsa)
cp "$BLUEALSA_OUT/share/dbus-1/system.d/bluealsa.conf" "$BLUEALSA_DEST/share/dbus-1/system.d/"

# Bundle runtime dependencies (already collected by build script)
echo "Bundling BlueALSA runtime dependencies..."
for so in "$BLUEALSA_OUT/lib/"*.so*; do
    [ -e "$so" ] || continue
    soname=$(basename "$so")
    # Skip glibc libs (device already has these)
    case "$soname" in
        ld-linux*|libc.so*|libm.so*|libdl.so*|libpthread*|librt.so*|libgcc_s*)
            ;;
        *)
            cp "$so" "$BLUEALSA_DEST/lib/"
            echo "  + $soname"
            ;;
    esac
done

echo "BlueALSA bundle contents:"
du -sh "$BLUEALSA_DEST"

# ── wav-play (minimal ALSA WAV player) ────────────────────────────────
# PocketBook (and potentially other devices) have an ALSA soundcard and
# libasound but ship no aplay binary.  Bundle our own tiny player.
echo ""
echo "=== Building wav-play for armv7l via Nix cross-compilation ==="
WAV_PLAY_OUT=$(nix-build "$SCRIPT_DIR/cross-build-wav-play.nix" --no-out-link)
echo "wav-play Nix store path: $WAV_PLAY_OUT"
mkdir -p "$PLUGIN_DEST/wav-play"
cp "$WAV_PLAY_OUT/bin/wav-play" "$PLUGIN_DEST/wav-play/"
chmod +x "$PLUGIN_DEST/wav-play/wav-play"

# Bundle libasound from the cross toolchain so wav-play works even if
# the device's libasound version is too old or missing.
# wav-play only needs libasound.so.2 beyond glibc (already bundled).
# Find it via readelf RPATH from the binary's Nix closure.
WAV_PLAY_RPATH=$(nix-shell -p binutils --run "readelf -d $WAV_PLAY_OUT/bin/wav-play" 2>/dev/null \
    | grep -oP 'RUNPATH.*\[(.+)\]' | grep -oP '\[(.+)\]' | tr -d '[]')
mkdir -p "$PLUGIN_DEST/wav-play/lib"
for rdir in $(echo "$WAV_PLAY_RPATH" | tr ':' '\n'); do
    if [ -f "$rdir/libasound.so.2" ]; then
        cp -L "$rdir/libasound.so.2" "$PLUGIN_DEST/wav-play/lib/"
        echo "  + libasound.so.2 (from $rdir)"
        break
    fi
done
echo "wav-play bundle:"
du -sh "$PLUGIN_DEST/wav-play"

# ── Piper TTS (optional) ──────────────────────────────────────────────
if [ "$WITH_PIPER" = true ]; then
    echo ""
    echo "=== Bundling Piper TTS (neural voice engine) ==="
    mkdir -p "$PIPER_DEST"

    PIPER_VERSION="2023.11.14-2"
    PIPER_TAR="piper_linux_armv7l.tar.gz"
    PIPER_URL="https://github.com/rhasspy/piper/releases/download/${PIPER_VERSION}/${PIPER_TAR}"
    PIPER_CACHE="$SCRIPT_DIR/.cache/piper"
    mkdir -p "$PIPER_CACHE"

    # Download Piper armv7l binary (cached)
    if [ ! -f "$PIPER_CACHE/$PIPER_TAR" ]; then
        echo "Downloading Piper armv7l binary..."
        curl -L -o "$PIPER_CACHE/$PIPER_TAR" "$PIPER_URL"
    else
        echo "Using cached Piper binary: $PIPER_CACHE/$PIPER_TAR"
    fi

    # Extract just the piper binary + libs (not the full tarball tree)
    echo "Extracting Piper binary..."
    tar xzf "$PIPER_CACHE/$PIPER_TAR" -C "$PIPER_CACHE/"
    cp "$PIPER_CACHE/piper/piper" "$PIPER_DEST/"
    chmod +x "$PIPER_DEST/piper"
    # Copy Piper's bundled shared libs (onnxruntime, espeak-ng, piper_phonemize).
    # NOTE: The Piper tarball puts .so files FLAT next to the binary (no lib/ subdir).
    # We gather them into lib/ for a clean layout and easier LD_LIBRARY_PATH.
    mkdir -p "$PIPER_DEST/lib"
    for so in "$PIPER_CACHE/piper/"*.so*; do
        [ -e "$so" ] && cp -P "$so" "$PIPER_DEST/lib/"
    done
    # Also copy the tashkeel model (Arabic diacritization) if present
    [ -f "$PIPER_CACHE/piper/libtashkeel_model.ort" ] && cp "$PIPER_CACHE/piper/libtashkeel_model.ort" "$PIPER_DEST/lib/"
    # Copy helper binaries (piper_phonemize, espeak-ng) needed at runtime
    for helper in piper_phonemize espeak-ng; do
        [ -f "$PIPER_CACHE/piper/$helper" ] && cp "$PIPER_CACHE/piper/$helper" "$PIPER_DEST/" && chmod +x "$PIPER_DEST/$helper"
    done
    echo "Piper libs:"
    ls -la "$PIPER_DEST/lib/"
    # Copy espeak-ng-data directory (phonemizer data used by Piper internally)
    if [ -d "$PIPER_CACHE/piper/espeak-ng-data" ]; then
        cp -r "$PIPER_CACHE/piper/espeak-ng-data" "$PIPER_DEST/"
    fi

    # Download a default voice model
    echo "Downloading Piper voice: $PIPER_VOICE ..."
    VOICE_BASE_URL="https://huggingface.co/rhasspy/piper-voices/resolve/main/en/en_US"
    # Parse voice name parts: e.g. en_US-lessac-medium → speaker=lessac, quality=medium
    VOICE_SPEAKER=$(echo "$PIPER_VOICE" | sed 's/^en_US-//' | sed 's/-[^-]*$//')
    VOICE_QUALITY=$(echo "$PIPER_VOICE" | sed 's/.*-//')
    VOICE_DIR="$VOICE_BASE_URL/$VOICE_SPEAKER/$VOICE_QUALITY"

    ONNX_FILE="${PIPER_VOICE}.onnx"
    JSON_FILE="${PIPER_VOICE}.onnx.json"

    if [ ! -f "$PIPER_CACHE/$ONNX_FILE" ]; then
        curl -L -o "$PIPER_CACHE/$ONNX_FILE" "$VOICE_DIR/$ONNX_FILE"
    else
        echo "Using cached voice model: $ONNX_FILE"
    fi
    if [ ! -f "$PIPER_CACHE/$JSON_FILE" ]; then
        curl -L -o "$PIPER_CACHE/$JSON_FILE" "$VOICE_DIR/$JSON_FILE"
    else
        echo "Using cached voice config: $JSON_FILE"
    fi

    cp "$PIPER_CACHE/$ONNX_FILE" "$PIPER_DEST/"
    cp "$PIPER_CACHE/$JSON_FILE" "$PIPER_DEST/"

    echo ""
    echo "=== Piper TTS bundled ==="
    du -sh "$PIPER_DEST"
    echo "Voice model: $PIPER_VOICE"
fi


echo ""
echo "=== Bundle ready ==="
du -sh "$PLUGIN_DEST"

# ── audioout daemon (Tier 2: owned audio output, Kobo MTK) ────────────
# Built OUTSIDE the nix sandbox against the Debian Jessie 2.19 sysroot so
# it runs BARE under the device loader and dlopens the device's
# libgstreamer (see dev/audioout/PLAN.md for why the bundled-loader
# approach cannot work here: GLIBC_PRIVATE symbol mixing).
if [ -f "$SCRIPT_DIR/dev/audioout/build-daemon.sh" ]; then
    if bash "$SCRIPT_DIR/dev/audioout/build-daemon.sh"; then
        mkdir -p "$PLUGIN_DEST/audioout"
        cp "$SCRIPT_DIR/dev/audioout/out/audioout" "$PLUGIN_DEST/audioout/audioout"
        chmod +x "$PLUGIN_DEST/audioout/audioout"
        echo "Bundled audioout/audioout"
    else
        echo "WARNING: audioout daemon build failed; bundling without it" >&2
    fi
fi

# ── Rename ELF binaries to .bin extension ──────────────────────────────
# Some Windows zip extractors / antivirus software silently quarantine or
# skip Linux ELF executables that have no file extension.  Adding .bin
# ensures they survive extraction intact.  The plugin renames them back
# on first run (see ttsengine.lua detectBackend).
echo ""
echo "=== Renaming ELF binaries to .bin (Windows extraction workaround) ==="
for elf in "$ESPEAK_DEST/bin/espeak-ng" "$PIPER_DEST/piper" "$PIPER_DEST/piper_phonemize" "$PIPER_DEST/espeak-ng" "$BLUEALSA_DEST/bin/bluealsa" "$PLUGIN_DEST/wav-play/wav-play" "$PLUGIN_DEST/bin/ffmpeg" "$PLUGIN_DEST/bin/ffmpeg-legacy" "$PLUGIN_DEST/espeak-ng-legacy/bin/espeak-ng" "$PLUGIN_DEST/audioout/audioout"; do
    if [ -f "$elf" ]; then
        mv "$elf" "${elf}.bin"
        echo "  $(basename "$elf") -> $(basename "$elf").bin"
    fi
done

# The actual mbrola binary is at mbrola.bin; the compiled C wrapper stays
# at mbrola so espeak-ng's execlp("mbrola") finds it in PATH.

echo ""
echo "=== Deploy to Kobo ==="
echo "One command — copy the whole plugin folder:"
echo ""
echo "  scp -P 2222 -r $PLUGIN_DEST root@kobo:/mnt/onboard/.adds/koreader/plugins/"
echo ""
echo "Then restart KOReader."
