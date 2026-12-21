#!/bin/bash
# [mackid1993/snappier-server] Test for the experimental recording stitcher (scripts/stitch.sh). Fails the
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
# Usage: stitch.test.sh [path to stitch.sh]

set -u
SCRIPT="${1:-/opt/scripts/stitch.sh}"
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

cut(){ # cut SRC PER-MILLE-FROM PER-MILLE-TO OUTBASE : the bytes between two TS packet boundaries, as .mkv
  local n=$(( $(stat -c %s "$1") / 188 ))
  dd if="$1" of="$4.ts" bs=188 skip=$(( n * $2 / 1000 )) count=$(( n * $3 / 1000 - n * $2 / 1000 )) 2>/dev/null
  "$FFMPEG" -nostdin -v error -y -i "$4.ts" -c copy "$4.mkv" </dev/null 2>/dev/null || fail "could not convert a test piece"
  rm -f "$4.ts"
}
scen(){ # scen NAME "from to suffix [src]"...
  local name=$1 d="$W/$1" spec a b suf srcf
  shift; mkdir -p "$d/metaData"; echo '[]' > "$d/schedules.json"
  for spec in "$@"; do
    read -r a b suf srcf <<< "${spec//_/ }"
    [[ "$suf" == - ]] && suf=""
    suf="${suf//\~/ }"
    cut "$W/${srcf:-src}.ts" "$a" "$b" "$d/$BASE$suf"
    echo "0 1 0" > "$d/$BASE$suf.edl"; echo x > "$d/$BASE$suf.txt"; echo x > "$d/$BASE$suf.logo.txt"
    echo "{\"programme_name\":\"x\"}" > "$d/metaData/$BASE$suf.ts.meta.json"
  done
}
scen overlap "0_600_-" "200_1000_.part2" "400_550_.part3" "650_1000_.part4"
scen chain "0_450_-" "300_750_.part2" "600_1000_.part3"
scen catchup "50_500_-" "300_700_.part2" "0_1000_~(catch-up)"
scen gap "0_300_-" "400_700_.part2" "800_1000_.part3"
scen dtsbad "0_600_-" "200_1000_.part2"
scen dtsmissing "0_600_-" "200_1000_.part2"
scen other "0_500_-" "400_1000_.part2" "300_600_.part3_other"
scen recent "0_600_-" "200_1000_.part2"
scen scheduled "0_600_-" "200_1000_.part2"
echo '[{"key": "11111111-2222-3333-4444-555555555555", "value": {}}]' > "$W/scheduled/schedules.json"

packets(){ "$STITCH_FFPROBE" -v error -select_streams v:0 -show_entries packet=size,data_hash -show_data_hash crc32 -of compact=p=0 "$1" </dev/null; }
strict_dts(){ # file stream-selector: DTS must strictly increase in packet order
  "$STITCH_FFPROBE" -v error -select_streams "$2" -show_entries packet=dts_time -of csv=p=0 "$1" </dev/null | awk '
    /^-?[0-9]+([.][0-9]+)?$/ { d = $1 + 0; if (n && d <= prev) { printf "packet %d DTS %.6f is not after %.6f\n", NR, d, prev; bad=1; exit } prev=d; n++ }
    END { if (!n) bad=1; exit bad }
  '
}
sums(){ (cd "$1" && find . -type f -print0 | sort -z | xargs -0 sha256sum); }
mkdir -p "$W/work"
run(){ bash "$SCRIPT" --dir "$1" --config /nonexistent --work "$W/work" --once "${@:2}" > "$W/log" 2>&1; }
"$FFMPEG" -nostdin -v error -y -i "$W/src.ts" -map 0:v:0 -map 0:a:0 -c copy "$W/src.mkv" </dev/null || fail "reference"
packets "$W/src.mkv" > "$W/src.pk"
# A dry run changes nothing.
before="$(sums "$W/overlap")"; run "$W/overlap" --dry-run
[[ "$(sums "$W/overlap")" == "$before" ]] || fail "a dry run changed files"
grep -q 'dry run: would write' "$W/log" || fail "the dry run did not plan anything: $(cat "$W/log")"

# Overlapping parts become the original stream.
for s in overlap chain catchup; do
  run "$W/$s"
  grep -q 'checked: .* video packets equal the plan' "$W/log" || fail "$s: not checked or not joined: $(cat "$W/log")"
  [[ "$(cd "$W/$s" && ls *.mkv)" == "$BASE.mkv" ]] || fail "$s: expected exactly one recording file, found: $(cd "$W/$s" && ls *.mkv | tr '\n' ' ')"
  packets "$W/$s/$BASE.mkv" > "$W/$s.pk"
  cmp -s "$W/$s.pk" "$W/src.pk" || fail "$s: the joined video is not the original stream ($(wc -l < "$W/$s.pk") packets, original $(wc -l < "$W/src.pk"))"
  dts_error="$(strict_dts "$W/$s/$BASE.mkv" v:0)" || fail "$s: non-increasing video DTS: $dts_error"
  dts_error="$(strict_dts "$W/$s/$BASE.mkv" a:0)" || fail "$s: non-increasing audio DTS: $dts_error"
  [[ -e "$W/$s/metaData/$BASE.ts.meta.json" ]] || fail "$s: the recording's own metadata was removed"
  [[ "$(ls "$W/$s/metaData" | wc -l)" == 1 ]] || fail "$s: metadata of removed parts is left: $(ls "$W/$s/metaData")"
  [[ ! -e "$W/$s/$BASE.edl" && ! -e "$W/$s/$BASE.part2.edl" && ! -e "$W/$s/$BASE.part2.logo.txt" ]] || fail "$s: old commercial marks are left"
  run "$W/$s"; grep -q '0 recording(s) split' "$W/log" || fail "$s: a second scan still found a split recording: $(cat "$W/log")"
done

# A candidate with duplicate decode timestamps must not replace or delete its source parts.
cat > "$W/ffprobe-dts-bad" <<'SH'
#!/bin/bash
if [[ " $* " == *"packet=dts_time"* && " $* " == *"v:0"* && " $* " == *"/joined.mkv"* ]]; then
  if [[ "${STITCH_TEST_DTS_MODE:-duplicate}" == missing ]]; then
    printf '%s\n' 0.000000 N/A 0.066000
  else
    printf '%s\n' 0.000000 0.033000 0.033000
  fi
  exit 0
fi
exec /usr/bin/ffprobe "$@"
SH
chmod +x "$W/ffprobe-dts-bad"
before="$(sums "$W/dtsbad")"
STITCH_FFPROBE="$W/ffprobe-dts-bad" run "$W/dtsbad"
grep -q 'video DTS is not strictly increasing' "$W/log" || fail "dtsbad: duplicate DTS was not rejected: $(cat "$W/log")"
[[ -e "$W/dtsbad/$BASE.mkv" && -e "$W/dtsbad/$BASE.part2.mkv" ]] || fail "dtsbad: source parts were replaced or deleted"
[[ "$(sums "$W/dtsbad")" == "$before" ]] || fail "dtsbad: source files changed"

before="$(sums "$W/dtsmissing")"
STITCH_TEST_DTS_MODE=missing STITCH_FFPROBE="$W/ffprobe-dts-bad" run "$W/dtsmissing"
grep -q 'has missing or invalid DTS' "$W/log" || fail "dtsmissing: missing DTS was not rejected: $(cat "$W/log")"
[[ -e "$W/dtsmissing/$BASE.mkv" && -e "$W/dtsmissing/$BASE.part2.mkv" ]] || fail "dtsmissing: source parts were replaced or deleted"
[[ "$(sums "$W/dtsmissing")" == "$before" ]] || fail "dtsmissing: source files changed"

# Parts with no overlap are joined end to end. (A server that never scheduled anything has no schedules.json.)
rm -f "$W/gap/schedules.json"
run "$W/gap"
grep -q 'checked: .* video packets equal the plan' "$W/log" || fail "gap: not joined: $(cat "$W/log")"
[[ "$(ls "$W/gap"/*.mkv | wc -l)" == 1 ]] || fail "gap: more than one recording file left"
dts_error="$(strict_dts "$W/gap/$BASE.mkv" v:0)" || fail "gap: non-increasing video DTS: $dts_error"
dts_error="$(strict_dts "$W/gap/$BASE.mkv" a:0)" || fail "gap: non-increasing audio DTS: $dts_error"
n="$(packets "$W/gap/$BASE.mkv" | wc -l)"; [[ $n -gt 1000 && $n -lt $(wc -l < "$W/src.pk") ]] || fail "gap: a joined file of $n packets is not between parts and whole"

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
