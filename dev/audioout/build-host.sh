#!/usr/bin/env bash
# Build audioout for the HOST (x86 Linux), for protocol testing with
# --sink fakesink (no device needed). Run the binary inside a nix shell so
# dlopen finds libgstreamer and the plugins:
#   nix shell nixpkgs#gst_all_1.gstreamer nixpkgs#gst_all_1.gst-plugins-base \
#     -c dev/audioout/out/audioout-host --sink fakesink ...
#
# Usage: bash dev/audioout/build-host.sh
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
mkdir -p "$HERE/out"

# Same nixpkgs revision as the nix shell below: mixing the flake registry
# with <nixpkgs> produced two glibc builds in one RUNPATH and a binary
# that could not start.
out_of() {
    nix build --no-link --print-out-paths "nixpkgs#$1" | tail -1
}

GST_DEV=$(out_of gst_all_1.gstreamer.dev)
GST_OUT=$(out_of gst_all_1.gstreamer.out)
GLIB_DEV=$(out_of glib.dev)
GLIB_OUT=$(out_of glib.out)

nix shell nixpkgs#gcc nixpkgs#patchelf -c bash -c "
    set -e
    gcc -O2 -Wall -o '$HERE/out/audioout-host' '$REPO/audioout.c' \
        -I$GST_DEV/include/gstreamer-1.0 \
        -I$GLIB_DEV/include/glib-2.0 \
        -I$GLIB_OUT/lib/glib-2.0/include \
        -ldl -lpthread
    # The nix gcc wrapper puts /usr/lib first in RUNPATH.  Where
    # /usr/lib/libc.so.6 is a compatibility shim to another glibc, that
    # shadows the build's own libc and the binary dies at startup with
    # __pointer_chk_guard / GLIBC_PRIVATE; put the matching glibc first.
    GLIBC_LIB=\$(dirname \$(gcc -print-file-name=libc.so.6))
    patchelf --set-rpath \"\$GLIBC_LIB:$GST_OUT/lib:$GLIB_OUT/lib\" \
        '$HERE/out/audioout-host'
"
echo "built: $HERE/out/audioout-host"
