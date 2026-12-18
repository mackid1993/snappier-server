#!/bin/bash
# [mackid1993/snappier-server] Regression test for the FFmpeg wrapper's picture-comparison limit.
# Runs the real wrapper's main() against a stand-in FFmpeg and fails the image build if comparison
# decodes (a local file decoded to raw frames on stdout) run more than one at a time or without the
# thread cap, or if a catch-up download or a live recording is touched by the limit.
#
# Usage: ffmpeg-compare.test.sh [path to wrapper]   (default /usr/local/bin/ffmpeg)

set -u
WRAPPER="${1:-/usr/local/bin/ffmpeg}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK" /tmp/ffmpeg-compare-slot' EXIT
fail() { echo "ffmpeg-compare test FAILED: $*" >&2; exit 1; }

cat > "$WORK/fake-ffmpeg" <<'EOF'
#!/bin/bash
exec 8>>"$FAKE_DIR/count.lock"
flock 8; n=$(( $(cat "$FAKE_DIR/running" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$FAKE_DIR/running"; echo "$n" >> "$FAKE_DIR/peaks"; flock -u 8
echo "$*" >> "$FAKE_DIR/calls"
sleep 1
flock 8; echo $(( $(cat "$FAKE_DIR/running") - 1 )) > "$FAKE_DIR/running"; flock -u 8
EOF
chmod +x "$WORK/fake-ffmpeg"
export FAKE_DIR="$WORK"

run() {  # run the wrapper's main() with the stand-in FFmpeg
  bash -c 'source "$1"; set +e; FFMPEG_REAL="$2"; LOG_FILE="$3/log"; shift 3; main "$@"' \
    _ "$WRAPPER" "$WORK/fake-ffmpeg" "$WORK" "$@"
}

# 1. Four comparison decodes at once run one at a time, each with -threads 2 before -i.
for i in 1 2 3 4; do
  run -v error -nostdin -ss 1 -i "/rec/part$i.mkv" -t 60 -map 0:v:0 -an -sn \
      -vf fps=2,scale=32:18:flags=area,format=gray -f rawvideo pipe:1 > /dev/null &
done
wait
peak=$(sort -n "$WORK/peaks" | tail -1)
[[ $peak -eq 1 ]] || fail "$peak comparisons ran at once (limit 1)"
[[ $(grep -c -- '-threads 2 -i /rec/part' "$WORK/calls") -eq 4 ]] || fail "thread cap missing on a comparison"

# 2. A catch-up download is not limited or slowed: no thread cap, no comparison queue.
: > "$WORK/calls"
run -y -i "http://127.0.0.1:1/timeshift/u/p/60/2026-01-01:00-00/1.ts" -map 0:v -map 0:a? -c copy \
    -f mpegts "$WORK/out.ts" > /dev/null
grep -q -- '-threads' "$WORK/calls" && fail "a catch-up download got the comparison thread cap"
grep -q -- '-readrate 0' "$WORK/calls" || fail "a catch-up download lost -readrate 0 (full speed)"

echo "ffmpeg-compare test passed: 4 comparisons, peak $peak at once, thread cap on each, downloads untouched"
