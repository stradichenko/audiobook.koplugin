#!/bin/sh
# Chotu pipeline bench, run on the test Kobo with the staged binaries.
#
#   sh bench-pipeline.sh [server] [model] [voice]
#
# Defaults to /tmp/chotu-opt. Prints the server's timing JSON (CHOTU_TIMING)
# for three pipelined and three sequential runs of one multi-clause sentence.
# Stops btservice while measuring, as dev/snt-bench.sh does, and resumes it
# on exit.

BIN=${1:-/tmp/chotu-opt/chotu_server}
MODEL=${2:-/tmp/chotu-opt/chotu_model.bin}
VOICE=${3:-/tmp/chotu-opt/af_heart.bin}
TEXT="The little button broke, and the old machine stopped in the middle of the night. Nobody heard it, and by morning the snow had covered every track. She read the letter twice, then folded it and put it in her coat pocket. The train was late again, so they waited under the awning and watched the rain."

if [ ! -x "$BIN" ] || [ ! -f "$MODEL" ] || [ ! -f "$VOICE" ]; then
    echo "missing binary, model or voice" >&2
    exit 2
fi

BT=""
if command -v pidof >/dev/null 2>&1; then
    BT=$(pidof btservice 2>/dev/null)
fi
if [ -n "$BT" ]; then
    kill -STOP $BT 2>/dev/null
    trap 'kill -CONT '"$BT"' 2>/dev/null' EXIT INT TERM
fi

for mode in 1 0; do
    for i in 1 2 3; do
        printf '{"input":"%s","output":"/tmp/bench-%s-%s.wav"}\n' "$TEXT" "$mode" "$i" |
            CHOTU_PIPELINE=$mode CHOTU_TIMING=1 \
            "$BIN" --model "$MODEL" --voice "$VOICE" --chunk 8 >/dev/null
    done
done
