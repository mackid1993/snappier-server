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
export STITCH_REMUX="${STITCH_REMUX:-$FFMPEG}" STITCH_MIN_QUIET=0 STITCH_GAP_QUIET=0
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
fail(){ echo "stitch test FAILED: $*" >&2; exit 1; }
BASE="Chan--Show--20261220T200000-0500--20261220T210000-0500--11111111-2222-3333-4444-555555555555"

mk(){ # mk SEED SIZE OUT.ts : 48 s of noisy H.264 with B-frames and AAC
  "$FFMPEG" -nostdin -hide_banner -loglevel error -y -f lavfi -i "testsrc2=size=$2:rate=30000/1001,noise=alls=25:allf=t:all_seed=$1" \
    -f lavfi -i "anoisesrc=r=48000:seed=$1:a=0.3" -t 48 -c:v libx264 -preset ultrafast -bf 2 -g 60 -keyint_min 30 \
    -b:v 900k -c:a aac -b:a 96k -ac 2 -f mpegts "$3" || fail "could not make the test stream"
}
mk 7 480x270 "$W/src.ts"; mk 99 320x180 "$W/other.ts"

mk_multi(){ # two AAC tracks: a safe stitcher must refuse rather than silently discard one
  "$FFMPEG" -nostdin -hide_banner -loglevel error -y -f lavfi -i "testsrc2=size=320x180:rate=30000/1001,noise=alls=20:allf=t:all_seed=31" \
    -f lavfi -i "sine=frequency=431:sample_rate=48000" -f lavfi -i "sine=frequency=733:sample_rate=48000" -t 48 \
    -map 0:v:0 -map 1:a:0 -map 2:a:0 -c:v libx264 -preset ultrafast -bf 2 -g 60 -keyint_min 30 \
    -b:v 900k -c:a aac -b:a 96k -ac 2 -f mpegts "$1" || fail "could not make the multi-audio test stream"
}
mk_multi "$W/multi.ts"
cut(){ # cut SRC PER-MILLE-FROM PER-MILLE-TO OUTBASE : the bytes between two TS packet boundaries, as .mkv
  local n=$(( $(stat -c %s "$1") / 188 ))
  dd if="$1" of="$4.ts" bs=188 skip=$(( n * $2 / 1000 )) count=$(( n * $3 / 1000 - n * $2 / 1000 )) 2>/dev/null
  "$FFMPEG" -nostdin -v error -y -i "$4.ts" -map 0 -c copy "$4.mkv" </dev/null 2>/dev/null || fail "could not convert the test piece $4"
  rm -f "$4.ts"
}
rawcut(){ # cut SRC PER-MILLE-FROM PER-MILLE-TO OUT.ts : raw TS bytes on 188-byte packet boundaries
  local n=$(( $(stat -c %s "$1") / 188 ))
  dd if="$1" of="$4" bs=188 skip=$(( n * $2 / 1000 )) count=$(( n * $3 / 1000 - n * $2 / 1000 )) 2>/dev/null
}
meta(){ # meta NAME PIECE-SUFFIX PER-MILLE : the piece's metadata, with the time the server started writing it
  mkdir -p "$W/$1/metaData"
  printf '{"programme_name":"x","recorded_from":"%s.123Z"}
' "$(date -u -d "@$(( 1797814800 + $3 * 48 / 1000 ))" +%FT%T)" > "$W/$1/metaData/$BASE$2.ts.meta.json"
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
    meta "$name" "$suf" "$a"
  done
}
scen overlap "0_600_-" "200_1000_.part2" "400_550_.part3" "650_1000_.part4"
scen chain "0_450_-" "300_750_.part2" "600_1000_.part3"
scen catchup "50_500_-" "300_700_.part2" "0_1000_~(catch-up)"
scen basecovers "0_1000_-" "300_600_.part2"
scen movefail "0_600_-" "200_1000_.part2"
scen rmfail "0_600_-" "200_1000_.part2"
scen remuxbusy "0_600_-" "200_1000_.part2"
scen remuxreplace "0_600_-" "200_1000_.part2"
scen partialmove "0_600_-" "200_1000_.part2"
scen stagedcommit "0_600_-" "200_1000_.part2"
scen stagefail "0_600_-" "200_1000_.part2"
scen metadata "0_450_-" "300_750_.part2" "600_1000_.part3"
scen multiaudio "0_600_-_multi" "200_1000_.part2_multi"
scen metafail "0_450_-" "300_750_.part2" "600_1000_.part3"
scen gap "0_300_-" "400_700_.part2" "800_1000_.part3"
scen tsconvert "0_1000_-" "200_600_.part2"
scen tscorruptaudio "0_1000_-" "200_600_.part2"
scen tsdropaudio "0_1000_-" "200_600_.part2"
scen tsdropvideo "0_1000_-" "200_600_.part2"
for s in tsconvert tscorruptaudio tsdropaudio; do
  rm -f "$W/$s/$BASE.mkv" "$W/$s/$BASE.part2.mkv"
  cp "$W/src.ts" "$W/$s/$BASE.ts"
  cp "$W/src.ts" "$W/$s/$BASE.part2.ts"
done
"$FFMPEG" -nostdin -v error -y -i "$W/src.ts" -map 0:v:0 -c:v copy -an -f mpegts "$W/video-only.ts"
rm -f "$W/tsdropvideo/$BASE.mkv" "$W/tsdropvideo/$BASE.part2.mkv"
cp "$W/video-only.ts" "$W/tsdropvideo/$BASE.ts"
cp "$W/video-only.ts" "$W/tsdropvideo/$BASE.part2.ts"
scen dtsbad "0_600_-" "200_1000_.part2"
scen dtsmissing "0_600_-" "200_1000_.part2"
scen workpreserve "0_600_-" "200_1000_.part2"
scen other "0_500_-" "400_1000_.part2" "300_600_.part3_other"
scen recent "0_600_-" "200_1000_.part2"
scen scheduled "0_600_-" "200_1000_.part2"
scen badschedule "0_600_-" "200_1000_.part2"
scen brokenschedule "0_600_-" "200_1000_.part2"
scen dfbad "0_600_-" "200_1000_.part2"
scen dfconvertbad "0_600_-" "200_1000_.part2"
scen schedulerace "0_600_-" "200_1000_.part2"
scen schedstage "0_600_-" "200_1000_.part2"
scen sourcestage "0_600_-" "200_1000_.part2"
scen sourcerace "0_600_-" "200_1000_.part2"
scen truncatedprobe "0_600_-" "200_1000_.part2"
scen audiobad "0_600_-" "200_1000_.part2"
echo '{"not-a-uuid": {}}' > "$W/badschedule/schedules.json"
rm -f "$W/brokenschedule/schedules.json"
ln -s "$W/does-not-exist.json" "$W/brokenschedule/schedules.json"
echo '[{"key": "11111111-2222-3333-4444-555555555555", "value": {}}]' > "$W/scheduled/schedules.json"
rm -f "$W/dfconvertbad/$BASE.mkv"
cp "$W/src.ts" "$W/dfconvertbad/$BASE.ts"

packets(){ "$STITCH_FFPROBE" -v error -select_streams v:0 -show_entries packet=size,data_hash -show_data_hash crc32 -of compact=p=0 "$1" </dev/null; }
audio_packets(){ # file -> size:crc token per audio packet
  "$STITCH_FFPROBE" -v error -select_streams a:0 -show_entries packet=size,data_hash -show_data_hash crc32 -of compact=p=0 "$1" </dev/null | awk -F'|' '
    { size=""; h=""; for (i=1;i<=NF;i++) { k=$i; sub(/=.*/,"",k); v=substr($i,length(k)+2); if(k=="size") size=v; else if(k=="data_hash") h=v }
      if (size != "" && h != "") { sub(/^CRC32:/,"",h); print size ":" h } }'
}
strict_dts(){ # file stream-selector: DTS must strictly increase in packet order (these fixtures have no rounding)
  "$STITCH_FFPROBE" -v error -select_streams "$2" -show_entries packet=dts_time -of csv=p=0 "$1" </dev/null | awk '
    /^-?[0-9]+([.][0-9]+)?$/ { d = $1 + 0; if (n && d <= prev) { printf "packet %d DTS %.6f is not after %.6f\n", NR, d, prev; bad=1; exit } prev=d; n++ }
    END { if (!n) bad=1; exit bad }
  '
}
sums(){ (cd "$1" && find . -type f -print0 | sort -z | xargs -0 sha256sum); }
sums_without_lock(){ (cd "$1" && find . -type f ! -name '\.stitch.lock' -print0 | sort -z | xargs -0 sha256sum); }
mkdir -p "$W/work"
run(){ bash "$SCRIPT" --dir "$1" --config /nonexistent --work "$W/work" --once "${@:2}" > "$W/log" 2>&1; }
"$FFMPEG" -nostdin -v error -y -i "$W/src.ts" -map 0:v:0 -map 0:a:0 -c copy "$W/src.mkv" </dev/null || fail "reference"
packets "$W/src.mkv" > "$W/src.pk"
audio_packets "$W/src.mkv" > "$W/src.audio.pk"
# A dry run changes nothing.
before="$(sums "$W/overlap")"; run "$W/overlap" --dry-run
[[ "$(sums "$W/overlap")" == "$before" ]] || fail "a dry run changed files"
grep -q 'dry run: would write' "$W/log" || fail "the dry run did not plan anything: $(cat "$W/log")"

# An active server remux has a hidden PID-named temporary beside its final .mkv; leave the group alone.
remux_temp="$W/remuxbusy/.$BASE.mkv.ffmpeg-wrapper-$$.mkv"
: > "$remux_temp"
before="$(sums "$W/remuxbusy")"
run "$W/remuxbusy"
grep -q 'FFmpeg remux of the output file is still running' "$W/log" || fail "remuxbusy: stitcher did not detect the active final-path remux: $(cat "$W/log")"
[[ "$(sums "$W/remuxbusy")" == "$before" ]] || fail "remuxbusy: recording files or sidecars changed while remux was active"
rm -f -- "$remux_temp"

# A caller-owned work directory is not scratch for the stitcher, even when it overlaps Recordings.
mkdir -p "$W/shared-work"; echo keep > "$W/shared-work/user-file.txt"
before="$(sha256sum "$W/shared-work/user-file.txt")"
run "$W/workpreserve" --work "$W/shared-work" --dry-run
[[ "$(sha256sum "$W/shared-work/user-file.txt")" == "$before" ]] || fail "an unrelated file in --work was removed or changed"
before="$(sums_without_lock "$W/workpreserve")"
run "$W/workpreserve" --work "$W/workpreserve" --dry-run
[[ "$(sums_without_lock "$W/workpreserve")" == "$before" ]] || fail "--work overlapping Recordings changed recording files"

# Invalid or root work paths must fail before cleanup can resolve to a broad glob.
mkdir -p "$W/empty-recordings" "$W/safe-bin"; echo blocker > "$W/not-a-work-dir"
cat > "$W/safe-bin/rm" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$STITCH_TEST_RM_LOG"
exit 0
SH
chmod +x "$W/safe-bin/rm"
for bad_work in "$W/not-a-work-dir" /; do
  : > "$W/rm-calls"
  if STITCH_TEST_RM_LOG="$W/rm-calls" PATH="$W/safe-bin:$PATH" bash "$SCRIPT" --dir "$W/empty-recordings" --config /nonexistent --work "$bad_work" --once > "$W/log.bad-work" 2>&1; then
    fail "unsafe work path was accepted: $bad_work"
  fi
  [[ ! -s "$W/rm-calls" ]] || fail "unsafe cleanup was attempted for bad work path $bad_work: $(cat "$W/rm-calls")"
done


# Overlapping parts become the original stream.
for s in overlap chain catchup; do
  run "$W/$s"
  grep -q 'checked: .* video packets equal the plan' "$W/log" || fail "$s: not checked or not joined: $(cat "$W/log")"
  [[ "$(cd "$W/$s" && ls *.mkv)" == "$BASE.mkv" ]] || fail "$s: expected exactly one recording file, found: $(cd "$W/$s" && ls *.mkv | tr '\n' ' ')"
  packets "$W/$s/$BASE.mkv" > "$W/$s.pk"
  cmp -s "$W/$s.pk" "$W/src.pk" || fail "$s: the joined video is not the original stream ($(wc -l < "$W/$s.pk") packets, original $(wc -l < "$W/src.pk"))"
  audio_packets "$W/$s/$BASE.mkv" > "$W/$s.audio.pk"
  cmp -s "$W/$s.audio.pk" "$W/src.audio.pk" || fail "$s: joined audio packets differ from the original stream"
  dts_error="$(strict_dts "$W/$s/$BASE.mkv" v:0)" || fail "$s: non-increasing video DTS: $dts_error"
  dts_error="$(strict_dts "$W/$s/$BASE.mkv" a:0)" || fail "$s: non-increasing audio DTS: $dts_error"
  [[ -e "$W/$s/metaData/$BASE.ts.meta.json" ]] || fail "$s: the recording's own metadata was removed"
  [[ "$(ls "$W/$s/metaData" | wc -l)" == 1 ]] || fail "$s: metadata of removed parts is left: $(ls "$W/$s/metaData")"
  [[ ! -e "$W/$s/$BASE.edl" && ! -e "$W/$s/$BASE.part2.edl" && ! -e "$W/$s/$BASE.part2.logo.txt" ]] || fail "$s: old commercial marks are left"
  run "$W/$s"; grep -q '0 recording(s) split' "$W/log" || fail "$s: a second scan still found a split recording: $(cat "$W/log")"
done

# A failed metadata stage must not replace the base or delete any source part/sidecar.
rm -f "$W/metafail/metaData/$BASE.ts.meta.json" "$W/metafail/metaData/$BASE.part2.ts.meta.json"
mkdir -p "$W/fail-cp"
cat > "$W/fail-cp/cp" <<'SH'
#!/bin/bash
if [[ "${STITCH_TEST_FAIL_COPY:-0}" == 1 ]]; then exit 73; fi
exec /usr/bin/cp "$@"
SH
chmod +x "$W/fail-cp/cp"
before="$(sums "$W/metafail")"
export STITCH_TEST_FAIL_COPY=1
PATH="$W/fail-cp:$PATH" run "$W/metafail"
unset STITCH_TEST_FAIL_COPY
grep -q 'could not safely stage metadata' "$W/log" || fail "metafail: metadata failure not reported: $(cat "$W/log")"
[[ "$(sums "$W/metafail")" == "$before" ]] || fail "metafail: recording files or sidecars changed after metadata-copy failure"

# Metadata must be inherited from the earliest piece that actually has it, not lost with later parts.
cp "$W/metadata/metaData/$BASE.part3.ts.meta.json" "$W/expected.meta"
rm -f "$W/metadata/metaData/$BASE.ts.meta.json" "$W/metadata/metaData/$BASE.part2.ts.meta.json"
run "$W/metadata"
grep -q 'checked: .* video packets equal the plan' "$W/log" || fail "metadata: not joined: $(cat "$W/log")"
[[ -e "$W/metadata/metaData/$BASE.ts.meta.json" ]] || fail "metadata: surviving metadata was not inherited to the base"
cmp -s "$W/metadata/metaData/$BASE.ts.meta.json" "$W/expected.meta" || fail "metadata: wrong source metadata was inherited"
[[ "$(ls "$W/metadata/metaData" | wc -l)" == 1 ]] || fail "metadata: stale sidecars remain after successful inheritance"

# Multi-audio inputs are unsupported until every stream can be preserved and verified.
before="$(sums "$W/multiaudio")"
run "$W/multiaudio"
grep -q 'unsupported stream layout' "$W/log" || fail "multiaudio: unsupported streams were not rejected: $(cat "$W/log")"
[[ "$(sums "$W/multiaudio")" == "$before" ]] || fail "multiaudio: source files or sidecars changed"

# A failed final move must preserve every source file and sidecar.
mkdir -p "$W/fail-mv"
cat > "$W/fail-mv/mv" <<'SH'
#!/bin/bash
if [[ "${STITCH_TEST_FAIL_MOVE:-0}" == 1 ]]; then exit 73; fi
exec /usr/bin/mv "$@"
SH
chmod +x "$W/fail-mv/mv"
before="$(sums "$W/movefail")"
STITCH_TEST_FAIL_MOVE=1 PATH="$W/fail-mv:$PATH" run "$W/movefail"
grep -q 'could not safely put the joined file in place' "$W/log" || fail "movefail: failed move not reported: $(cat "$W/log")"
[[ "$(sums "$W/movefail")" == "$before" ]] || fail "movefail: source files or sidecars changed after failed move"

# If a server remux atomically replaces the base after stitch commit, keep all source parts.
mkdir -p "$W/remux-replace-bin"
cat > "$W/remux-replace-bin/mv" <<'SH'
#!/bin/bash
if [[ "${STITCH_TEST_REPLACE_AFTER_INSTALL:-0}" == 1 && "$1" == -fT && "$4" == "$STITCH_TEST_REPLACE_TARGET" ]]; then
  /usr/bin/mv "$@" || exit $?
  /usr/bin/cp -p -- "$STITCH_TEST_REPLACEMENT" "$4" || exit $?
  exit 0
fi
exec /usr/bin/mv "$@"
SH
chmod +x "$W/remux-replace-bin/mv"
STITCH_TEST_REPLACE_AFTER_INSTALL=1 STITCH_TEST_REPLACE_TARGET="$W/remuxreplace/$BASE.mkv" STITCH_TEST_REPLACEMENT="$W/remuxreplace/$BASE.part2.mkv" PATH="$W/remux-replace-bin:$PATH" run "$W/remuxreplace"
grep -q 'joined file changed after validation; source pieces were kept' "$W/log" || fail "remuxreplace: a replaced joined output was accepted: $(cat "$W/log")"
[[ -e "$W/remuxreplace/$BASE.part2.mkv" ]] || fail "remuxreplace: source part was deleted after the final output changed"
[[ -e "$W/remuxreplace/$BASE.part2.edl" && -e "$W/remuxreplace/metaData/$BASE.part2.ts.meta.json" ]] || fail "remuxreplace: source sidecars were deleted after the final output changed"
# If deleting one old media part fails, retain that piece's sidecars too.
mkdir -p "$W/fail-source-rm"
cat > "$W/fail-source-rm/rm" <<'SH'
#!/bin/bash
if [[ "${STITCH_TEST_FAIL_SOURCE_RM:-0}" == 1 && " $* " == *"$STITCH_TEST_FAIL_SOURCE_PATH"* ]]; then exit 73; fi
exec /usr/bin/rm "$@"
SH
chmod +x "$W/fail-source-rm/rm"
source_path="$W/rmfail/$BASE.part2.mkv"
STITCH_TEST_FAIL_SOURCE_RM=1 STITCH_TEST_FAIL_SOURCE_PATH="$source_path" PATH="$W/fail-source-rm:$PATH" run "$W/rmfail"
[[ -e "$source_path" ]] || fail "rmfail: failed source deletion removed the media piece"
for suffix in .edl .txt .logo.txt; do
  [[ -e "$W/rmfail/$BASE.part2$suffix" ]] || fail "rmfail: sidecar $suffix was deleted although media deletion failed"
done
[[ -e "$W/rmfail/metaData/$BASE.part2.ts.meta.json" ]] || fail "rmfail: metadata was deleted although media deletion failed"
grep -q 'source piece could not be removed; it, its sidecars' "$W/log" || fail "rmfail: failed media deletion was not reported: $(cat "$W/log")"

# A non-atomic mv fallback must never be allowed to write the candidate directly over the base.
mkdir -p "$W/partial-mv"
cat > "$W/partial-mv/mv" <<'SH'
#!/bin/bash
if [[ "${STITCH_TEST_PARTIAL_MOVE:-0}" == 1 && "$1" == -fT && "$2" == -- && "$3" == */joined.mkv ]]; then
  : > "$4"
  : > "$STITCH_TEST_PARTIAL_MOVE_MARKER"
  exit 73
fi
exec /usr/bin/mv "$@"
SH
chmod +x "$W/partial-mv/mv"
rm -f "$W/partial-move-triggered"
STITCH_TEST_PARTIAL_MOVE=1 STITCH_TEST_PARTIAL_MOVE_MARKER="$W/partial-move-triggered" PATH="$W/partial-mv:$PATH" run "$W/partialmove"
[[ ! -e "$W/partial-move-triggered" ]] || fail "partialmove: candidate was passed directly to mv"
grep -q 'checked: .* video packets equal the plan' "$W/log" || fail "partialmove: candidate did not complete a safe staged commit: $(cat "$W/log")"
packets "$W/partialmove/$BASE.mkv" > "$W/partialmove.pk"
cmp -s "$W/partialmove.pk" "$W/src.pk" || fail "partialmove: committed base differs from the original stream"

# Every candidate is copied and byte-compared in the recordings directory before replacement.
mkdir -p "$W/staged-bin"
cat > "$W/staged-bin/cp" <<'SH'
#!/bin/bash
if [[ "${STITCH_TEST_FAIL_COPY:-0}" == 1 ]]; then exit 73; fi
exec /usr/bin/cp "$@"
SH
chmod +x "$W/staged-bin/cp"
PATH="$W/staged-bin:$PATH" run "$W/stagedcommit"
grep -q 'checked: .* video packets equal the plan' "$W/log" || fail "stagedcommit: validated candidate was not committed: $(cat "$W/log")"
[[ "$(cd "$W/stagedcommit" && ls *.mkv)" == "$BASE.mkv" ]] || fail "stagedcommit: expected one committed recording"
packets "$W/stagedcommit/$BASE.mkv" > "$W/stagedcommit.pk"
cmp -s "$W/stagedcommit.pk" "$W/src.pk" || fail "stagedcommit: staged commit differs from the original stream"
audio_packets "$W/stagedcommit/$BASE.mkv" > "$W/stagedcommit.audio.pk"
cmp -s "$W/stagedcommit.audio.pk" "$W/src.audio.pk" || fail "stagedcommit: staged audio differs from the original stream"

export STITCH_TEST_FAIL_COPY=1
before="$(sums "$W/stagefail")"
PATH="$W/staged-bin:$PATH" run "$W/stagefail"
unset STITCH_TEST_FAIL_COPY
grep -q 'could not safely put the joined file in place' "$W/log" || fail "stagefail: copy failure not reported: $(cat "$W/log")"
[[ "$(sums "$W/stagefail")" == "$before" ]] || fail "stagefail: sources or sidecars changed after staged-copy failure"

# When the original base already covers the plan, do not try to move it onto itself.
run "$W/basecovers"
grep -q 'checked: .* video packets equal the plan' "$W/log" || fail "basecovers: not checked: $(cat "$W/log")"
[[ "$(cd "$W/basecovers" && ls *.mkv)" == "$BASE.mkv" ]] || fail "basecovers: the covering base was not kept as the sole recording"
packets "$W/basecovers/$BASE.mkv" > "$W/basecovers.pk"
cmp -s "$W/basecovers.pk" "$W/src.pk" || fail "basecovers: the kept base differs from the original stream"
audio_packets "$W/basecovers/$BASE.mkv" > "$W/basecovers.audio.pk"
cmp -s "$W/basecovers.audio.pk" "$W/src.audio.pk" || fail "basecovers: kept audio differs from the original stream"

# A candidate whose decode timestamps step back must not replace or delete its source parts.
cat > "$W/ffprobe-dts-bad" <<'SH'
#!/bin/bash
if [[ " $* " == *"packet=dts_time"* && " $* " == *"v:0"* && " $* " == *"/joined.mkv"* ]]; then
  if [[ "${STITCH_TEST_DTS_MODE:-duplicate}" == missing ]]; then
    printf '%s\n' 0.000000 N/A 0.066000
  else
    printf '%s\n' 0.000000 0.033000 0.066000 0.050000 0.100000
  fi
  exit 0
fi
exec /usr/bin/ffprobe "$@"
SH
chmod +x "$W/ffprobe-dts-bad"
before="$(sums "$W/dtsbad")"
STITCH_FFPROBE="$W/ffprobe-dts-bad" run "$W/dtsbad"
grep -q 'video DTS goes wrong: packet 4 steps back' "$W/log" || fail "dtsbad: a step back in DTS was not rejected: $(cat "$W/log")"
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

# A candidate whose AAC packet payloads differ from the selected cut pieces must be rejected.
cat > "$W/ffprobe-audio-bad" <<'SH'
#!/bin/bash
if [[ " $* " == *"packet=pts_time,size,data_hash"* && " $* " == *"a:0"* && " $* " == *"/joined.mkv"* ]]; then
  /usr/bin/ffprobe "$@" | sed -E '10s/CRC32:[0-9A-Fa-f]+/CRC32:00000000/'
  exit 0
fi
exec /usr/bin/ffprobe "$@"
SH
chmod +x "$W/ffprobe-audio-bad"
before="$(sums "$W/audiobad")"
STITCH_FFPROBE="$W/ffprobe-audio-bad" run "$W/audiobad"
grep -q 'audio packets differ from the cut plan' "$W/log" || fail "audiobad: altered audio packet was not rejected: $(cat "$W/log")"
[[ "$(sums "$W/audiobad")" == "$before" ]] || fail "audiobad: source files or sidecars changed after audio mismatch"

# A zero-exit but incomplete packet listing must not make a longer source look like a short catch-up.
cat > "$W/ffprobe-truncated" <<'SH'
#!/bin/bash
if [[ " $* " == *"packet=pts_time,dts_time,size,flags,data_hash"* && " $* " == *"$STITCH_TEST_TRUNCATE_PATH"* ]]; then
  /usr/bin/ffprobe "$@" | head -n 100
  exit 0
fi
exec /usr/bin/ffprobe "$@"
SH
chmod +x "$W/ffprobe-truncated"
before="$(sums "$W/truncatedprobe")"
export STITCH_TEST_TRUNCATE_PATH="$W/truncatedprobe/$BASE.part2.mkv"
STITCH_FFPROBE="$W/ffprobe-truncated" run "$W/truncatedprobe"
unset STITCH_TEST_TRUNCATE_PATH
grep -q 'packet list is incomplete' "$W/log" || fail "truncatedprobe: incomplete packet listing was not rejected: $(cat "$W/log")"
[[ "$(sums "$W/truncatedprobe")" == "$before" ]] || fail "truncatedprobe: source files changed after incomplete ffprobe output"

# If a schedule appears during output validation, re-read it before committing or deleting pieces.
cat > "$W/ffprobe-schedule-race" <<'SH'
#!/bin/bash
if [[ " $* " == *"/joined.mkv"* && ! -e "$STITCH_TEST_RACE_MARKER" ]]; then
  printf '[{"key":"11111111-2222-3333-4444-555555555555","value":{}}]\n' > "$STITCH_TEST_SCHEDULE_PATH"
  : > "$STITCH_TEST_RACE_MARKER"
fi
exec /usr/bin/ffprobe "$@"
SH
chmod +x "$W/ffprobe-schedule-race"
base_before="$(sha256sum "$W/schedulerace/$BASE.mkv")"
part_before="$(sha256sum "$W/schedulerace/$BASE.part2.mkv")"
export STITCH_TEST_RACE_MARKER="$W/schedulerace.marker" STITCH_TEST_SCHEDULE_PATH="$W/schedulerace/schedules.json"
STITCH_FFPROBE="$W/ffprobe-schedule-race" run "$W/schedulerace"
unset STITCH_TEST_RACE_MARKER STITCH_TEST_SCHEDULE_PATH
grep -q 'still scheduled or running' "$W/log" || fail "schedulerace: newly scheduled recording was not detected: $(cat "$W/log")"
[[ "$(sha256sum "$W/schedulerace/$BASE.mkv")" == "$base_before" && "$(sha256sum "$W/schedulerace/$BASE.part2.mkv")" == "$part_before" ]] || fail "schedulerace: recording files changed after schedule appeared"

# A schedule arriving while the candidate is copied into the recording filesystem must stop before install.
mkdir -p "$W/cp-schedule-bin"
cat > "$W/cp-schedule-bin/cp" <<'SH'
#!/bin/bash
if [[ "${STITCH_TEST_RACE_STAGE:-0}" == 1 && "$3" == */joined.mkv && ! -e "$STITCH_TEST_RACE_MARKER" ]]; then
  printf '[{"key":"11111111-2222-3333-4444-555555555555","value":{}}]\n' > "$STITCH_TEST_SCHEDULE_PATH"
  : > "$STITCH_TEST_RACE_MARKER"
fi
exec /usr/bin/cp "$@"
SH
chmod +x "$W/cp-schedule-bin/cp"
base_before="$(sha256sum "$W/schedstage/$BASE.mkv")"
part_before="$(sha256sum "$W/schedstage/$BASE.part2.mkv")"
export STITCH_TEST_RACE_STAGE=1 STITCH_TEST_RACE_MARKER="$W/schedstage.marker" STITCH_TEST_SCHEDULE_PATH="$W/schedstage/schedules.json"
PATH="$W/cp-schedule-bin:$PATH" run "$W/schedstage"
unset STITCH_TEST_RACE_STAGE STITCH_TEST_RACE_MARKER STITCH_TEST_SCHEDULE_PATH
grep -q 'still scheduled or running' "$W/log" || fail "schedstage: schedule appearing during staged copy was missed: $(cat "$W/log")"
[[ "$(sha256sum "$W/schedstage/$BASE.mkv")" == "$base_before" && "$(sha256sum "$W/schedstage/$BASE.part2.mkv")" == "$part_before" ]] || fail "schedstage: media changed despite the schedule appearing before commit"

# A source changed during candidate staging must be detected before replacing the base.
mkdir -p "$W/cp-source-bin"
cat > "$W/cp-source-bin/cp" <<'SH'
#!/bin/bash
if [[ "${STITCH_TEST_SOURCE_STAGE:-0}" == 1 && "$3" == */joined.mkv && ! -e "$STITCH_TEST_RACE_MARKER" ]]; then
  printf X >> "$STITCH_TEST_MUTATE_PATH"
  : > "$STITCH_TEST_RACE_MARKER"
fi
exec /usr/bin/cp "$@"
SH
chmod +x "$W/cp-source-bin/cp"
base_before="$(sha256sum "$W/sourcestage/$BASE.mkv")"
part_path="$W/sourcestage/$BASE.part2.mkv"
part_before="$(sha256sum "$part_path")"
export STITCH_TEST_SOURCE_STAGE=1 STITCH_TEST_RACE_MARKER="$W/sourcestage.marker" STITCH_TEST_MUTATE_PATH="$part_path"
PATH="$W/cp-source-bin:$PATH" run "$W/sourcestage"
unset STITCH_TEST_SOURCE_STAGE STITCH_TEST_RACE_MARKER STITCH_TEST_MUTATE_PATH
grep -q 'changed while it was being checked' "$W/log" || fail "sourcestage: source mutation during staged copy was missed: $(cat "$W/log")"
[[ "$(sha256sum "$W/sourcestage/$BASE.mkv")" == "$base_before" && -e "$part_path" ]] || fail "sourcestage: base was overwritten or source part deleted after mutation"
[[ "$(sha256sum "$part_path")" != "$part_before" ]] || fail "sourcestage: source mutation injection did not occur"


# A source file modified during verification must not be replaced or deleted.
cat > "$W/ffprobe-source-race" <<'SH'
#!/bin/bash
if [[ " $* " == *"/joined.mkv"* && ! -e "$STITCH_TEST_RACE_MARKER" ]]; then
  printf X >> "$STITCH_TEST_MUTATE_PATH"
  : > "$STITCH_TEST_RACE_MARKER"
fi
exec /usr/bin/ffprobe "$@"
SH
chmod +x "$W/ffprobe-source-race"
base_before="$(sha256sum "$W/sourcerace/$BASE.mkv")"
part_path="$W/sourcerace/$BASE.part2.mkv"
export STITCH_TEST_RACE_MARKER="$W/sourcerace.marker" STITCH_TEST_MUTATE_PATH="$part_path"
STITCH_FFPROBE="$W/ffprobe-source-race" run "$W/sourcerace"
unset STITCH_TEST_RACE_MARKER STITCH_TEST_MUTATE_PATH
grep -q 'changed while it was being checked' "$W/log" || fail "sourcerace: a changed source was not detected: $(cat "$W/log")"
[[ "$(sha256sum "$W/sourcerace/$BASE.mkv")" == "$base_before" && -e "$part_path" ]] || fail "sourcerace: a source recording was replaced or deleted"

# Invalid schedule keys must fail closed instead of being treated as no active recording.
before="$(sums "$W/badschedule")"
run "$W/badschedule"
grep -q 'cannot read schedules.json' "$W/log" || fail "badschedule: invalid schedule map was not rejected: $(cat "$W/log")"
[[ "$(sums "$W/badschedule")" == "$before" ]] || fail "badschedule: files changed with invalid schedule data"

before="$(sums "$W/brokenschedule")"
run "$W/brokenschedule"
grep -q 'cannot read schedules.json' "$W/log" || fail "brokenschedule: dangling schedule link was treated as no schedule: $(cat "$W/log")"
[[ "$(sums "$W/brokenschedule")" == "$before" ]] || fail "brokenschedule: recording files changed with unreadable schedule data"

mkdir -p "$W/fail-df"
cat > "$W/fail-df/df" <<'SH'
#!/bin/bash
exit 1
SH
chmod +x "$W/fail-df/df"
for s in dfbad dfconvertbad; do
  before="$(sums "$W/$s")"
  PATH="$W/fail-df:$PATH" run "$W/$s"
  grep -q 'cannot determine free space' "$W/log" || fail "$s: failed df probe did not fail closed: $(cat "$W/log")"
  [[ "$(sums "$W/$s")" == "$before" ]] || fail "$s: failed df probe changed source files"
done

mkdir -p "$W/drop-audio-bin"
cat > "$W/drop-audio-bin/remux" <<'SH'
#!/bin/bash
if [[ "${STITCH_TEST_TS_DROP_AUDIO:-0}" == 1 ]]; then
  input="$3"; output="${@: -1}"
  exec /usr/bin/ffmpeg.real -nostdin -v error -y -i "$input" -map 0:v:0 -c:v copy "$output"
fi
exec /usr/bin/ffmpeg.real "$@"
SH
chmod +x "$W/drop-audio-bin/remux"
run "$W/tsconvert"
grep -q 'checked: .* video packets equal the plan' "$W/log" || fail "tsconvert: normal TS remux was rejected: $(cat "$W/log")"
packets "$W/tsconvert/$BASE.mkv" > "$W/tsconvert.pk"
cmp -s "$W/tsconvert.pk" "$W/src.pk" || fail "tsconvert: joined video differs from the original"
audio_packets "$W/tsconvert/$BASE.mkv" > "$W/tsconvert.audio.pk"
cmp -s "$W/tsconvert.audio.pk" "$W/src.audio.pk" || fail "tsconvert: joined audio differs from the original"
before="$(sums "$W/tsdropaudio")"
STITCH_TEST_TS_DROP_AUDIO=1 STITCH_REMUX="$W/drop-audio-bin/remux" run "$W/tsdropaudio"
grep -q 'conversion changed or dropped streams' "$W/log" || fail "tsdropaudio: a video-only conversion was accepted: $(cat "$W/log")"
[[ "$(sums "$W/tsdropaudio")" == "$before" ]] || fail "tsdropaudio: source TS files or sidecars changed after audio loss"

mkdir -p "$W/reencode-audio-bin"
cat > "$W/reencode-audio-bin/remux" <<'SH'
#!/bin/bash
if [[ "${STITCH_TEST_REENCODE_AUDIO:-0}" == 1 ]]; then
  input="$3"; output="${@: -1}"
  exec /usr/bin/ffmpeg.real -nostdin -v error -y -i "$input" -map 0:v:0 -map 0:a:0 -c:v copy -c:a aac -b:a 96k -ac 2 "$output"
fi
exec /usr/bin/ffmpeg.real "$@"
SH
chmod +x "$W/reencode-audio-bin/remux"
before="$(sums "$W/tscorruptaudio")"
STITCH_TEST_REENCODE_AUDIO=1 STITCH_REMUX="$W/reencode-audio-bin/remux" run "$W/tscorruptaudio"
grep -q 'TS conversion changed its audio packet data' "$W/log" || fail "tscorruptaudio: changed AAC packet payloads were accepted: $(cat "$W/log")"
[[ "$(sums "$W/tscorruptaudio")" == "$before" ]] || fail "tscorruptaudio: source TS files or sidecars changed after remux payload change"

mkdir -p "$W/truncate-video-bin"
cat > "$W/truncate-video-bin/remux" <<'SH'
#!/bin/bash
if [[ "${STITCH_TEST_TRUNCATE_TS_PATH:-}" == "$3" ]]; then
  input="$3"; output="${@: -1}"
  exec /usr/bin/ffmpeg.real -nostdin -v error -y -i "$input" -map 0:v:0 -c:v copy -t 40 "$output"
fi
exec /usr/bin/ffmpeg.real "$@"
SH
chmod +x "$W/truncate-video-bin/remux"
before="$(sums "$W/tsdropvideo")"
STITCH_TEST_TRUNCATE_TS_PATH="$W/tsdropvideo/$BASE.ts" STITCH_REMUX="$W/truncate-video-bin/remux" run "$W/tsdropvideo"
grep -q 'TS conversion changed its video packet count' "$W/log" || fail "tsdropvideo: a truncated video packet sequence was accepted: $(cat "$W/log")"
[[ "$(sums "$W/tsdropvideo")" == "$before" ]] || fail "tsdropvideo: source TS files or sidecars changed after video loss"

# An interrupted clean-up: the joined file is in place and a piece is left. The next scan must recognise the
# piece inside it, not join it on again. The stream here has its parameter sets only in the file header, as
# recordings do, so the join makes keyframes larger than in the pieces.
"$FFMPEG" -nostdin -v error -y -f lavfi -i "testsrc2=size=480x270:rate=30000/1001,noise=alls=25:allf=t:all_seed=7" \
  -f lavfi -i "anoisesrc=r=48000:seed=7:a=0.3" -t 48 -c:v libx264 -preset ultrafast -bf 2 -g 60 -keyint_min 30 \
  -b:v 900k -c:a aac -b:a 96k -ac 2 "$W/header.mkv" || fail "could not make the header-only test stream"
header_scen(){
  mkdir -p "$W/$1"; echo '[]' > "$W/$1/schedules.json"
  "$FFMPEG" -nostdin -v error -y -i "$W/header.mkv" -map 0 -c copy -t 30 "$W/$1/$BASE.mkv" </dev/null
  "$FFMPEG" -nostdin -v error -y -ss 14 -i "$W/header.mkv" -map 0 -c copy "$W/$1/$BASE.part2.mkv" </dev/null
}
header_n="$(packets "$W/header.mkv" | wc -l)"
header_scen leftover
STITCH_TEST_FAIL_SOURCE_RM=1 STITCH_TEST_FAIL_SOURCE_PATH="$W/leftover/$BASE.part2.mkv" PATH="$W/fail-source-rm:$PATH" run "$W/leftover"
[[ -e "$W/leftover/$BASE.part2.mkv" ]] || fail "leftover: the interrupted clean-up was not simulated: $(cat "$W/log")"
[[ "$(packets "$W/leftover/$BASE.mkv" | wc -l)" == "$header_n" ]] || fail "leftover: the first join is wrong"
[[ "$(packets "$W/leftover/$BASE.mkv" | sort | uniq | comm -13 <(packets "$W/header.mkv" | sort | uniq) - | wc -l)" -gt 0 ]] || fail "leftover: the fixture no longer grows keyframes, so it tests nothing"
run "$W/leftover"
[[ "$(packets "$W/leftover/$BASE.mkv" | wc -l)" == "$header_n" ]] || fail "leftover: the left-over piece was joined on a second time: $(cat "$W/log")"
[[ ! -e "$W/leftover/$BASE.part2.mkv" ]] || fail "leftover: the covered piece was not cleaned up: $(cat "$W/log")"

# A schedule entry that appears while the pieces are being removed keeps the remaining ones.
scen cleanuprace "0_600_-" "200_1000_.part2"
mkdir -p "$W/rm-schedule-bin"
cat > "$W/rm-schedule-bin/rm" <<'SH'
#!/bin/bash
[[ "$*" == *555555555555.edl ]] && printf '[{"key":"11111111-2222-3333-4444-555555555555"}]\n' > "$STITCH_TEST_SCHEDULE_PATH"
exec /usr/bin/rm "$@"
SH
chmod +x "$W/rm-schedule-bin/rm"
STITCH_TEST_SCHEDULE_PATH="$W/cleanuprace/schedules.json" PATH="$W/rm-schedule-bin:$PATH" run "$W/cleanuprace"
[[ -e "$W/cleanuprace/$BASE.part2.mkv" && -e "$W/cleanuprace/$BASE.part2.edl" ]] || fail "cleanuprace: a piece was removed after its recording was scheduled again: $(cat "$W/log")"

# The joined file must be on disk before a piece is deleted.
scen syncfail "0_600_-" "200_1000_.part2"
mkdir -p "$W/fail-sync"; printf '#!/bin/bash\n[[ "$*" == *555555555555.mkv* ]] && exit 1\nexec /usr/bin/sync "$@"\n' > "$W/fail-sync/sync"; chmod +x "$W/fail-sync/sync"
PATH="$W/fail-sync:$PATH" run "$W/syncfail"
grep -q 'could not be flushed to disk' "$W/log" || fail "syncfail: not reported: $(cat "$W/log")"
[[ -e "$W/syncfail/$BASE.part2.mkv" ]] || fail "syncfail: a piece was deleted before the joined file was on disk"

# Large temporary files of a scan that was killed go at the next scan.
scen killed "0_600_-" "200_1000_.part2"
mkdir -p "$W/killed/.stitch/.stitch-run.AbCdEf"; echo x > "$W/killed/.stitch/.stitch-run.AbCdEf/joined.mkv"
echo x > "$W/killed/.stitch-commit.AbCdEf"; echo x > "$W/killed/metaData/.stitch-meta.AbCdEf"
run "$W/killed" --work "$W/killed/.stitch"
[[ -z "$(find "$W/killed" -name '.stitch-*')" ]] || fail "killed: temporary files are left: $(find "$W/killed" -name '.stitch-*')"

# A left-over <name>.ts outside the plan could later be converted over the joined <name>.mkv.
scen strayts "0_600_.part2" "300_1000_.part3"
head -c 48000 /dev/urandom > "$W/strayts/$BASE.ts"
before="$(sums "$W/strayts")"; run "$W/strayts"
grep -q 'is not part of the plan' "$W/log" || fail "strayts: not refused: $(cat "$W/log")"
[[ "$(sums "$W/strayts")" == "$before" ]] || fail "strayts: files changed"

# A catch-up copy that matches none of the parts holds the same time again and is never joined on.
mk 55 480x270 "$W/alt.ts"
scen strangecatchup "0_1000_-" "0_1000_~(catch-up)_alt"
before="$(sums "$W/strangecatchup")"; run "$W/strangecatchup"
grep -q 'catch-up copy does not match' "$W/log" || fail "strangecatchup: not left alone: $(cat "$W/log")"
[[ "$(sums "$W/strangecatchup")" == "$before" ]] || fail "strangecatchup: files changed, the show may have been joined twice: $(cat "$W/log")"

# Without a recording id in the name a running recording cannot be recognised.
scen noid "0_600_-" "200_1000_.part2"
mv "$W/noid/$BASE.mkv" "$W/noid/Home Movie.mkv"; mv "$W/noid/$BASE.part2.mkv" "$W/noid/Home Movie.part2.mkv"
before="$(sums "$W/noid")"; run "$W/noid"
grep -q 'does not end in a recording id' "$W/log" || fail "noid: not refused: $(cat "$W/log")"
[[ "$(sums "$W/noid")" == "$before" ]] || fail "noid: files changed"

# An invalid quiet time falls back to the default instead of switching the check off.
scen badquiet "0_600_-" "200_1000_.part2"
before="$(sums "$W/badquiet")"; STITCH_MIN_QUIET=15m run "$W/badquiet"
[[ "$(sums "$W/badquiet")" == "$before" ]] || fail "badquiet: an invalid STITCH_MIN_QUIET switched the check off"

# Overlaps that do not match cleanly: the whole recording stays exactly as it is, in every later scan too.
hole(){ # hole SRC FROM HOLE-FROM HOLE-TO TO OUTBASE : like cut, without the bytes in the hole
  rawcut "$1" "$2" "$3" "$6.a"; rawcut "$1" "$4" "$5" "$6.b"; cat "$6.a" "$6.b" > "$6.c"
  # the filter as the image's FFmpeg wrapper uses it: without it a cut AAC packet stops the conversion
  "$FFMPEG" -nostdin -v error -y -f mpegts -i "$6.c" -map 0 -c copy -bsf:a aac_adtstoasc "$6.mkv" </dev/null || fail "could not convert a piece with a hole: $6"
  rm -f "$6.a" "$6.b" "$6.c"
}
untouched(){ # untouched NAME LOG-TEXT
  local before; before="$(sums "$W/$1")"
  run "$W/$1"; grep -q "$2" "$W/log" || fail "$1: not refused for the expected reason: $(cat "$W/log")"
  run "$W/$1"; [[ "$(sums "$W/$1")" == "$before" ]] || fail "$1: files changed: $(cat "$W/log")"
}
# part 2 begins inside a hole of part 1: those seconds exist nowhere else
scen inhole "420_800_.part2"; hole "$W/src.ts" 0 300 500 1000 "$W/inhole/$BASE"
untouched inhole 'share .* video and audio packets'
# a few lost packets inside an overlap must not turn it into "no overlap"
scen damaged "0_1000_-"; hole "$W/src.ts" 300 520 521 800 "$W/damaged/$BASE.part2"
untouched damaged 'share .* video and audio packets'
# parts 1 and 3 overlap, damaged part 2 does not line up: a later scan would put it at the end
scen middle "0_600_-" "500_1000_.part3"; hole "$W/src.ts" 200 320 322 450 "$W/middle/$BASE.part2"
untouched middle 'cannot be put in order'
# a complete catch-up copy with a damaged part 1
scen catchupdamaged "600_900_.part2" "0_1000_~(catch-up)"; hole "$W/src.ts" 0 220 221 500 "$W/catchupdamaged/$BASE"
untouched catchupdamaged 'catch-up copy does not match'
# an overlap without a keyframe: joining would drop frames that exist
mkdir -p "$W/brief"; echo '[]' > "$W/brief/schedules.json"
"$FFMPEG" -nostdin -v error -y -i "$W/header.mkv" -map 0 -c copy -t 21.5 "$W/brief/$BASE.mkv" </dev/null
"$FFMPEG" -nostdin -v error -y -ss 21 -i "$W/header.mkv" -map 0 -c copy "$W/brief/$BASE.part2.mkv" </dev/null
untouched brief 'overlap too briefly'
# a .ts that starts mid-stream, as one cut by a restart does, still converts and joins
scen rawts "0_600_-"; rawcut "$W/src.ts" 333 1000 "$W/rawts/$BASE.part2.ts"
run "$W/rawts"; packets "$W/rawts/$BASE.mkv" | cmp -s - "$W/src.pk" || fail "rawts: not joined into the original stream: $(cat "$W/log")"
# a still picture repeats its video exactly; only the sound tells the pieces apart
mkdir -p "$W/still"; echo '[]' > "$W/still/schedules.json"
for n in "1 60 -" "2 40 .part2"; do
  read -r a b suf <<< "$n"; [[ $suf == - ]] && suf=""
  meta still "$suf" "$(( ${#suf} * 400 ))"
  "$FFMPEG" -nostdin -v error -y -f lavfi -i "color=c=blue:size=640x360:rate=25" -f lavfi -i "anoisesrc=r=48000:seed=$a:a=0.3" -t "$b" \
    -c:v libx264 -preset veryfast -bf 2 -g 50 -keyint_min 50 -sc_threshold 0 -c:a aac -b:a 96k -ac 2 "$W/still/$BASE$suf.mkv" </dev/null || fail "still picture"
done
for n in "$W/still"/*.mkv; do audio_packets "$n"; done | sort -u > "$W/still.before"
run "$W/still"; run "$W/still"
n="$(for n in "$W/still"/*.mkv; do audio_packets "$n"; done | sort -u | comm -23 "$W/still.before" - | wc -l)"
[[ $n -le 12 ]] || fail "still: $n audio packets were lost: $(cat "$W/log")"
# marks of the piece a joined file replaced, left by a scan that was killed right after the install
scen stalemarks "0_600_-" "200_1000_.part2"
mkdir -p "$W/kill-sync"; printf '#!/bin/bash\n[[ "$*" == *555555555555.mkv* ]] && { kill -9 $PPID; exit 1; }\nexec /usr/bin/sync "$@"\n' > "$W/kill-sync/sync"; chmod +x "$W/kill-sync/sync"
touch -d '1 hour ago' "$W/stalemarks/$BASE.edl"
( PATH="$W/kill-sync:$PATH" run "$W/stalemarks" ) 2>/dev/null
[[ -e "$W/stalemarks/$BASE.edl" && -e "$W/stalemarks/$BASE.part2.mkv" ]] || fail "stalemarks: the kill was not simulated"
run "$W/stalemarks"
[[ ! -e "$W/stalemarks/$BASE.edl" && ! -e "$W/stalemarks/$BASE.part2.mkv" ]] || fail "stalemarks: old marks or a covered piece are left: $(cat "$W/log")"
# the helper's own command line is not another process
scen onlyname "0_600_-" "200_1000_.part2"
run "$W/onlyname" --only "$BASE"
[[ ! -e "$W/onlyname/$BASE.part2.mkv" ]] || fail "onlyname: refused because of its own command line: $(cat "$W/log")"

# a damaged first keyframe: the piece that covers everything is the damaged one, the clean copy must stay
scen badkey "0_500_-"; cp "$W/src.ts" "$W/badkey.ts"
head -c 60 /dev/urandom | dd of="$W/badkey.ts" bs=1 seek=$(( 188 * 30 + 100 )) conv=notrunc 2>/dev/null
"$FFMPEG" -nostdin -v error -y -i "$W/badkey.ts" -map 0 -c copy "$W/badkey/$BASE.part2.mkv" </dev/null 2>/dev/null; meta badkey .part2 0
untouched badkey 'left as it is'
# another encode of the same time has no packet in common, but the clock says it is not a gap
scen othercopy "0_1000_-" "0_1000_.part2_alt"
untouched othercopy 'recorded at the same time do not match'
# without start times that cannot be told apart
scen notimes "0_300_-" "600_1000_.part2"; echo '{"programme_name":"x"}' > "$W/notimes/metaData/$BASE.part2.ts.meta.json"
untouched notimes 'no recorded start time'
# across a gap it waits, because the server may still fetch a complete copy
scen gapwait "0_300_-" "600_1000_.part2"
before="$(sums "$W/gapwait")"; STITCH_GAP_QUIET=3600 run "$W/gapwait"
grep -q 'it has a gap; waiting' "$W/log" || fail "gapwait: did not wait: $(cat "$W/log")"
[[ "$(sums "$W/gapwait")" == "$before" ]] || fail "gapwait: files changed"
# a piece that starts between keyframes shares only sound with the one before it
"$FFMPEG" -nostdin -v error -y -f lavfi -i "testsrc2=size=480x270:rate=30000/1001,noise=alls=25:allf=t:all_seed=3" -f lavfi -i "anoisesrc=r=48000:seed=3:a=0.3" \
  -t 48 -c:v libx264 -preset ultrafast -bf 2 -g 240 -keyint_min 240 -sc_threshold 0 -b:v 900k -c:a aac -b:a 96k -ac 2 -f mpegts "$W/longgop.ts" || fail "long GOP stream"
scen soundonly "0_585_-_longgop" "530_1000_.part2_longgop"
untouched soundonly 'left as it is'
# a schedule file that is empty says nothing about running recordings
scen emptyschedule "0_600_-" "200_1000_.part2"; : > "$W/emptyschedule/schedules.json"
untouched emptyschedule 'cannot read schedules.json'
# a scan killed after the install, with a .ts as the first piece: the next one finishes the job
scen tsbase "300_1000_.part2"; rawcut "$W/src.ts" 0 600 "$W/tsbase/$BASE.ts"; meta tsbase "" 0
( PATH="$W/kill-sync:$PATH" run "$W/tsbase" ) 2>/dev/null
[[ -e "$W/tsbase/$BASE.ts" && -e "$W/tsbase/$BASE.mkv" ]] || fail "tsbase: the kill was not simulated"
run "$W/tsbase"
[[ "$(cd "$W/tsbase" && ls | grep -E '(mkv|ts)$')" == "$BASE.mkv" ]] || fail "tsbase: not finished: $(cat "$W/log")"
packets "$W/tsbase/$BASE.mkv" | wc -l | grep -qx "$(wc -l < "$W/src.pk")" || fail "tsbase: wrong result"
# 25 frames a second with AC-3 sound: the usual European channel
"$FFMPEG" -nostdin -v error -y -f lavfi -i "testsrc2=size=480x270:rate=25,noise=alls=25:allf=t:all_seed=4" -f lavfi -i "anoisesrc=r=48000:seed=4:a=0.3" \
  -t 48 -c:v libx264 -preset ultrafast -bf 2 -g 50 -b:v 900k -c:a ac3 -b:a 192k -ac 2 -f mpegts "$W/pal.ts" || fail "AC-3 stream"
scen pal "0_600_-_pal" "270_1000_.part2_pal"
run "$W/pal"; [[ ! -e "$W/pal/$BASE.part2.mkv" ]] || fail "pal: not joined: $(cat "$W/log")"
# 59.94 frames a second: Matroska's rounded times make ffprobe work out equal decode times in the pieces too
"$FFMPEG" -nostdin -v error -y -f lavfi -i "testsrc2=size=320x180:rate=60000/1001,noise=alls=25:allf=t:all_seed=6" -f lavfi -i "anoisesrc=r=48000:seed=6:a=0.3" \
  -t 48 -c:v libx264 -preset ultrafast -bf 2 -g 120 -b:v 900k -c:a aac -b:a 96k -ac 2 -f mpegts "$W/fast.ts" || fail "59.94 stream"
scen fast "0_600_-_fast" "300_1000_.part2_fast"
run "$W/fast"; [[ ! -e "$W/fast/$BASE.part2.mkv" ]] || fail "fast: not joined: $(cat "$W/log")"
# an ordinary restart: a long first piece, a gap, the rest
scen longgap "0_700_-" "800_1000_.part2"
run "$W/longgap"; [[ ! -e "$W/longgap/$BASE.part2.mkv" ]] || fail "longgap: not joined: $(cat "$W/log")"
# a middle piece in another picture size: the others are not joined around it
scen middleother "0_300_-" "350_600_.part2_other" "700_1000_.part3"
untouched middleother 'may belong in the gap'
# a .ts in which the provider switches to other streams half way: nothing reads its second half
scen switched "0_300_-"; rawcut "$W/src.ts" 200 600 "$W/a.ts"; rawcut "$W/src.ts" 600 1000 "$W/b0.ts"
"$FFMPEG" -nostdin -v error -y -i "$W/b0.ts" -map 0 -c copy -mpegts_start_pid 0x300 -mpegts_pmt_start_pid 0x64 "$W/b.ts" </dev/null 2>/dev/null
cat "$W/a.ts" "$W/b.ts" > "$W/switched/$BASE.part2.ts"; meta switched .part2 200
untouched switched 'its streams change on the way'
# a .mkv whose conversion was cut off has no length, so the clock check cannot work
scen nolength "0_1000_.part2"; meta nolength "" 0
( ulimit -f 3000; "$FFMPEG" -nostdin -v error -y -i "$W/alt.ts" -map 0 -c copy "$W/nolength/$BASE.mkv" </dev/null ) 2>/dev/null
untouched nolength 'it has no length'
# a file that appears under the recording's name while the joined one is being copied is never overwritten
scen appears "0_600_.part2" "300_1000_.part3"
mkdir -p "$W/cp-appears"; cat > "$W/cp-appears/cp" <<'SH'
#!/bin/bash
[[ "$*" == *joined.mkv*stitch-commit* ]] && echo mine > "$STITCH_TEST_APPEARS"
exec /usr/bin/cp "$@"
SH
chmod +x "$W/cp-appears/cp"
STITCH_TEST_APPEARS="$W/appears/$BASE.mkv" PATH="$W/cp-appears:$PATH" run "$W/appears"
[[ "$(cat "$W/appears/$BASE.mkv")" == mine && -e "$W/appears/$BASE.part2.mkv" && -e "$W/appears/$BASE.part3.mkv" ]] || fail "appears: a file was overwritten: $(cat "$W/log")"
# a piece that starts between keyframes: 2.5 s of sound before the first picture (the place is looked up, because
# the encoder's output, and with it every byte position, differs between processors)
scen latekey "300_1000_.part2_longgop"; meta latekey "" 0
from="$("$STITCH_FFPROBE" -v error -select_streams v:0 -show_entries packet=pts_time,pos,flags -of compact=p=0 "$W/longgop.ts" </dev/null | awk -F'|' '
  { split($1, t, "="); split($2, p, "="); time[NR] = t[2]; pos[NR] = p[2]; if (!key && NR > 1 && $3 ~ /K/) key = t[2] }
  END { for (i = 1; i <= NR; i++) if (time[i] >= key - 2.5) { print int(pos[i] / 188); exit } }')"
[[ "$from" =~ ^[0-9]+$ ]] || fail "latekey: no keyframe found"
dd if="$W/longgop.ts" of="$W/latekey.ts" bs=188 skip="$from" count=$(( $(stat -c %s "$W/longgop.ts") / 188 * 7 / 10 - from )) 2>/dev/null
"$FFMPEG" -nostdin -v error -y -i "$W/latekey.ts" -map 0 -c copy "$W/latekey/$BASE.mkv" </dev/null 2>/dev/null || fail "latekey: could not convert the piece"
run "$W/latekey"; [[ ! -e "$W/latekey/$BASE.part2.mkv" ]] || fail "latekey: not joined: $(cat "$W/log")"
# MPEG-2 video
"$FFMPEG" -nostdin -v error -y -f lavfi -i "testsrc2=size=320x240:rate=30000/1001,noise=alls=25:allf=t:all_seed=8" -f lavfi -i "anoisesrc=r=48000:seed=8:a=0.3" \
  -t 48 -c:v mpeg2video -bf 2 -g 15 -b:v 1500k -c:a ac3 -b:a 192k -ac 2 -f mpegts "$W/mpeg2.ts" || fail "MPEG-2 stream"
mkdir -p "$W/mpeg2"; echo '[]' > "$W/mpeg2/schedules.json"; meta mpeg2 "" 0; meta mpeg2 .part2 300
"$FFMPEG" -nostdin -v error -y -i "$W/mpeg2.ts" -map 0 -c copy "$W/mpeg2.mkv" </dev/null || fail "MPEG-2 as .mkv"
"$FFMPEG" -nostdin -v error -y -i "$W/mpeg2.mkv" -map 0 -c copy -t 28 "$W/mpeg2/$BASE.mkv" </dev/null
"$FFMPEG" -nostdin -v error -y -ss 14 -i "$W/mpeg2.mkv" -map 0 -c copy "$W/mpeg2/$BASE.part2.mkv" </dev/null
run "$W/mpeg2"; [[ ! -e "$W/mpeg2/$BASE.part2.mkv" ]] || fail "mpeg2: not joined: $(cat "$W/log")"
# the joins are played in full and the rest is sampled before anything is deleted
scen playbad "0_600_-" "200_1000_.part2"
cat > "$W/ffmpeg-play" <<'SH'
#!/bin/bash
if [[ "$*" == *"-progress"* && "$*" == *"/joined.mkv"* ]]; then
  "$STITCH_TEST_FFMPEG" "$@"; rc=$?
  whole=0; [[ "$*" == *"-t 5 "* ]] && whole=1
  case "$STITCH_TEST_PLAY$whole" in
    errors0) for n in {1..30}; do echo "error while decoding MB 1 $n" >&2; done ;;
    stopjoin0|stopend1) exit 1 ;;
    pictures0|keys1) f="$*"; f="${f#*-progress }"; f="${f%% *}"; sed -i "s/^frame=.*/frame=$((5 - 5 * whole))/" "$f" ;;
  esac
  exit $rc
fi
exec "$STITCH_TEST_FFMPEG" "$@"
SH
chmod +x "$W/ffmpeg-play"; before="$(sums "$W/playbad")"
for play in "errors:join 1 has 30 decoding errors" "stopjoin:cannot be played at join 1" "stopend:cannot be played at 0 s" \
            "pictures:only 5 of [0-9]* pictures come out at join 1" "keys:no picture at 1 of 1 places"; do
  STITCH_TEST_FFMPEG="$FFMPEG" STITCH_TEST_PLAY="${play%%:*}" STITCH_FFMPEG="$W/ffmpeg-play" run "$W/playbad"
  grep -q "${play#*:}" "$W/log" || fail "playbad ${play%%:*}: not refused: $(cat "$W/log")"
  [[ "$(sums "$W/playbad")" == "$before" ]] || fail "playbad ${play%%:*}: files changed"
done
run "$W/playbad"; grep -q 'playback: 1 join(s) played with 0 decoding error' "$W/log" || fail "playbad: a good file was not played: $(cat "$W/log")"
# healthy streams that decoders are noisy about: open GOP with B-pyramid, and HEVC across a gap
"$FFMPEG" -nostdin -v error -y -f lavfi -i "testsrc2=size=320x180:rate=25,noise=alls=25:allf=t:all_seed=11" -f lavfi -i "anoisesrc=r=48000:seed=11:a=0.3" -t 48 \
  -c:v libx264 -preset veryfast -g 50 -x264-params open-gop=1:bframes=3 -b:v 700k -c:a aac -b:a 96k -ac 2 -f mpegts "$W/opengop.ts" || fail "open GOP stream"
"$FFMPEG" -nostdin -v error -y -f lavfi -i "testsrc2=size=320x180:rate=25,noise=alls=25:allf=t:all_seed=12" -f lavfi -i "anoisesrc=r=48000:seed=12:a=0.3" -t 48 \
  -c:v libx265 -preset ultrafast -x265-params keyint=50:log-level=none -b:v 700k -c:a aac -b:a 96k -ac 2 -f mpegts "$W/hevc.ts" || fail "HEVC stream"
scen opengop "0_600_-_opengop" "300_1000_.part2_opengop"
scen hevcgap "0_400_-_hevc" "600_1000_.part2_hevc"
for s in opengop hevcgap; do run "$W/$s"; [[ ! -e "$W/$s/$BASE.part2.mkv" ]] || fail "$s: not joined: $(cat "$W/log")"; done
# a disk without room for the copy is not filled, and the recording is tried again later
scen fulldisk "0_300_-" "0_1000_.part2"
mkdir -p "$W/small-df"; printf '#!/bin/bash\necho header; echo "x 1 1 1000 1%% /"\n' > "$W/small-df/df"; chmod +x "$W/small-df/df"
before="$(sums "$W/fulldisk")"; PATH="$W/small-df:$PATH" run "$W/fulldisk"
grep -q 'not enough free space to put' "$W/log" || fail "fulldisk: not refused: $(cat "$W/log")"
[[ "$(sums "$W/fulldisk")" == "$before" ]] || fail "fulldisk: files changed"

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

# The memory Linux uses for the files that were read is released for every piece, also when nothing was joined.
mkdir -p "$W/fake-dd"; printf '#!/bin/bash\necho "$*" >> "%s/dd.log"\n' "$W" > "$W/fake-dd/dd"; chmod +x "$W/fake-dd/dd"; : > "$W/dd.log"
PATH="$W/fake-dd:$PATH" run "$W/scheduled"
for f in "$W/scheduled"/*.mkv; do
  grep -qF "if=$f of=/dev/null iflag=nocache count=0" "$W/dd.log" || fail "memory: not released for ${f##*/}: $(cat "$W/dd.log")"
done

# An unreadable schedule in loop mode must release the scan lock for a later one-shot scan.
mkdir -p "$W/loop-rec" "$W/loop-work"
echo '{broken' > "$W/loop-rec/schedules.json"
STITCH_FIRST_DELAY=0 STITCH_INTERVAL=60 bash "$SCRIPT" --dir "$W/loop-rec" --config /nonexistent --work "$W/loop-work" > "$W/loop.log" 2>&1 &
loop_pid=$!
for _ in {1..50}; do grep -q 'cannot read schedules.json' "$W/loop.log" && break; sleep 0.1; done
grep -q 'cannot read schedules.json' "$W/loop.log" || { kill "$loop_pid" 2>/dev/null || true; wait "$loop_pid" 2>/dev/null || true; fail "loop lock: first scan did not reach schedule failure"; }
bash "$SCRIPT" --dir "$W/empty-recordings" --config /nonexistent --work "$W/loop-work" --once > "$W/loop-second.log" 2>&1
kill "$loop_pid" 2>/dev/null || true
wait "$loop_pid" 2>/dev/null || true
grep -q 'scan: 0 recording file(s)' "$W/loop-second.log" || fail "loop lock: unreadable schedule scan retained the lock: $(cat "$W/loop-second.log")"

echo "stitch test passed: overlapping, chained and catch-up parts equal the original stream; parts without overlap joined and checked; other streams, running, recent and dry-run left untouched; metadata and marks handled; second scan finds nothing"
