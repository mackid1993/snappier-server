#!/bin/bash
# [mackid1993/snappier-server] Regression test for the GPU split. Runs the real
# FFmpeg and Comskip wrappers against stand-ins with each vendor forced through
# SNAPPIER_GPU, and fails the image build unless:
#   FFmpeg video encodes go to Quick Sync (Intel), VA-API (AMD) or NVENC (NVIDIA)
#   with x264-only options translated, and copies, CPU-only hosts and
#   -filter_complex commands are left alone;
#   Comskip decodes with --vaapi on Intel and AMD and --cuvid on NVIDIA.
#
# Usage: gpu-split.test.sh [ffmpeg wrapper] [comskip wrapper]

set -u
FFW="${1:-/usr/local/bin/ffmpeg}"
CSW="${2:-/usr/local/bin/comskip}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fail() { echo "gpu-split test FAILED: $*" >&2; exit 1; }

printf '#!/bin/bash\necho "$*" > "%s/call"\n' "$WORK" > "$WORK/fake"
chmod +x "$WORK/fake"

ff() {  # vendor, ffmpeg args...  -> prints the command the wrapper ran
  local v="$1"; shift
  : > "$WORK/call"
  SNAPPIER_GPU="$v" SNAPPIER_GPU_NODE=/dev/dri/renderD128 bash -c \
    'source "$1"; set +e; FFMPEG_REAL="$2"; LOG_FILE="$3/log"; shift 3; main "$@"' \
    _ "$FFW" "$WORK/fake" "$WORK" "$@" > /dev/null 2>&1
  cat "$WORK/call"
}
has()  { [[ " $1 " == *" $2 "* ]] || fail "$3: expected '$2' in: $1"; }
hasnt(){ [[ " $1 " != *" $2 "* ]] || fail "$3: did not expect '$2' in: $1"; }

ENC=(-i in.mkv -c:v libx264 -preset ultrafast -crf 23 -tune zerolatency -pix_fmt yuv420p -c:a aac out.mp4)

c=$(ff intel "${ENC[@]}")
has "$c" "-c:v h264_qsv" intel; has "$c" "-global_quality 23" intel; has "$c" "-preset veryfast" intel
has "$c" "-pix_fmt nv12" intel; hasnt "$c" "-tune" intel; has "$c" "-c:a aac" intel

c=$(ff nvidia "${ENC[@]}")
has "$c" "-c:v h264_nvenc" nvidia; has "$c" "-cq 23" nvidia; hasnt "$c" "-preset" nvidia
has "$c" "-pix_fmt yuv420p" nvidia; hasnt "$c" "-tune" nvidia

c=$(ff amd "${ENC[@]}")
has "$c" "-vaapi_device /dev/dri/renderD128 -i in.mkv" amd; has "$c" "-c:v h264_vaapi" amd
has "$c" "-qp 23" amd; has "$c" "-vf format=nv12,hwupload" amd; hasnt "$c" "-pix_fmt" amd

c=$(ff amd -i in.mkv -vf scale=1280:720 -c:v libx265 out.mkv)
has "$c" "-vf scale=1280:720,format=nv12,hwupload" "amd with -vf"; has "$c" "-c:v hevc_vaapi" "amd hevc"

c=$(ff intel -i in.ts -map 0 -c copy out.mkv)
has "$c" "-c copy" "copy"; hasnt "$c" "_qsv" "copy"

c=$(ff none "${ENC[@]}")
has "$c" "-c:v libx264" "no GPU"

c=$(ff intel -i in.mkv -filter_complex "[0:v]scale=640:360[v]" -map "[v]" -c:v libx264 out.mp4)
has "$c" "-c:v libx264" "filter_complex"

printf '#!/bin/bash\necho "$*" > "%s/cs"\nexit 0\n' "$WORK" > "$WORK/fake-cs"
chmod +x "$WORK/fake-cs"
cs() { : > "$WORK/cs"; SNAPPIER_GPU="$1" SNAPPIER_GPU_NODE=/dev/dri/renderD128 COMSKIP_REAL="$WORK/fake-cs" \
       METADATA_FIXER_DIR=/nonexistent "$CSW" --ini=x a.mkv > /dev/null 2>&1; cat "$WORK/cs"; }
c=$(cs intel);  has "$c" "--vaapi --hwassist" "comskip intel"
c=$(cs amd);    has "$c" "--vaapi --hwassist" "comskip amd"
c=$(cs nvidia); has "$c" "--cuvid --hwassist" "comskip nvidia"
c=$(cs none);   hasnt "$c" "--hwassist" "comskip none"

echo "gpu-split test passed: Quick Sync/VA-API/NVENC encodes, copies and CPU-only untouched, Comskip VA-API/NVDEC"
