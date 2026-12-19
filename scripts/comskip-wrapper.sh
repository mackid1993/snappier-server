#!/bin/bash
# [mackid1993/snappier-server] Comskip wrapper: Snappier Server runs this as its
# Comskip (comskip_path). It sets the thread count, then runs the real Comskip
# (comskip.real) in its place.
#
# Comskip decodes on the CPU. On a GPU the decode is moved but the analysis,
# which is most of Comskip's work, stays on the CPU, and every frame has to be
# copied back: the same CPU work per frame, only slower.

set -u

COMSKIP_REAL="${COMSKIP_REAL:-/usr/local/bin/comskip.real}"

# Comskip's threads. Comskip otherwise uses as many as it likes; a few are
# enough to scan a recording quickly without taking over the host.
# COMSKIP_THREADS in .env sets the number (default 4); 0 leaves it to Comskip.
# A --threads the server passes itself is kept.
COMSKIP_THREADS="${COMSKIP_THREADS:-4}"
THREAD_ARGS=()
case " $* " in
  *" --threads="*) ;;
  *) if [[ "$COMSKIP_THREADS" =~ ^[0-9]+$ && "$COMSKIP_THREADS" -gt 0 ]]; then
       THREAD_ARGS=("--threads=$COMSKIP_THREADS")
     fi ;;
esac

# Comskip replaces this wrapper (exec) and keeps its process id, so a stop
# signal from the server reaches Comskip itself.
exec "$COMSKIP_REAL" "${THREAD_ARGS[@]}" "$@"
