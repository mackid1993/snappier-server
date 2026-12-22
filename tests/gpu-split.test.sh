#!/bin/bash
# [mackid1993/snappier-server] Regression test for the GPU split. Runs the real
# FFmpeg and Comskip wrappers against stand-ins with each vendor forced through
# SNAPPIER_GPU, and fails the image build unless:
#   FFmpeg video encodes go to Quick Sync (Intel), VA-API (AMD) or NVENC (NVIDIA)
#   with x264-only options translated, and copies, CPU-only hosts and
#   -filter_complex commands are left alone;
#   Comskip decodes with --qsv on Intel and --cuvid on NVIDIA (CPU on AMD), retrying on the CPU.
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
# A remux starts only once ffprobe has described its input.
printf '#!/bin/bash\necho 0,h264,video\n' > "$WORK/fake-probe"
chmod +x "$WORK/fake-probe"

ff() {  # vendor, ffmpeg args...  -> prints the command the wrapper ran
  local v="$1"; shift
  : > "$WORK/call"
  SNAPPIER_GPU="$v" SNAPPIER_GPU_NODE=/dev/dri/renderD128 SNAPPIER_QSV_OK="${QSV_OK:-1}" SNAPPIER_ENC_OK="${ENC_OK:-1}" bash -c \
    'source "$1"; set +e; FFMPEG_REAL="$2"; FFPROBE="$3/fake-probe"; LOG_FILE="$3/log"; shift 3; main "$@"' \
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

c=$(ff none -reconnect 1 -timeout 10000000 -i http://127.0.0.1:9/x.ts -c copy out.ts)
has "$c" "-reconnect 1 -timeout 10000000 -i http://127.0.0.1:9/x.ts -c copy out.ts" "server's network options passed as they are"
hasnt "$c" "-reconnect_on_http_error" "no retrying added on HTTP errors"; hasnt "$c" "-rw_timeout" "no timeouts added"

# (The stand-in writes no output, so every remux attempt fails and the last one, C, shows.)
c=$(ff intel -i in.ts -map 0 -c copy out.mkv)
has "$c" "-c:v copy" "copy"; hasnt "$c" "_qsv" "copy"

c=$(ff none "${ENC[@]}")
has "$c" "-c:v libx264" "no GPU"

c=$(ff intel -i in.mkv -filter_complex "[0:v]scale=640:360[v]" -map "[v]" -c:v libx264 out.mp4)
has "$c" "-c:v libx264" "filter_complex"

c=$(QSV_OK=0 ENC_OK=0 ff intel "${ENC[@]}")
has "$c" "-c:v libx264" "intel GPU that cannot encode stays on the CPU"; hasnt "$c" "_vaapi" "intel CPU fallback"

c=$(ENC_OK=0 ff nvidia "${ENC[@]}")
has "$c" "-c:v libx264" "nvidia that cannot encode stays on the CPU"

c=$(QSV_OK=0 ff intel "${ENC[@]}")
has "$c" "-c:v h264_vaapi" "intel without Quick Sync falls back to VA-API"; has "$c" "-vaapi_device" "intel fallback"

c=$(ff nvidia -c:v h264 -i http://127.0.0.1:9/x.ts -c copy out.ts)
has "$c" "-c:v h264 -i" "input-side -c:v (decoder) untouched"; hasnt "$c" "nvenc" "input-side -c:v"

c=$(ff intel -c:v h264 -i in.ts -map 0 -c copy out.mkv)
hasnt "$c" "_qsv" "input-side -c:v on a remux"

c=$(ff amd -i in.mkv -vf scale=640:360 -c:v libx264 a.mp4 -vf scale=320:180 -c:v libx264 b.mp4)
hasnt "$c" "vaapi" "amd with two encoded outputs stays on the CPU"

c=$(ff amd -i in.mkv -c:v libx264 -profile:v baseline out.mp4)
has "$c" "-profile:v constrained_baseline" "amd baseline profile"

printf '#!/bin/bash\necho "$*" > "%s/cs"\nexit 0\n' "$WORK" > "$WORK/fake-cs"
chmod +x "$WORK/fake-cs"
cs() { : > "$WORK/cs"; SNAPPIER_GPU="$1" SNAPPIER_GPU_NODE=/dev/dri/renderD128 COMSKIP_REAL="$WORK/fake-cs" \
       "$CSW" --ini=x a.mkv > /dev/null 2>&1; cat "$WORK/cs"; }
c=$(cs intel);  has "$c" "--qsv --hwassist" "comskip intel (Quick Sync)"
c=$(cs nvidia); has "$c" "--cuvid --hwassist" "comskip nvidia (NVDEC)"
c=$(cs amd);    hasnt "$c" "--hwassist" "comskip amd (CPU)"
c=$(cs none);   hasnt "$c" "--hwassist" "comskip none (CPU)"

# A failed GPU run is repeated on the CPU.
printf '#!/bin/bash\necho "$*" >> "%s/csr"\ncase " $* " in *" --qsv "*) exit 255 ;; esac\nexit 0\n' "$WORK" > "$WORK/fail-cs"
chmod +x "$WORK/fail-cs"; : > "$WORK/csr"
SNAPPIER_GPU=intel COMSKIP_REAL="$WORK/fail-cs" "$CSW" --ini=x r.mkv > /dev/null 2>&1; rc=$?
[[ $rc -eq 0 && $(wc -l < "$WORK/csr") -eq 2 ]] && ! tail -1 "$WORK/csr" | grep -q -- --qsv || fail "a failed GPU run was not repeated on the CPU: $(cat "$WORK/csr")"

# A stopped Comskip wrapper takes its Comskip with it.
printf '#!/bin/bash\nsleep 30\n' > "$WORK/slow-cs"; chmod +x "$WORK/slow-cs"
SNAPPIER_GPU=none COMSKIP_REAL="$WORK/slow-cs" "$CSW" --ini=x stop-test.mkv > /dev/null 2>&1 &
wp=$!; sleep 1
kill -TERM "$wp"; wait "$wp" 2>/dev/null; sleep 1
if pgrep -f "slow-cs.*stop-test.mkv" > /dev/null; then pkill -f "slow-cs.*stop-test.mkv"; fail "comskip kept running after its wrapper was stopped"; fi

echo "gpu-split test passed: Quick Sync/VA-API/NVENC encodes, copies, decoders and CPU-only untouched, Intel VA-API fallback, CPU fallback, Comskip Quick Sync/NVDEC with CPU retry, stop passed on"
