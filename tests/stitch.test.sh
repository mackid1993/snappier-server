#!/bin/bash
# [mackid1993/snappier-server] Test for the experimental recording stitcher (scripts/stitch.py). Fails the
# image build unless, on real H.264/AAC made with this image's FFmpeg and cut at TS packet
# boundaries the way a dropped or restarted recording is:
#   - parts that overlap (several at once, chained, or inside a catch-up copy) become ONE file whose
#     video packets equal the original stream, packet for packet;
#   - parts that do not overlap are joined end to end into one file that passed its own check;
#   - a part of another stream, a recording that is still scheduled or was written a moment ago, and a
#     dry run change nothing at all (every file keeps its checksum);
#   - the recording's own metadata stays, the removed parts' metadata and commercial marks go;
#   - a second run finds nothing left to do.
#
# Usage: stitch.test.sh [path to stitch.py]

set -u
SCRIPT="${1:-/opt/scripts/stitch.py}"
FFMPEG="${STITCH_FFMPEG:-/usr/bin/ffmpeg.real}"
export STITCH_FFMPEG="$FFMPEG" STITCH_FFPROBE="${STITCH_FFPROBE:-/usr/bin/ffprobe}"
export STITCH_REMUX="${STITCH_REMUX:-$FFMPEG}" STITCH_MIN_QUIET=0
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
fail(){ echo "stitch test FAILED: $*" >&2; exit 1; }
BASE="Chan--Show--20261220T200000-0500--20261220T210000-0500--11111111-2222-3333-4444-555555555555"

mk(){ # mk SEED SIZE OUT.ts : 48 s of noisy H.264 with B-frames and AAC
  "$FFMPEG" -nostdin -hide_banner -loglevel error -y -f lavfi -i "testsrc2=size=$2:rate=30000/1001,noise=alls=25:allf=t:all_seed=$1" \
    -f lavfi -i "sine=frequency=$((300 + $1)):sample_rate=48000" -t 48 -c:v libx264 -preset ultrafast -bf 2 -g 60 -keyint_min 30 \
    -b:v 900k -c:a aac -b:a 96k -ac 2 -f mpegts "$3" || fail "could not make the test stream"
}
mk 7 480x270 "$W/src.ts"; mk 99 320x180 "$W/other.ts"
python3 - "$W" <<'EOF' || fail "fixture script"
import os, subprocess, sys, json
W = sys.argv[1]
BASE = "Chan--Show--20261220T200000-0500--20261220T210000-0500--11111111-2222-3333-4444-555555555555"
FF = os.environ["STITCH_FFMPEG"]
def cut(data, a, b, path):
    n = len(data) // 188
    open(path + ".ts", "wb").write(data[int(n * a) * 188:int(n * b) * 188])
    r = subprocess.run([FF, "-nostdin", "-v", "error", "-y", "-i", path + ".ts", "-c", "copy", path + ".mkv"],
                       stdin=subprocess.DEVNULL, capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    os.unlink(path + ".ts")
src, other = (open(os.path.join(W, f), "rb").read() for f in ("src.ts", "other.ts"))
def scen(name, parts, data=src, bad=None):
    d = os.path.join(W, name); os.makedirs(os.path.join(d, "metaData"))
    json.dump([], open(os.path.join(d, "schedules.json"), "w"))
    for a, b, suf in parts:
        cut(other if suf == bad else data, a, b, os.path.join(d, BASE + suf))
        stem = BASE + suf
        open(os.path.join(d, stem + ".edl"), "w").write("0 1 0\n"); open(os.path.join(d, stem + ".txt"), "w").write("x\n"); open(os.path.join(d, stem + ".logo.txt"), "w").write("x\n")
        open(os.path.join(d, "metaData", stem + ".ts.meta.json"), "w").write('{"programme_name":"%s"}' % (suf or "base"))
scen("overlap", [(0, .6, ""), (.2, 1, ".part2"), (.4, .55, ".part3"), (.65, 1, ".part4")])
scen("chain", [(0, .45, ""), (.3, .75, ".part2"), (.6, 1, ".part3")])
scen("catchup", [(.05, .5, ""), (.3, .7, ".part2"), (0, 1, " (catch-up)")])
scen("gap", [(0, .3, ""), (.4, .7, ".part2"), (.8, 1, ".part3")])
scen("other", [(0, .5, ""), (.4, 1, ".part2"), (.3, .6, ".part3")], bad=".part3")
for n in ("recent", "scheduled"):
    scen(n, [(0, .6, ""), (.2, 1, ".part2")])
json.dump([{"key": "11111111-2222-3333-4444-555555555555", "value": {}}], open(os.path.join(W, "scheduled", "schedules.json"), "w"))
EOF

packets(){ "$STITCH_FFPROBE" -v error -select_streams v:0 -show_entries packet=size,data_hash -show_data_hash crc32 -of compact=p=0 "$1" </dev/null; }
sums(){ (cd "$1" && find . -type f ! -name '.lock' -print0 | sort -z | xargs -0 sha256sum); }
run(){ python3 "$SCRIPT" --dir "$1" --config /nonexistent --work "$W/work" --once "${@:2}" > "$W/log" 2>&1; }
mkdir -p "$W/work"
"$FFMPEG" -nostdin -v error -y -i "$W/src.ts" -map 0:v:0 -map 0:a:0 -c copy "$W/src.mkv" || fail "reference"
packets "$W/src.mkv" > "$W/src.pk"

# A dry run changes nothing.
before="$(sums "$W/overlap")"; run "$W/overlap" --dry-run
[[ "$(sums "$W/overlap")" == "$before" ]] || fail "a dry run changed files"
grep -q 'dry run: would write' "$W/log" || fail "the dry run did not plan anything: $(cat "$W/log")"

# Overlapping parts become the original stream.
for s in overlap chain catchup; do
  run "$W/$s" || fail "$s: the run failed"
  grep -q 'checked: .* video packets equal the plan' "$W/log" || fail "$s: not checked or not joined: $(cat "$W/log")"
  [[ "$(cd "$W/$s" && ls *.mkv)" == "$BASE.mkv" ]] || fail "$s: expected exactly one recording file, found: $(cd "$W/$s" && ls *.mkv | tr '\n' ' ')"
  packets "$W/$s/$BASE.mkv" > "$W/$s.pk"
  cmp -s "$W/$s.pk" "$W/src.pk" || fail "$s: the joined video is not the original stream ($(wc -l < "$W/$s.pk") packets, original $(wc -l < "$W/src.pk"))"
  [[ -e "$W/$s/metaData/$BASE.ts.meta.json" ]] || fail "$s: the recording's own metadata was removed"
  [[ "$(ls "$W/$s/metaData" | wc -l)" == 1 ]] || fail "$s: metadata of removed parts is left: $(ls "$W/$s/metaData")"
  [[ ! -e "$W/$s/$BASE.edl" && ! -e "$W/$s/$BASE.part2.edl" && ! -e "$W/$s/$BASE.part2.logo.txt" ]] || fail "$s: old commercial marks are left"
  [[ -d "$W/$s/.stitch" ]] && fail "$s: leftovers in the recordings folder"
  # again: nothing to do
  run "$W/$s"; grep -q '0 recording(s) split' "$W/log" || fail "$s: a second scan still found a split recording: $(cat "$W/log")"
done

# Parts with no overlap are joined end to end. (A server that never scheduled anything has no schedules.json.)
rm -f "$W/gap/schedules.json"
run "$W/gap"
grep -q 'checked: .* video packets equal the plan' "$W/log" || fail "gap: not joined: $(cat "$W/log")"
[[ "$(ls "$W/gap"/*.mkv | wc -l)" == 1 ]] || fail "gap: more than one recording file left"
n="$(wc -l < <(packets "$W/gap/$BASE.mkv"))"; [[ $n -gt 1000 && $n -lt $(wc -l < "$W/src.pk") ]] || fail "gap: a joined file of $n packets is not between parts and whole"

# Left exactly as they are.
for s in other recent scheduled; do
  before="$(sums "$W/$s")"
  if [[ $s == recent ]]; then STITCH_MIN_QUIET=3600 run "$W/$s"; else run "$W/$s"; fi
  cp "$W/log" "$W/log.$s"
  [[ "$(sums "$W/$s")" == "$before" || $s == other ]] || fail "$s: files changed: $(cat "$W/log")"
done
# "other": a part whose streams differ (another size) is untouched; the two that belong together are joined
[[ -e "$W/other/$BASE.part3.mkv" ]] || fail "other: a part with different streams was removed or merged"
grep -q 'left alone: .*part3.*its streams differ' "$W/log.other" || fail "other: the different part was not reported: $(cat "$W/log.other")"
grep -q 'still scheduled' "$W/log.scheduled" || fail "scheduled: not reported"
grep -q 'written .* s ago' "$W/log.recent" || fail "recent: not reported: $(cat "$W/log.recent")"

echo "stitch test passed: overlapping, chained and catch-up parts equal the original stream; parts without overlap joined and checked; other streams, running, recent and dry-run left untouched; metadata and marks handled; second scan finds nothing"
