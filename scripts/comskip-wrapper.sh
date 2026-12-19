#!/bin/bash
# Wrapper that runs comskip then immediately rebases any orphan sidecars
# (.edl, .txt, .log, .logo.txt) the run produced under the legacy `--<program>`
# stem so live playback gets the channel-prefixed files without waiting for
# the metadata_fixer 60s scan tick.
#
# Install:
#   mv /usr/local/bin/comskip /usr/local/bin/comskip.real
#   cp comskip-wrapper.sh /usr/local/bin/comskip && chmod +x /usr/local/bin/comskip

set -u

COMSKIP_REAL="${COMSKIP_REAL:-/usr/local/bin/comskip.real}"
METADATA_FIXER_DIR="${METADATA_FIXER_DIR:-/opt/scripts}"

recover_orphans() {
  python3 - <<PY 2>&1 || true
import sys
sys.path.insert(0, "$METADATA_FIXER_DIR")
try:
    from metadata_fixer import recover_orphan_sidecars
    n = recover_orphan_sidecars()
    if n:
        print(f"[comskip-wrapper] rebased {n} orphan sidecar(s)")
except Exception as e:
    print(f"[comskip-wrapper] orphan recovery failed: {e}", file=sys.stderr)
PY
}

# [mackid1993/snappier-server] GPU decoding for Comskip. Comskip decodes the
# whole recording, which is the heaviest thing this container does. When a GPU
# is passed in (see "GPU acceleration" in the README), decode on it:
#   Intel or AMD (/dev/dri): --vaapi  (VA-API; added to Comskip by this image's
#                            build, COMSKIP_VAAPI_DEVICE names the render node)
#   NVIDIA:                  --cuvid  (NVDEC)
# If a GPU run fails (exit code above 1; Comskip exits 1 when it finds no
# commercials), the run is repeated on the CPU, so a GPU problem never costs the
# .edl. A stream VA-API cannot decode falls back to the CPU inside Comskip.
GPU_LIB="${GPU_LIB:-/usr/local/lib/snappier/gpu.sh}"
# shellcheck source=/dev/null
[[ -r "$GPU_LIB" ]] && source "$GPU_LIB"

GPU_ARGS=""
case " $* " in
  *" --qsv "*|*" --cuvid "*|*" --vdpau "*|*" --dxva2 "*|*" --vaapi "*|*" --hwassist "*) ;;
  *)
    case "$(type -t gpu_vendor >/dev/null && gpu_vendor || echo none)" in
      intel|amd) GPU_ARGS="--vaapi --hwassist"
                 [[ -n "${COMSKIP_VAAPI_DEVICE:-}" ]] || { COMSKIP_VAAPI_DEVICE="$(gpu_node)"; export COMSKIP_VAAPI_DEVICE; } ;;
      nvidia)    GPU_ARGS="--cuvid --hwassist" ;;
    esac ;;
esac

# [mackid1993/snappier-server] Comskip's decoding threads. Comskip otherwise
# uses as many as it likes; a few are enough to scan a recording quickly, on the
# GPU or the CPU, without taking over the host. COMSKIP_THREADS in .env sets the
# number (default 4); 0 leaves it to Comskip. A --threads the server passes
# itself is kept.
COMSKIP_THREADS="${COMSKIP_THREADS:-4}"
THREAD_ARGS=()
case " $* " in
  *" --threads="*) ;;
  *) if [[ "$COMSKIP_THREADS" =~ ^[0-9]+$ && "$COMSKIP_THREADS" -gt 0 ]]; then
       THREAD_ARGS=("--threads=$COMSKIP_THREADS")
     fi ;;
esac

rc=0
if [[ -n "$GPU_ARGS" ]]; then
  echo "[comskip-wrapper] decoding on the GPU ($GPU_ARGS)"
  # shellcheck disable=SC2086
  "$COMSKIP_REAL" $GPU_ARGS "${THREAD_ARGS[@]}" "$@"
  rc=$?
  if [[ $rc -gt 1 ]]; then
    echo "[comskip-wrapper] GPU run failed (exit $rc), repeating on the CPU"
    "$COMSKIP_REAL" "${THREAD_ARGS[@]}" "$@"
    rc=$?
  fi
else
  "$COMSKIP_REAL" "${THREAD_ARGS[@]}" "$@"
  rc=$?
fi
recover_orphans
exit $rc
