# Cross-compile the Chotu-TTS v0.3 feasibility probe for Kobo (armv7l), static
# musl, the same toolchain and pin as cross-build-snt-server.nix.
#
# Usage: nix-build cross-build-chotu-probe.nix --no-out-link
# Result: $out/bin/chotu-probe
let
  nixpkgsSrc = fetchTarball "https://github.com/NixOS/nixpkgs/archive/255a186666b6130ddddf8ad749887102a0820914.tar.gz";
  pkgs = import nixpkgsSrc {};
  crossPkgs = pkgs.pkgsCross.armv7l-hf-multiplatform.pkgsStatic;
in
crossPkgs.stdenv.mkDerivation {
  pname = "chotu-probe";
  version = "0.1.0";

  dontUnpack = true;
  dontConfigure = true;

  buildPhase = ''
    # -mfpu=neon: the pkgsCross default is vfpv3-d16 with no NEON. Plain `neon`
    # (VFPv3), never neon-vfpv4: the A8/A9-class targets trap on vfma.
    export NIX_CFLAGS_COMPILE="$NIX_CFLAGS_COMPILE -O2 -std=c99 -mfpu=neon"
    $CC -static -o chotu-probe ${./chotu_arm_probe.c} -lm
  '';

  installPhase = ''
    mkdir -p $out/bin
    cp chotu-probe $out/bin/
  '';
}
