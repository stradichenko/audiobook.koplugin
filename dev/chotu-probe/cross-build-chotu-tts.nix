# Cross-compile the Chotu-TTS v0.3 runtime (text to WAV) for Kobo armv7l,
# static musl, the same toolchain and pin as cross-build-snt-server.nix.
#
# Usage: nix-build dev/chotu-probe/cross-build-chotu-tts.nix --no-out-link
# Result: $out/bin/chotu_tts and $out/bin/chotu_server
let
  nixpkgsSrc = fetchTarball "https://github.com/NixOS/nixpkgs/archive/255a186666b6130ddddf8ad749887102a0820914.tar.gz";
  pkgs = import nixpkgsSrc {};
  crossPkgs = pkgs.pkgsCross.armv7l-hf-multiplatform.pkgsStatic;
  kokoro = ../../kokoro;
  sanotts = ../../sanotts;
in
crossPkgs.stdenv.mkDerivation {
  pname = "chotu-tts";
  version = "0.3.0";

  dontUnpack = true;
  dontConfigure = true;

  buildPhase = ''
    # -mfpu=neon: the pkgsCross default has no NEON. Plain `neon` (VFPv3),
    # never neon-vfpv4: the A8/A9-class targets trap on vfma.
    export NIX_CFLAGS_COMPILE="$NIX_CFLAGS_COMPILE -O3 -funroll-loops -std=c99 -mfpu=neon"
    $CC -static -I${kokoro}/include -I${sanotts} \
      -o chotu_tts ${kokoro}/src/chotu_tts.c ${kokoro}/src/chotu_pred.c \
      ${kokoro}/src/chotu_voc.c ${kokoro}/src/chotu_meta.c ${kokoro}/src/kok_fft.c \
      ${sanotts}/nano_lex_g2p.c ${sanotts}/nano_lex_tables.c -lm
    $CC -static -pthread -I${kokoro}/include -I${sanotts} \
      -o chotu_server ${kokoro}/src/chotu_server.c ${kokoro}/src/chotu_pred.c \
      ${kokoro}/src/chotu_voc.c ${kokoro}/src/chotu_meta.c ${kokoro}/src/kok_fft.c \
      ${sanotts}/nano_lex_g2p.c ${sanotts}/nano_lex_tables.c -lm
    $CC -static -I${kokoro}/include \
      -o chotu_pred_gate ${kokoro}/test/chotu_pred_gate.c ${kokoro}/src/chotu_pred.c \
      ${kokoro}/src/chotu_voc.c ${kokoro}/src/chotu_meta.c ${kokoro}/src/kok_fft.c -lm
  '';

  installPhase = ''
    mkdir -p $out/bin
    cp chotu_tts chotu_server chotu_pred_gate $out/bin/
  '';
}
