#!/bin/bash
# Test for the FFmpeg wrapper's remux of a finished recording (.ts to .mkv) and its
# pass-through of every other command. No network. FFMPEG_REAL and FFPROBE point at stand-in
# scripts; the last part converts made-up recordings with the image's real FFmpeg. Fails unless:
#   a remux        -> one run with the server's arguments unchanged, written to a hidden
#                     temporary file that is then renamed to the .mkv;
#   copy fails     -> its temporary file deleted, then a copy of usable streams ("-map N"
#                     turned into "-map N:u", -dn), then the same with AAC audio and -sn;
#   all three fail -> the third run's exit code, nothing left;
#   each AAC input audio stream n -> -bsf:a:n aac_adtstoasc in A and B, never in C;
#   FFmpeg exits 0 with an empty or unreadable output, or one without the input's video
#     or audio -> counted as a failure;
#   an output without the input's video packets, an input that cannot be read to its end or
#     described, an output the disk refuses -> a failure, and the server keeps the .ts;
#   a recording in which another picture or sound stream starts part-way, or whose picture or sound
#     moves between the streams it lists -> a failure, as the .mkv would hold only a part; streams
#     side by side are fine;
#   an existing .mkv -> never deleted by a failing, stopped or killed run; one newer than the .ts
#     counts as done only if it holds the whole recording;
#   a bitrate setting that is not a bitrate -> 384k, noted in the log;
#   -n             -> no -y added; an existing .mkv kept and exit 0 without a run (as FFmpeg);
#   too little space -> exit 1 and no FFmpeg run; free space unreadable or slow -> goes ahead;
#   a dead run's leftover -> removed before the space check;
#   no usable TMPDIR -> the remux still works (helper answers never go through files);
#   anything else  -> exec of the real FFmpeg (same process id) with the arguments unchanged;
#   a stop signal (TERM, INT, HUP, USR1, USR2, ALRM, PIPE) -> exit 128 + signal number,
#     nothing left running, only this run's temporary file removed, also during ffprobe;
#   the wrapper SIGKILLed -> FFmpeg stops, nothing under the final name, and the next run
#     removes the leftover temporary file (but never one whose process still exists);
#   a stop followed at once by a new run of the same remux -> the new .mkv is complete;
#   a stop after the rename -> the finished .mkv stays;
#   provider credentials in a command line -> masked in the log, unchanged for FFmpeg.
# It also checks libfdk_aac mapping, sourcing, logging, the bounded FFmpeg output in the
# log and log rotation with many wrappers at once.
#
# Usage: remux.test.sh [path to ffmpeg-wrapper.sh]

set -uo pipefail
FFW="$(realpath "${1:-/usr/local/bin/ffmpeg}")"
W="$(mktemp -d)"
cleanup(){
  local p
  for p in "$W"/pid.*; do [[ -s "$p" ]] && kill -KILL "$(cat "$p")" 2>/dev/null; done
  cd / && rm -rf "$W"
}
trap cleanup EXIT
fail(){ echo "remux test FAILED: $*" >&2; exit 1; }
# Anything written to a relative path by mistake lands in the test folder.
cd "$W" || exit 1

# Stand-in FFmpeg. Each run appends one line to $W/calls:
#   "<run number>|<final .mkv existed at start: yes/no>|<arguments>"
# and creates $W/outexisted.<run> if its own output already existed. The output is the
# last argument without its "file:" prefix; only a .mkv output is ever written. The
# behavior of run N comes from line N of $W/plan:
#   ok        write "GOOD <run number>" to the output, exit 0 (the default)
#   okempty   exit 0 without writing anything
#   okbad     write "NOSTREAMS", exit 0 (the stand-in ffprobe finds no stream in it)
#   okvideo   write "VONLY", exit 0 (the stand-in ffprobe finds only a video stream)
#   okshort   write "SHORT", exit 0 (video and audio, but only 300 of 9000 video packets)
#   okmute    write "MUTE", exit 0 (every packet, but only a quarter of the sound decodes)
#   <number>  write "partial" to the output, then exit with that code
#   early:<n> exit <n> without touching the output (like an unreadable input)
#   hang      write "partial", record the process id in $W/pid.ffmpeg, wait
#   slowstop  like hang, but on TERM keep writing for 2 s more, then exit 255
# FAKE_FINAL names the final .mkv whose existence is recorded; FAKE_LINES makes the run
# print that many numbered lines (and a carriage-return progress line) on stderr; FAKE_SAYS is
# printed there as it is.
cat > "$W/fake-ffmpeg" <<'EOF'
#!/bin/bash
W="${FAKE_DIR:?}"
if [[ "${1:-}" == -hide_banner && "${2:-}" == -encoders ]]; then
  echo " A....D aac                  AAC (Advanced Audio Coding)"
  [[ -e "$W/has-fdk" ]] && echo " A....D libfdk_aac           Fraunhofer FDK AAC"
  exit 0
fi
# The look for streams that start late: the first word of the recording says which.
if [[ "$*" == *" -i pipe:0 "*" -f null -" ]]; then
  case "$(head -c 5 | tr -d '\0 ')" in VLATE) echo "[in#0/mpegts @ 0x1] New video stream with index 2 at pos:500000 and DTS:41.4s" >&2 ;; esac
  cat > /dev/null; exit 0
fi
# The sound of a file, decoded: MUTE decodes to a quarter of it.
if [[ "$*" == *" -f u8 pipe:1" ]]; then
  while [[ $# -gt 0 && "$1" != -i ]]; do shift; done
  case "$(head -c 4 "${2#file:}" | tr -d '\0')" in MUTE) head -c 200000 /dev/zero ;; *) head -c 800000 /dev/zero ;; esac
  exit 0
fi
out="${!#}"; out="${out#file:}"
[[ "${out,,}" == *.mkv ]] || out=/dev/null
n=$(( $(wc -l < "$W/calls" 2>/dev/null || echo 0) + 1 ))
existed=no; [[ -n "${FAKE_FINAL:-}" && -e "$FAKE_FINAL" ]] && existed=yes
[[ "$out" != /dev/null && -e "$out" ]] && : > "$W/outexisted.$n"
printf '%s|%s|%s\n' "$n" "$existed" "$*" >> "$W/calls"
echo "fake ffmpeg run $n on stdout"
echo "fake ffmpeg run $n on stderr" >&2
[[ -z "${FAKE_SAYS:-}" ]] || echo "$FAKE_SAYS" >&2
for ((k = 1; k <= ${FAKE_LINES:-0}; k++)); do echo "line $k" >&2; done
[[ ${FAKE_LINES:-0} -gt 0 ]] && printf 'frame=1\rframe=2\rframe=3 last\n' >&2
echo "$$" > "$W/lastpid"
step="$(sed -n "${n}p" "$W/plan" 2>/dev/null)"
case "$step" in
  ''|ok) printf 'GOOD %s' "$n" > "$out"; exit 0 ;;
  okempty) exit 0 ;;
  okbad) printf 'NOSTREAMS' > "$out"; exit 0 ;;
  okvideo) printf 'VONLY' > "$out"; exit 0 ;;
  okmute) printf 'MUTE' > "$out"; exit 0 ;;
  okshort) printf 'SHORT' > "$out"; exit 0 ;;
  early:*) exit "${step#early:}" ;;
  hang) printf 'partial' > "$out"; echo "$$" > "$W/pid.ffmpeg"; exec sleep 600 ;;
  slowstop) exec 3> "$out"; echo "$$" > "$W/pid.ffmpeg"
     trap 'for i in $(seq 20); do printf x >&3; sleep 0.1; done; exit 255' TERM
     while :; do printf x >&3; sleep 0.1; done ;;
  *) printf 'partial' > "$out"; exit "$step" ;;
esac
EOF
# Stand-in ffprobe: "GOOD..." has a video and an audio stream and 4 s, "VONLY" only the
# video, "NOSTREAMS" none, an input starting "AVIN" lists h264 video and two AAC audio
# streams, "MIXIN" h264, AC-3 and AAC, "VIN" only h264, "PROGIN" (MPEG-TS) h264, AAC, AC-3,
# AAC and MP2 listed twice (program and streams), anything else cannot be read. With
# PROBE_SLEEP it first records its process id and sleeps (output checks only). Every call is
# counted in $W/probes.
cat > "$W/fake-ffprobe" <<'EOF'
#!/bin/bash
f="${!#}"; f="${f#file:}"
echo "$*" >> "${FAKE_DIR:?}/probes"
# Every packet of the recording, through a pipe: the first word of the file says how its streams lie.
if [[ "$*" == *packet=codec_type* ]]; then
  t="$(head -c 6 | tr -d '\0 ')"; cat > /dev/null
  awk -v t="$t" 'BEGIN { for (i = 0; i < 9000; i++) {
      half = i >= 4500
      print "video," (t == "VSPLIT" && half ? 2 : 0)
      if (t == "SIDES") { print "video,2"; if (i % 200 == 0) print "video,4" }
      if (i % 3 < 2) { print "audio," (t == "ASPLIT" && half ? 3 : 1); if (t == "SIDES" && half) print "audio,3" } } }'
  exit 0
fi
# Counting packets: the file comes in through a pipe.
if [[ "$*" == *count_packets* ]]; then
  t="$(head -c 5 | tr -d '\0')"; cat > /dev/null
  [[ "$t" == SHORT ]] && printf '0,video,300\n1,audio,6000\n' || printf '0,video,9000\n1,audio,6000\n\n0,video,9000\n1,audio,6000\n'
  exit 0
fi
if [[ -n "${PROBE_SLEEP:-}" && "$f" == *.mkv ]]; then echo "$$" > "$FAKE_DIR/pid.probe"; sleep "$PROBE_SLEEP"; fi
case "$(head -c 9 "$f" 2>/dev/null)" in
  GOOD*|SHORT|MUTE) printf 'index=0\ncodec_type=video\nindex=1\ncodec_type=audio\nduration=4.000000\n' ;;
  VONLY) printf 'index=0\ncodec_type=video\nduration=4.000000\n' ;;
  AVIN) printf '0,h264,video\n1,aac,audio\n2,aac,audio\n' ;;
  MIXIN) printf '0,h264,video\n1,ac3,audio\n2,aac,audio\n' ;;
  VSPLIT*) printf '0,h264,video\n1,ac3,audio\n2,h264,video\n\n0,h264,video\n1,ac3,audio\n2,h264,video\n' ;;
  ASPLIT*) printf '0,h264,video\n1,ac3,audio\n3,ac3,audio\n' ;;
  SIDES*) printf '0,h264,video\n1,ac3,audio\n2,h264,video\n3,ac3,audio\n4,h264,video\n' ;;
  PLAIN*|VLATE*) printf '0,h264,video\n1,ac3,audio\n' ;;
  TTIN) printf '0,h264,video\n1,ac3,audio\n2,dvb_teletext,subtitle\n' ;;
  VIN) printf '0,h264,video\n' ;;
  PROGIN) printf '0,h264,video\n1,aac,audio\n2,ac3,audio\n3,aac,audio\n4,mp2,audio\n\n0,h264,video\n1,aac,audio\n2,ac3,audio\n3,aac,audio\n4,mp2,audio\n' ;;
  NOSTREAMS) printf 'duration=N/A\n' ;;
  *) echo "$f: Invalid data found when processing input" >&2; exit 1 ;;
esac
EOF
chmod +x "$W/fake-ffmpeg" "$W/fake-ffprobe"

ENV=(FAKE_DIR="$W" FFMPEG_REAL="$W/fake-ffmpeg" FFPROBE="$W/fake-ffprobe" GPU_LIB=/nonexistent SNAPPIER_GPU=none)
XENV=()   # extra VAR=value words for the next wrap / wrap_bg
# Runs the wrapper as a program. Sets RC; the wrapper's own stdout and stderr go to
# $W/stdout and $W/stderr.
wrap(){
  : > "$W/calls"; : > "$W/probes"; rm -f "$W/lastpid" "$W"/outexisted.*
  env "${ENV[@]}" LOG_FILE="${LOGF:-$W/log}" FAKE_FINAL="$OUT" "${XENV[@]}" \
      bash "$FFW" "$@" > "$W/stdout" 2> "$W/stderr"
  RC=$?
}
# Starts the wrapper in the background with default signal dispositions (as Node starts
# it; a background job of this script would otherwise ignore INT). Sets WP.
wrap_bg(){
  : > "$W/calls"; rm -f "$W/pid.ffmpeg" "$W/pid.probe"
  env --default-signal "${ENV[@]}" LOG_FILE="$W/log" FAKE_FINAL="$OUT" "${XENV[@]}" \
      bash "$FFW" "$@" > /dev/null 2>&1 &
  WP=$!
}
wait_file(){ local _; for _ in $(seq 100); do [[ -s "$1" ]] && return 0; sleep 0.05; done; return 1; }
calls(){ wc -l < "$W/calls"; }
call(){ sed -n "${1}p" "$W/calls" | cut -d'|' -f3-; }
existed(){ sed -n "${1}p" "$W/calls" | cut -d'|' -f2; }
has()  { [[ " $1 " == *" $2 "* ]] || fail "$3: expected '$2' in: $1"; }
hasnt(){ [[ " $1 " != *" $2 "* ]] || fail "$3: did not expect '$2' in: $1"; }
plan(){ printf '%s\n' "$@" > "$W/plan"; }
# The temporary files (of any run) for the .mkv $1.
temps(){ local d b; d="$(dirname "$1")"; b="$(basename "$1")"; compgen -G "$d/.ffmpeg-wrapper/.$b.ffmpeg-wrapper-*.mkv"; }
no_temps(){ [[ -z "$(temps "$1")" ]] || fail "$2: a temporary file was left: $(temps "$1")"; }

mkdir -p "$W/rec" "$W/bin"
IN="$W/rec/show.ts"; OUT="$W/rec/show.mkv"
{ printf 'PLAIN'; head -c 4096 /dev/zero; } > "$IN"
# An .mkv newer than its .ts counts as done; most tests here put an older one in place.
touch -d '1 day' "$IN"
LOOK="-analyzeduration 30000000 -probesize 50000000"
OUTOPT="-dn -max_muxing_queue_size 4096"
TMPRE="file:$W/rec/\.ffmpeg-wrapper/\.show\.mkv\.ffmpeg-wrapper-[0-9]+\.mkv"

# 1. A remux: one run, the server's arguments unchanged and -y before the temporary output,
#    which ends up renamed to the .mkv. ffprobe runs four times: the input's streams, the
#    output check, and the video packets of both.
plan ok; rm -f "$OUT"
wrap -hide_banner -i "$IN" -map 0 -c copy "$OUT"
[[ $RC -eq 0 ]] || fail "remux exited $RC"
[[ $(calls) -eq 1 ]] || fail "remux: expected one FFmpeg run, got $(calls)"
c="$(call 1)"
[[ "$c" =~ ^"-hide_banner -i $IN -map 0 -c copy -y "$TMPRE$ ]] || fail "remux arguments: $c"
[[ $(wc -l < "$W/probes") -eq 4 ]] || fail "remux: expected four ffprobe runs, got $(wc -l < "$W/probes")"
[[ "$(cat "$OUT" 2>/dev/null)" == "GOOD 1" ]] || fail "remux: the .mkv does not hold the run's output"
no_temps "$OUT" "remux"
[[ ! -s "$W/stdout" && ! -s "$W/stderr" ]] || fail "remux printed to stdout/stderr: $(cat "$W/stdout" "$W/stderr")"
grep -q 'fake ffmpeg run 1 on stderr' "$W/log" || fail "FFmpeg's output did not go to the log"
grep -q 'Check passed: 2 stream' "$W/log" || fail "the output check was not logged"

# 4. Copy fails: A's temporary file deleted before B. B copies video and audio of the usable
#    streams ("-map 0" turned into "-map 0:u", no subtitle copy, -dn); C is B with the
#    audio encoded to AAC (no audio filter) and subtitles dropped.
plan 1 ok; rm -f "$OUT"
wrap -i "$IN" -map 0 -c copy -c:s copy "$OUT"
[[ $RC -eq 0 ]] || fail "fallback remux exited $RC"
[[ $(calls) -eq 2 ]] || fail "fallback: expected two runs, got $(calls)"
[[ ! -e "$W/outexisted.2" ]] || fail "fallback: attempt A's temporary file was not deleted before attempt B"
c="$(call 2)"
[[ "$c" =~ ^"$LOOK -i $IN -map 0:u -c:v copy -c:a copy $OUTOPT -y "$TMPRE$ ]] || fail "attempt B arguments: $c"
[[ "$(cat "$OUT")" == "GOOD 2" ]] || fail "fallback: the .mkv is not attempt B's output"
no_temps "$OUT" "fallback"
plan 1 1 ok; rm -f "$OUT"
wrap -i "$IN" -map 0 -c copy -c:s copy "$OUT"
[[ $RC -eq 0 && $(calls) -eq 3 && ! -e "$W/outexisted.3" && "$(cat "$OUT")" == "GOOD 3" ]] || fail "attempt C: exit $RC, $(calls) runs"
c="$(call 3)"
[[ "$c" =~ ^"$LOOK -i $IN -map 0:u -c:v copy -c:a aac -b:a 384k -sn $OUTOPT -y "$TMPRE$ ]] || fail "attempt C arguments: $c"
no_temps "$OUT" "attempt C"
# An explicit audio copy option stays in B and is dropped in C; video options stay. Only a
# whole-input map gets ":u"; a map that names streams stays as given.
plan 1 1 ok; rm -f "$OUT"
wrap -i "$IN" -map 1 -map 0:v -map 0:a:0 -c:v copy -c:a copy -c:s copy "$OUT"
[[ "$(call 1)" == "-i $IN -map 1 -map 0:v -map 0:a:0 -c:v copy -c:a copy -c:s copy -y file:"* ]] \
  || fail "attempt A must keep the server's arguments: $(call 1)"
[[ "$(call 2)" == "$LOOK -i $IN -map 1:u -map 0:v -map 0:a:0 -c:v copy -c:a copy $OUTOPT -y "* ]] \
  || fail "attempt B with -c:a copy and stream maps: $(call 2)"
[[ "$(call 3)" == "$LOOK -i $IN -map 1:u -map 0:v -map 0:a:0 -c:v copy -c:a aac -b:a 384k -sn $OUTOPT -y "* ]] \
  || fail "attempt C with -c:a copy and stream maps: $(call 3)"
# No -map from the server: B and C take every usable stream.
plan 1 1 ok; rm -f "$OUT"
wrap -i "$IN" -c copy "$OUT"
[[ "$(call 2)" == "$LOOK -i $IN -c:v copy -c:a copy -map 0:u $OUTOPT -y "* ]] || fail "attempt B without -map: $(call 2)"
[[ "$(call 3)" == "$LOOK -i $IN -c:v copy -map 0:u -c:a aac "* ]] || fail "attempt C without -map: $(call 3)"

# 4b. Bitrate settings: REMUX_AUDIO_BITRATE, then the older CATCHUP_AUDIO_BITRATE.
plan 1 1 ok; rm -f "$OUT"
XENV=(REMUX_AUDIO_BITRATE=192k CATCHUP_AUDIO_BITRATE=256k); wrap -i "$IN" -map 0 -c copy "$OUT"; XENV=()
has "$(call 3)" "-b:a 192k" "REMUX_AUDIO_BITRATE"
plan 1 1 ok; rm -f "$OUT"
XENV=(CATCHUP_AUDIO_BITRATE=256k); wrap -i "$IN" -map 0 -c copy "$OUT"; XENV=()
has "$(call 3)" "-b:a 256k" "CATCHUP_AUDIO_BITRATE"

for bad in high 384kbps 384m 0 0k -1 ""; do
  plan 1 1 ok; rm -f "$OUT"; : > "$W/log"
  XENV=(REMUX_AUDIO_BITRATE="$bad"); wrap -i "$IN" -map 0 -c copy "$OUT"; XENV=()
  has "$(call 3)" "-b:a 384k" "REMUX_AUDIO_BITRATE='$bad'"
  [[ -z "$bad" ]] || grep -q "'$bad' is not a bitrate" "$W/log" || fail "REMUX_AUDIO_BITRATE='$bad': not logged"
done
for good in 96k 1.5M 256000; do
  plan 1 1 ok; rm -f "$OUT"; XENV=(REMUX_AUDIO_BITRATE="$good"); wrap -i "$IN" -map 0 -c copy "$OUT"; XENV=()
  has "$(call 3)" "-b:a $good" "REMUX_AUDIO_BITRATE='$good'"
done

# 5. All fail: C's exit code, nothing at the output path, no temporary file.
plan 3 5 7; rm -f "$OUT"
wrap -i "$IN" -map 0 -c copy "$OUT"
[[ $RC -eq 7 ]] || fail "all attempts failing: expected exit 7 (attempt C), got $RC"
[[ $(calls) -eq 3 ]] || fail "all attempts failing: expected three runs, got $(calls)"
[[ ! -e "$OUT" ]] || fail "all attempts failing: something was left at the output path"
no_temps "$OUT" "all attempts failing"
grep -q 'exit code 7' "$W/log" || fail "the log does not show attempt C's exit code"

# 5b. FFmpeg exits 0 but the output is missing, empty or unreadable: that attempt failed.
plan okempty ok; rm -f "$OUT"
wrap -i "$IN" -map 0 -c copy "$OUT"
[[ $RC -eq 0 && $(calls) -eq 2 && "$(cat "$OUT")" == "GOOD 2" ]] || fail "A exit 0 without output: exit $RC, $(calls) runs"
plan okbad okbad okbad; rm -f "$OUT"
wrap -i "$IN" -map 0 -c copy "$OUT"
[[ $RC -eq 1 && $(calls) -eq 3 && ! -e "$OUT" ]] || fail "all exit 0 with no streams: expected exit 1, nothing left; got $RC"
no_temps "$OUT" "unreadable outputs"
grep -q "Check failed: ffprobe found 0 stream" "$W/log" || fail "a failed output check was not logged"
# The input has video and audio, the output only video: that attempt failed.
printf 'AVIN' > "$W/rec/av.ts"; plan okvideo ok; rm -f "$OUT"
wrap -i "$W/rec/av.ts" -map 0 -c copy "$OUT"
[[ $RC -eq 0 && $(calls) -eq 2 && "$(cat "$OUT")" == "GOOD 2" ]] || fail "output without the input's audio: exit $RC, $(calls) runs"
grep -q "and no audio in the output" "$W/log" || fail "a missing audio stream was not logged"
# FFmpeg stops at a read error and still exits 0: an output without most of the input's video
# packets failed, and the .mkv that is there stays.
printf 'OLD' > "$OUT"; plan okshort okshort okshort
wrap -i "$IN" -map 0 -c copy "$OUT"
[[ $RC -eq 1 && $(calls) -eq 3 && "$(cat "$OUT")" == OLD ]] || fail "outputs cut short: expected exit 1 and the old .mkv, got $RC"
grep -q "holds 300 of the input's 9000 video packets" "$W/log" || fail "an output cut short was not logged"
no_temps "$OUT" "outputs cut short"
# Every packet is there, but the sound stops decoding part-way (an AAC channel change): A and B
# failed, and C encodes the sound anew.
plan okmute okmute ok; wrap -i "$IN" -map 0 -c copy "$OUT"
[[ $RC -eq 0 && $(calls) -eq 3 && "$(cat "$OUT")" == "GOOD 3" ]] || fail "sound lost in the copy: exit $RC, $(calls) runs"
grep -q "plays 25 s of the input's 100 s of sound" "$W/log" || fail "lost sound was not logged"
printf 'OLD' > "$OUT"
# The input cannot be read to its end (a stand-in cat that fails, as on a bad sector or a lost
# share): exit 1 after one attempt, whatever FFmpeg made of it.
printf '#!/bin/bash\n/bin/cat "$@"\n[[ "$*" != *show.ts ]]\n' > "$W/bin/cat"; chmod +x "$W/bin/cat"
plan ok ok ok; XENV=(PATH="$W/bin:$PATH"); wrap -i "$IN" -map 0 -c copy "$OUT"; XENV=()
[[ $RC -eq 1 && $(calls) -eq 1 && "$(cat "$OUT")" == OLD ]] || fail "input not readable to its end: exit $RC, $(calls) runs"
rm -f "$W/bin/cat"
# The disk refuses the data when it is written out: a failure. A file system without that
# request: not one.
printf '#!/bin/bash\necho "sync: error syncing: ${SYNC_SAYS}" >&2; exit 1\n' > "$W/bin/sync"; chmod +x "$W/bin/sync"
plan ok ok ok; XENV=(PATH="$W/bin:$PATH" SYNC_SAYS="No space left on device"); wrap -i "$IN" -map 0 -c copy "$OUT"; XENV=()
[[ $RC -eq 1 && "$(cat "$OUT")" == OLD ]] || fail "disk full at write-out: exit $RC"
plan ok; XENV=(PATH="$W/bin:$PATH" SYNC_SAYS="Invalid argument"); wrap -i "$IN" -map 0 -c copy "$OUT"; XENV=()
[[ $RC -eq 0 && "$(cat "$OUT")" == "GOOD 1" ]] || fail "file system without fsync: exit $RC"
rm -f "$W/bin/sync" "$OUT"
# All streams are listed from the start, but the picture or the sound moves from one to another: each
# track of a copy holds a part. Streams side by side, or one that starts later, are not that.
for t in VSPLIT:picture ASPLIT:sound; do
  printf '%s' "${t%:*}" > "$W/rec/split.ts"; plan ok ok ok; rm -f "$OUT"
  wrap -i "$W/rec/split.ts" -map 0 -c copy "$OUT"
  [[ $RC -eq 1 && $(calls) -eq 3 && ! -e "$OUT" ]] || fail "${t#*:} split over two streams: exit $RC, $(calls) runs"
  grep -q "recording's ${t#*:} is split over several streams" "$W/log" || fail "${t#*:} split over two streams: not logged"
  grep -q 'the .ts is kept' "$W/stderr" || fail "${t#*:} split over two streams: not said on stderr"
  no_temps "$OUT" "${t#*:} split over two streams"
done
# A stream that starts late: one attempt, and the .ts is kept.
printf 'VLATE' > "$W/rec/split.ts"; plan ok ok ok; rm -f "$OUT"; wrap -i "$W/rec/split.ts" -map 0 -c copy "$OUT"
[[ $RC -eq 1 && $(calls) -eq 1 && ! -e "$OUT" ]] || fail "a picture that starts late: exit $RC, $(calls) runs"
grep -q "another video stream starts part-way" "$W/log" || fail "a picture that starts late: not logged"
XENV=(FAKE_SAYS=$'  Stream #0:0 -> #0:0 (copy)\n  Stream #0:1 -> #0:1 (copy)')
printf 'SIDES' > "$W/rec/split.ts"; plan ok; rm -f "$OUT"; wrap -i "$W/rec/split.ts" -map 0 -c copy "$OUT"; XENV=()
[[ $RC -eq 0 && "$(cat "$OUT")" == "GOOD 1" ]] || fail "streams side by side: exit $RC"
rm -f "$W/rec/split.ts" "$OUT"
# An .mkv newer than the .ts: kept without a run when it is whole, made again when it is not.
touch -d '1 hour ago' "$IN"; printf 'GOOD 0' > "$OUT"; plan ok; wrap -i "$IN" -map 0 -c copy "$OUT"
[[ $RC -eq 0 && $(calls) -eq 0 && "$(cat "$OUT")" == "GOOD 0" ]] || fail "a whole .mkv newer than the .ts: exit $RC, $(calls) runs"
for bad in SHORT MUTE; do
  printf '%s' "$bad" > "$OUT"; plan ok; wrap -i "$IN" -map 0 -c copy "$OUT"
  [[ $RC -eq 0 && $(calls) -eq 1 && "$(cat "$OUT")" == "GOOD 1" ]] || fail "a cut-off .mkv ($bad) newer than the .ts: exit $RC, $(calls) runs"
  printf '%s' "$bad" > "$OUT"; plan 1 1 1; wrap -i "$IN" -map 0 -c copy "$OUT"
  [[ $RC -ne 0 && "$(cat "$OUT")" == "$bad" ]] || fail "a cut-off .mkv ($bad), every attempt failing: exit $RC"
done
touch -d '1 day' "$IN"; rm -f "$OUT"
# ffprobe cannot describe the input: nothing could be checked, so nothing is run.
printf 'UNKNOWN' > "$W/rec/odd.ts"; plan ok
wrap -i "$W/rec/odd.ts" -map 0 -c copy "$OUT"
[[ $RC -eq 1 && $(calls) -eq 0 && ! -e "$OUT" ]] || fail "input that ffprobe cannot read: exit $RC, $(calls) runs"
rm -f "$W/rec/odd.ts"
# The ADTS filter: in A and B for each AAC audio stream (its index among the audio streams).
plan 1 1 ok; rm -f "$OUT"; wrap -i "$W/rec/av.ts" -map 0 -c copy "$OUT"
for n in 1 2; do has "$(call $n)" "-bsf:a:0 aac_adtstoasc -bsf:a:1 aac_adtstoasc" "AAC input, attempt $n"; done
[[ "$(call 3)" != *bsf* ]] || fail "AAC input, attempt C: the ADTS filter was added"
printf 'MIXIN' > "$W/rec/mix.ts"; printf 'VIN' > "$W/rec/v.ts"
plan 1 1 ok; rm -f "$OUT"; wrap -i "$W/rec/mix.ts" -map 0 -c copy "$OUT"
for n in 1 2; do has "$(call $n)" "-bsf:a:1 aac_adtstoasc" "AC-3 + AAC input, attempt $n"; done
[[ "$(cat "$W/calls")" != *bsf:a:0* && "$(call 3)" != *bsf* ]] || fail "AC-3 + AAC input: filter on the AC-3 stream or in C"
plan 1 1 ok; rm -f "$OUT"; wrap -i "$W/rec/v.ts" -map 0 -c copy "$OUT"
[[ $(calls) -eq 3 && "$(cat "$W/calls")" != *bsf* ]] || fail "v.ts: the ADTS filter was added"
# MPEG-TS: the probe lists every stream in its program and again on its own; each counts once.
printf 'PROGIN' > "$W/rec/prog.ts"
plan 1 1 ok; rm -f "$OUT"; wrap -i "$W/rec/prog.ts" -map 0 -c copy "$OUT"
for n in 1 2; do
  b=$(grep -oE 'bsf:a:[0-9]+' <<< "$(call $n)" | tr '\n' ' ')
  [[ "$b" == "bsf:a:0 bsf:a:2 " ]] || fail "program + stream entries, attempt $n: filter slots '$b' (expected 0 and 2)"
done
[[ "$(call 3)" != *bsf* ]] || fail "program + stream entries, attempt C: the ADTS filter was added"
rm -f "$W/rec/av.ts" "$W/rec/mix.ts" "$W/rec/v.ts" "$W/rec/prog.ts"

# DVB teletext is left out of B, by its stream number.
printf 'TTIN' > "$W/rec/tt.ts"; plan 1 ok; rm -f "$OUT"; wrap -i "$W/rec/tt.ts" -c copy "$OUT"
[[ $RC -eq 0 && "$(call 1)" != *"-map -0"* ]] || fail "teletext, attempt A: exit $RC: $(call 1)"
has "$(call 2)" "-map 0:u -map -0:2" "teletext, attempt B"
rm -f "$W/rec/tt.ts" "$OUT"
# A name near the limit of 255 bytes still gets a temporary file, removed like any other.
long="$W/rec/$(printf 'x%.0s' {1..251}).mkv"; plan ok; wrap -i "$IN" -map 0 -c copy "$long"
[[ $RC -eq 0 && "$(cat "$long")" == "GOOD 1" ]] || fail "a 255-byte name: exit $RC"
[[ -z "$(compgen -G "$W/rec/.ffmpeg-wrapper/.*")" ]] || fail "a 255-byte name: a temporary file was left"
rm -f "$long"

# 5c. An existing .mkv is never deleted by a failing run, and a good run replaces it.
for p in "early:1 early:1 early:1" "3 5 7" "okbad okbad okbad"; do
  printf 'OLD' > "$OUT"; read -ra P <<< "$p"; plan "${P[@]}"
  wrap -i "$IN" -map 0 -c copy "$OUT"
  [[ $RC -ne 0 && "$(cat "$OUT")" == OLD ]] || fail "plan '$p': the existing .mkv was changed or removed (exit $RC)"
  [[ "$(existed 1)" == yes ]] || fail "plan '$p': the final .mkv was moved away during the run"
  no_temps "$OUT" "plan '$p'"
done
plan ok; wrap -i "$IN" -map 0 -c copy "$OUT"
[[ $RC -eq 0 && "$(cat "$OUT")" == "GOOD 1" ]] || fail "a good run did not replace the existing .mkv"

# 5d. -n from the server: no -y added; an existing .mkv is kept, FFmpeg is not run and the
#     exit code is 0 (FFmpeg 8.1 and 9.0 also exit 0 with "File exists").
plan ok; rm -f "$OUT"
wrap -n -i "$IN" -map 0 -c copy "$OUT"
[[ $RC -eq 0 && "$(cat "$OUT")" == "GOOD 1" ]] || fail "-n without an existing .mkv: exit $RC"
hasnt "$(call 1)" "-y" "-n remux"; has "$(call 1)" "-n" "-n remux"
printf 'OLD' > "$OUT"; plan ok
wrap -n -i "$IN" -map 0 -c copy "$OUT"
[[ $RC -eq 0 && $(calls) -eq 0 && "$(cat "$OUT")" == OLD ]] || fail "-n with an existing .mkv: exit $RC, $(calls) runs"
rm -f "$OUT"

# 6. Not enough space: a sparse input far larger than any disk. Exit 1, no run.
# (Some file systems refuse such sizes; then this check is skipped, with a note.)
BIG="$W/rec/huge.ts"
if truncate -s 900T "$BIG" 2>/dev/null || truncate -s 8T "$BIG" 2>/dev/null; then
  plan ok; rm -f "$OUT"
  wrap -i "$BIG" -map 0 -c copy "$OUT"
  [[ $RC -eq 1 ]] || fail "not enough space: expected exit 1, got $RC"
  [[ $(calls) -eq 0 ]] || fail "not enough space: FFmpeg ran anyway: $(call 1)"
  grep -q 'Space check failed' "$W/log" || fail "not enough space: not logged"
  rm -f "$BIG"
else
  echo "remux test: cannot make a large sparse file here, space check skipped" >&2
fi
# Free space unreadable (output folder missing): the remux goes ahead.
plan ok
wrap -i "$IN" -map 0 -c copy "$W/no-such-dir/show.mkv"
[[ $(calls) -ge 1 ]] || fail "unreadable free space: FFmpeg was not run"
grep -q 'Space check skipped' "$W/log" || fail "unreadable free space: not logged"
# df is not used: a df that misreads a mount whose source name has a space changes nothing.
printf '#!/bin/bash\necho "Filesystem 1-blocks Used Available Capacity Mounted on"\necho "nas:/volume1/TV Recordings 104857600 0 104857600 0%% /x"\n' > "$W/bin/df"
chmod +x "$W/bin/df"; plan ok; rm -f "$OUT"
XENV=(PATH="$W/bin:$PATH"); wrap -i "$IN" -map 0 -c copy "$OUT"; XENV=()
[[ $RC -eq 0 && $(calls) -eq 1 ]] || fail "space check with a df stand-in: exit $RC"
grep -q 'Space check passed' <<< "$(grep 'Space check' "$W/log" | tail -1)" || fail "free space not read with statfs"
# A folder that does not answer: both queries end after their time limit (lowered to 1 s
# here by sourcing the wrapper) and the remux goes ahead.
printf '#!/bin/bash\n[[ "$*" == *"%s"* ]] && sleep 30\nexec /usr/bin/stat "$@"\n' "$W/rec" > "$W/bin/stat"
chmod +x "$W/bin/stat"; plan ok; rm -f "$OUT"; : > "$W/calls"; t0=$SECONDS
env "${ENV[@]}" LOG_FILE="$W/log" PATH="$W/bin:$PATH" bash -c \
  'source "$1"; shift; REMUX_STAT_TIMEOUT=1; REMUX_KILL_AFTER=1; main "$@"' _ "$FFW" -i "$IN" -map 0 -c copy "$OUT" >/dev/null 2>&1
RC=$?
[[ $RC -eq 0 && $((SECONDS - t0)) -le 8 ]] || fail "hung free space query: exit $RC after $((SECONDS - t0))s"
grep -q 'did not answer within 1s' "$W/log" || fail "hung free space query: not logged"
rm -f "$W/bin/stat" "$W/bin/df" "$OUT"
# A dead run's leftover is removed before the space check (audit2 robust s1): this stand-in
# stat reports less free space than the input needs while any leftover of show.mkv exists.
printf '#!/bin/bash\nif [[ "$1" == -f ]]; then compgen -G "%s/.ffmpeg-wrapper/.show.mkv.ffmpeg-wrapper-*.mkv" >/dev/null && echo \"1 1024\" || echo \"100000 1024\"; exit 0; fi\nexec /usr/bin/stat "$@"\n' "$W/rec" > "$W/bin/stat"
chmod +x "$W/bin/stat"; plan ok; rm -f "$OUT"
dead=999999; while kill -0 "$dead" 2>/dev/null || [[ -e /proc/$dead ]]; do dead=$((dead - 1)); done
printf 'partial' > "$W/rec/.ffmpeg-wrapper/.show.mkv.ffmpeg-wrapper-$dead.mkv"
XENV=(PATH="$W/bin:$PATH"); wrap -i "$IN" -map 0 -c copy "$OUT"; XENV=()
[[ $RC -eq 0 && "$(cat "$OUT" 2>/dev/null)" == "GOOD 1" ]] || fail "leftover before the space check: exit $RC"
no_temps "$OUT" "leftover before the space check"
grep -q 'Space check passed' <<< "$(grep 'Space check' "$W/log" | tail -1)" || fail "leftover before the space check: not freed first"
rm -f "$W/bin/stat" "$OUT"
# No usable TMPDIR (audit2 robust s2): the size, free space and output check answers come
# through pipes, so the remux works; only FFmpeg's output is not logged (said in the log).
plan ok; : > "$W/log"
XENV=(TMPDIR="$W/no-such-tmp"); wrap -i "$IN" -map 0 -c copy "$OUT"; XENV=()
[[ $RC -eq 0 && "$(cat "$OUT" 2>/dev/null)" == "GOOD 1" ]] || fail "no usable TMPDIR: exit $RC"
grep -q 'Space check passed' "$W/log" || fail "no usable TMPDIR: the space check was not done"
grep -q 'Check passed: 2 stream' "$W/log" || fail "no usable TMPDIR: the output check did not read ffprobe's answer"
grep -q "FFmpeg's output of attempt A is not logged" "$W/log" || fail "no usable TMPDIR: not logged"
[[ ! -s "$W/stdout" && ! -s "$W/stderr" ]] || fail "no usable TMPDIR: the wrapper printed: $(cat "$W/stderr")"
rm -f "$OUT"

# 7. Non-remux commands: exec of the real FFmpeg, arguments unchanged, same process id.
NET=(-reconnect 1 -timeout 10000000 -i "http://127.0.0.1:9/live/u/p/1.ts" -c copy -f mpegts "$W/rec/live.ts")
plan ok; : > "$W/calls"
env "${ENV[@]}" LOG_FILE="$W/log" bash "$FFW" "${NET[@]}" > /dev/null 2>&1 &
wp=$!; wait "$wp"; RC=$?
[[ $RC -eq 0 && "$(call 1)" == "${NET[*]}" ]] || fail "network command changed: $(call 1)"
[[ "$(cat "$W/lastpid" 2>/dev/null)" == "$wp" ]] || fail "real FFmpeg was not exec'd (pid $(cat "$W/lastpid" 2>/dev/null) vs wrapper $wp)"
R="$W/rec"
PASS=(
  "-i http://example.invalid/a.ts -c copy $OUT"                       # URL input
  "-i $IN -c copy $R/show.mp4"                                          # not .mkv
  "-i $R/a.mp4 -c copy $OUT"                                            # not .ts
  "-i $IN -map 0 -c copy -f mpegts pipe:1 -map 0 -c copy $OUT"          # two outputs
  "-i $IN -map 0 -c copy $R/a.mkv -map 0 -c copy $OUT"                  # two .mkv outputs
  "-progress pipe:1 -i $IN -map 0 -c copy $OUT"                         # writes to a pipe
  "-i $IN -i pipe:0 -map 0 -c copy $OUT"                                # reads a pipe
  "-i $IN -c copy $OUT -loglevel error"                                 # option after the output
  "-i $IN -c copy $OUT -metadata title=x.mkv"                           # .mkv-looking value last
  "-i $IN -c copy -f mpegts $OUT"                                       # not Matroska
  "-i $IN -c copy -f matroska -"                                        # stdout
  "-i $IN"                                                              # no output
)
for args in "${PASS[@]}"; do
  read -ra A <<< "$args"; plan ok
  wrap "${A[@]}"
  [[ $(calls) -eq 1 && "$(call 1)" == "$args" ]] || fail "not a remux, yet changed: '$args' -> '$(call 1)'"
  [[ -s "$W/stdout" ]] || fail "pass-through: FFmpeg's stdout should reach the caller ($args)"
  rm -f "$OUT" "$R/a.mkv"
done
# A "file:" output and a "file:" input are remuxes; the temporary file and the rename use
# the plain path, and a failing run leaves nothing behind.
plan ok; rm -f "$OUT"
wrap -i "file:$IN" -map 0 -c copy "file:$OUT"
[[ $RC -eq 0 && "$(cat "$OUT")" == "GOOD 1" ]] || fail "file: output: exit $RC"
[[ "$(call 1)" =~ ^"-i file:$IN -map 0 -c copy -y "$TMPRE$ ]] || fail "file: output args: $(call 1)"
grep -q 'Space check passed' <<< "$(grep 'Space check' "$W/log" | tail -1)" || fail "file: output: space check not run on the plain path"
plan 1 2 3; rm -f "$OUT"
wrap -i "$IN" -map 0 -c copy "file:$OUT"
[[ $RC -eq 3 && ! -e "$OUT" ]] || fail "file: output, all failing: exit $RC"
no_temps "$OUT" "file: output, all failing"; [[ ! -e "$W/file:" ]] || fail "a 'file:' folder was made"
# Odd names are kept intact.
for nm in "UPPER.TS" "with space.ts" 'dollar $HOME `x`.ts' $'new\nline.ts' "ünïcødé 録画.ts" "glob*?[a].ts"; do
  printf PLAIN > "$R/$nm"; plan ok; o="$R/${nm%.*}.MkV"
  OUT="$o" wrap -i "$R/$nm" -map 0 -c copy "$o"
  [[ $RC -eq 0 && "$(cat "$o")" == "GOOD 1" ]] || fail "odd name $(printf %q "$nm"): exit $RC"
  rm -f "$o" "$R/$nm"
done

# 8. libfdk_aac: mapped to aac only when the real FFmpeg lacks it.
FDK=(-i "$W/rec/a.mkv" -c:v copy -c:a libfdk_aac -vbr 4 -profile:a aac_he "$W/rec/a.mp4")
rm -f "$W/has-fdk"; plan ok; wrap "${FDK[@]}"
[[ "$(call 1)" == "-i $W/rec/a.mkv -c:v copy -c:a aac -profile:a aac_low $W/rec/a.mp4" ]] || fail "libfdk_aac not mapped: $(call 1)"
touch "$W/has-fdk"; plan ok; wrap "${FDK[@]}"
[[ "$(call 1)" == "${FDK[*]}" ]] || fail "libfdk_aac changed although available: $(call 1)"
rm -f "$W/has-fdk"

# 9. Stop signals during a remux: FFmpeg stopped, only the temporary file removed (an
#    existing .mkv stays), exit 128 + the signal's number.
for sig in TERM INT HUP USR1 USR2 ALRM PIPE; do
  plan hang; printf 'OLD' > "$OUT"
  wrap_bg -i "$IN" -map 0 -c copy "$OUT"
  wait_file "$W/pid.ffmpeg" || fail "stop test ($sig): the stand-in FFmpeg never started"
  fp="$(cat "$W/pid.ffmpeg")"
  kill -s "$sig" "$WP"
  wait "$WP"; RC=$?
  want=$((128 + $(kill -l "$sig")))
  [[ $RC -eq $want ]] || fail "stop with SIG$sig: expected exit $want, got $RC"
  sleep 0.2
  if kill -0 "$fp" 2>/dev/null; then fail "stop with SIG$sig: the stand-in FFmpeg ($fp) is still running"; fi
  if pgrep -f "timeout.*$W/fake-ffmpeg" > /dev/null; then fail "stop with SIG$sig: a timeout process is still running"; fi
  [[ "$(cat "$OUT")" == OLD ]] || fail "stop with SIG$sig: the existing .mkv was changed"
  grep -q "Remux stopped by SIG$sig; exiting with $want" "$W/log" || fail "stop with SIG$sig: not handled as a stop (no log line)"
  no_temps "$OUT" "stop with SIG$sig"
  [[ $(calls) -eq 1 ]] || fail "stop with SIG$sig: another attempt was started"
done
# A stop while ffprobe checks attempt A's output is acted on at once (the stand-in probe
# sleeps 8 s), the probe does not survive, and the existing .mkv stays.
printf 'OLD' > "$OUT"; plan ok
XENV=(PROBE_SLEEP=8); wrap_bg -i "$IN" -map 0 -c copy "$OUT"; XENV=()
wait_file "$W/pid.probe" || fail "stop during ffprobe: the probe never started"
pp="$(cat "$W/pid.probe")"; t0=$(date +%s%N)
kill -TERM "$WP"; wait "$WP"; RC=$?
ms=$(( ($(date +%s%N) - t0) / 1000000 ))
[[ $RC -eq 143 && $ms -lt 1500 ]] || fail "stop during ffprobe: exit $RC after ${ms} ms (expected 143 within about 1 s)"
sleep 0.2; if kill -0 "$pp" 2>/dev/null; then fail "stop during ffprobe: the probe ($pp) is still running"; fi
[[ "$(cat "$OUT")" == OLD && $(calls) -eq 1 ]] || fail "stop during ffprobe: .mkv changed or attempt B run"
no_temps "$OUT" "stop during ffprobe"
rm -f "$OUT"

# 9b. Wrapper killed with SIGKILL during a remux: the stand-in FFmpeg must not survive,
#     nothing appears under the final name, and the next run removes the leftover.
if command -v setpriv > /dev/null; then
  # (A killed wrapper cannot remove its private folder, so it goes inside the test folder.)
  plan hang; mkdir -p "$W/ktmp"
  XENV=(TMPDIR="$W/ktmp"); wrap_bg -i "$IN" -map 0 -c copy "$OUT"; XENV=()
  wait_file "$W/pid.ffmpeg" || fail "SIGKILL test: the stand-in FFmpeg never started"
  fp="$(cat "$W/pid.ffmpeg")"
  kill -KILL "$WP"; wait "$WP" 2>/dev/null
  for _ in $(seq 30); do kill -0 "$fp" 2>/dev/null || break; sleep 0.1; done
  if kill -0 "$fp" 2>/dev/null; then fail "SIGKILL of the wrapper: the stand-in FFmpeg ($fp) is still running"; fi
  [[ ! -e "$OUT" ]] || fail "SIGKILL of the wrapper: a file appeared under the final name"
  left="$(temps "$OUT")"; [[ -n "$left" ]] || fail "SIGKILL test: expected the killed run's temporary file"
  plan ok; wrap -i "$IN" -map 0 -c copy "$OUT"
  [[ $RC -eq 0 && "$(cat "$OUT")" == "GOOD 1" && ! -e "$left" ]] || fail "the next run did not clean up after a SIGKILL (exit $RC)"
  grep -q 'left by an earlier run' "$W/log" || fail "leftover removal not logged"
  rm -f "$OUT"
else
  echo "remux test: setpriv not installed here, SIGKILL check skipped" >&2
fi

# 9c. Leftover temporary files: one whose process is gone is removed; one whose process
#     exists is kept while it is recent, and removed once unchanged for 10 minutes (a reused
#     process id); other names in the folder of temporary files count too.
sleep 60 & live=$!; echo "$live" > "$W/pid.live"
dead=999999; while kill -0 "$dead" 2>/dev/null || [[ -e /proc/$dead ]]; do dead=$((dead - 1)); done
D="$W/rec/.ffmpeg-wrapper/.show.mkv.ffmpeg-wrapper"
printf x > "$W/rec/.show.mkv.ffmpeg-wrapper-$dead.mkv"   # where older images put them
printf x > "$D-$dead.mkv"; printf x > "$D-$live.mkv"; printf x > "$W/rec/.ffmpeg-wrapper/.other.mkv.ffmpeg-wrapper-$dead.mkv"
printf x > "$D-1.mkv"; touch -d '3 hours ago' "$D-1.mkv"   # process 1 always exists
plan ok; wrap -i "$IN" -map 0 -c copy "$OUT"
[[ $RC -eq 0 ]] || fail "leftovers: exit $RC"
[[ ! -e "$D-$dead.mkv" ]] || fail "leftovers: a dead run's temporary file was kept"
[[ ! -e "$D-1.mkv" ]] || fail "leftovers: a 3-hour-old temporary file whose process id exists was kept"
[[ -e "$D-$live.mkv" ]] || fail "leftovers: a live run's temporary file was removed"
[[ ! -e "$W/rec/.ffmpeg-wrapper/.other.mkv.ffmpeg-wrapper-$dead.mkv" ]] || fail "leftovers: a dead run's file of another .mkv was kept"
[[ ! -e "$W/rec/.show.mkv.ffmpeg-wrapper-$dead.mkv" ]] || fail "leftovers: a file beside the recordings was kept"
kill "$live" 2>/dev/null; rm -f "$D-$live.mkv" "$D-1.mkv" "$OUT"

# 9d. The server stops a remux and starts it again at once, before the first wrapper has
#     exited (its FFmpeg takes 2 s to stop and keeps writing meanwhile). The second run's
#     .mkv must be complete and stay.
for round in 1 2 3; do
  plan slowstop ok; rm -f "$OUT"
  wrap_bg -i "$IN" -map 0 -c copy "$OUT"; w1=$WP
  wait_file "$W/pid.ffmpeg" || fail "restart race: first FFmpeg never started"
  kill -TERM "$w1"; sleep 0.3
  env "${ENV[@]}" LOG_FILE="$W/log" FAKE_FINAL="$OUT" bash "$FFW" -i "$IN" -map 0 -c copy "$OUT" >/dev/null 2>&1; rc2=$?
  wait "$w1"; rc1=$?
  [[ $rc1 -eq 143 && $rc2 -eq 0 && "$(cat "$OUT" 2>/dev/null)" == "GOOD 2" ]] \
    || fail "restart race round $round: exits $rc1/$rc2, .mkv: $(head -c 20 "$OUT" 2>/dev/null || echo MISSING)"
  no_temps "$OUT" "restart race round $round"
done
rm -f "$OUT"

# 9e. A stop that arrives after the rename (here while the wrapper writes its last log
#     line, slowed down by a stand-in date) does not remove the finished .mkv.
printf '#!/bin/bash\n[[ -e "%s/renamed" ]] && sleep 1\nexec /usr/bin/date "$@"\n' "$W" > "$W/bin/date"
printf '#!/bin/bash\n/usr/bin/mv "$@"; rc=$?\necho x > "%s/renamed"\nexit $rc\n' "$W" > "$W/bin/mv"
chmod +x "$W/bin/date" "$W/bin/mv"; rm -f "$W/renamed" "$OUT"; plan ok
XENV=(PATH="$W/bin:$PATH"); wrap_bg -i "$IN" -map 0 -c copy "$OUT"; XENV=()
wait_file "$W/renamed" || fail "stop after the rename: the rename never happened"
kill -TERM "$WP"; wait "$WP"
[[ "$(cat "$OUT" 2>/dev/null)" == "GOOD 1" ]] || fail "stop after the rename: the finished .mkv was removed"
rm -f "$W/bin/date" "$W/bin/mv" "$W/renamed" "$OUT"

# 9ea. Two runs for the same recording: the second waits for the first and then reports success
#      without a run.
printf 'PLAIN' > "$W/rec/twice.ts"; T="$W/rec/twice.mkv"; plan ok; : > "$W/calls"
env "${ENV[@]}" LOG_FILE="$W/log" bash "$FFW" -i "$W/rec/twice.ts" -c copy "$T" > /dev/null 2>&1 & p1=$!
env "${ENV[@]}" LOG_FILE="$W/log" bash "$FFW" -i "$W/rec/twice.ts" -c copy "$T" > /dev/null 2>&1 & p2=$!
wait "$p1"; ra=$?; wait "$p2"; rb=$?
[[ $ra -eq 0 && $rb -eq 0 && $(calls) -eq 1 && "$(cat "$T")" == "GOOD 1" ]] || fail "two runs at once: exits $ra/$rb, $(calls) runs"
# The .ts is gone by then: still success. Without an .mkv: a failure.
rm -f "$W/rec/twice.ts"; wrap -i "$W/rec/twice.ts" -c copy "$T"
[[ $RC -eq 0 && $(calls) -eq 0 && "$(cat "$T")" == "GOOD 1" ]] || fail "second run after the .ts went: exit $RC"
rm -f "$T"; wrap -i "$W/rec/twice.ts" -c copy "$T"; [[ $RC -ne 0 ]] || fail "no .ts and no .mkv: exit 0"
# A rename that does not happen is a failure, also when the temporary file is gone.
printf '#!/bin/bash\nrm -f -- "${@: -2:1}"; exit 1\n' > "$W/bin/mv"; chmod +x "$W/bin/mv"; rm -f "$OUT"; plan ok
XENV=(PATH="$W/bin:$PATH"); wrap -i "$IN" -map 0 -c copy "$OUT"; XENV=(); rm -f "$W/bin/mv"
[[ $RC -ne 0 && ! -e "$OUT" ]] || fail "lost temporary file: exit $RC"
grep -q 'the .ts is kept' "$W/stderr" || fail "a failure was not said on stderr"

# 9f. The time limit ends a hung attempt (limit lowered to 1 s by sourcing the wrapper).
plan hang hang hang; : > "$W/calls"; t0=$SECONDS
env "${ENV[@]}" LOG_FILE="$W/log" FAKE_FINAL="$OUT" bash -c \
  'source "$1"; shift; REMUX_TIMEOUT=1; REMUX_KILL_AFTER=1; main "$@"' _ "$FFW" -i "$IN" -map 0 -c copy "$OUT" >/dev/null 2>&1
RC=$?
[[ $RC -eq 124 && $(calls) -eq 3 && $((SECONDS - t0)) -le 8 && ! -e "$OUT" ]] || fail "time limit: exit $RC, $(calls) runs, $((SECONDS - t0))s"
no_temps "$OUT" "time limit"

# 9g. Data streams are dropped in attempts B and C, not in A (the server's own copy).
plan 1 1 ok; rm -f "$OUT"
wrap -i "$IN" -map 0 -c copy "$OUT"
hasnt "$(call 1)" "-dn" "attempt A"; has "$(call 2)" "-dn" "attempt B"; has "$(call 3)" "-dn" "attempt C"; rm -f "$OUT"

# 9h. The server's own options stay as given.
plan ok
wrap -y -fflags +genpts -ss 1 -i "$IN" -i "$W/rec/sub.srt" -map 0 -map 1 -c copy -t 2 -to 3 "$OUT"
[[ "$(call 1)" =~ ^"-y -fflags +genpts -ss 1 -i $IN -i $W/rec/sub.srt -map 0 -map 1 -c copy -t 2 -to 3 -y " ]] \
  || fail "server options changed: $(call 1)"
rm -f "$OUT"

# 10. Credentials are masked in the log, while FFmpeg gets the arguments unchanged.
SECRETS=(Us3rXq P4ssXq T0kXq C00kXq B34rXq Acc3ssXq Pl3xQXq Pl3xHXq PlayXq R3layXq At@Xq Ap1Xq)
CRED=(-headers $'Authorization: Bearer B34rXq\r\nX-Plex-Token: Pl3xHXq\r\nReferer: http://ref.example/\r\n' -cookies "sid=C00kXq; path=/"
      -i "http://Us3rXq:P4ssXq@prov.example:8080/live/Us3rXq/P4ssXq/123.ts"
      -i "http://u1:p@At@Xq@prov.example/x.m3u8"
      -i "http://prov.example/Us3rXq/P4ssXq/456"
      -i "http://prov.example/movie/Us3rXq/P4ssXq/789.mkv?token=T0kXq&x=1"
      -i "http://prov.example/get.php?username=Us3rXq&password=P4ssXq&type=m3u_plus"
      -i "https://cdn.example/x.m3u8?access_token=Acc3ssXq&api_key=Ap1Xq"
      -i "http://plex:32400/video/x.ts?X-Plex-Token=Pl3xQXq"
      -i "http://p.example/play/live.php?mac=00:1A:79:00:00:01&stream=1&play_token=PlayXq"
      -i "http://127.0.0.1:8000/R3layXq" -i "http://localhost:8000/R3layXq/1.ts"
      -c copy -f mpegts "$W/rec/live2.ts")
plan ok; CL="$W/cred.log"
LOGF="$CL" wrap "${CRED[@]}"
# (The -headers value holds line breaks, so the calls file is compared whole.)
[[ $RC -eq 0 && "$(cat "$W/calls")" == "1|no|${CRED[*]}" ]] \
  || fail "credential command: exit $RC, or changed for FFmpeg: $(cat "$W/calls")"
grep -q 'prov.example' "$CL" || fail "credential command was not logged"
for sec in "${SECRETS[@]}"; do
  grep -qF -- "$sec" "$CL" && fail "a credential ($sec) reached the log: $(grep -F -- "$sec" "$CL")"
done
grep -q 'Referer: http://ref.example/' "$CL" || fail "a harmless header was masked"
grep -q 'type=m3u_plus' "$CL" || fail "a harmless query value was masked"
grep -q 'stream=1' "$CL" || fail "a harmless query value was masked"

# 11. Sourcing only defines things: no run, no exit, no strict mode forced on the caller.
r="$(bash -c 'source "$1" 2>/dev/null; echo "alive $(type -t main) $(type -t log) flags=$-"' _ "$FFW")"
[[ "$r" == "alive function function flags="* && "${r##*flags=}" != *[eu]* ]] || fail "sourcing the wrapper misbehaved: $r"
r="$(bash -c 'set -euo pipefail; source "$1"; echo alive' _ "$FFW" 2>&1)"
[[ "$r" == alive ]] || fail "sourcing under strict mode: $r"

# 12. Logging: prefixed UTC lines; an unwritable log never fails or prints; FFmpeg's
#     output kept to its last 100 lines (carriage returns made line breaks), framed.
grep -qE '^\[ffmpeg-wrapper\] [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z Remux started: ' "$W/log" \
  || fail "log lines lack the [ffmpeg-wrapper] prefix and UTC time"
plan ok; rm -f "$OUT"
LOGF=/nonexistent/dir/ffmpeg_wrapper.log wrap -i "$IN" -map 0 -c copy "$OUT"
[[ $RC -eq 0 && -s "$OUT" && ! -s "$W/stdout" && ! -s "$W/stderr" ]] || fail "missing log folder broke the remux (exit $RC)"
plan ok; rm -f "$OUT"; : > "$W/log"
XENV=(FAKE_LINES=300); wrap -i "$IN" -map 0 -c copy "$OUT"; XENV=()
grep -q 'FFmpeg output of attempt A (last 100 lines)' "$W/log" || fail "attempt output header missing"
grep -q 'End of attempt A output' "$W/log" || fail "attempt output end line missing"
grep -qx 'line 205' "$W/log" || fail "a recent FFmpeg line is missing from the log"
grep -qx 'line 200' "$W/log" && fail "more than the last 100 FFmpeg lines reached the log"
grep -qx 'frame=3 last' "$W/log" || fail "the progress line was not split at carriage returns"
[[ -z "$(find "${TMPDIR:-/tmp}" -maxdepth 1 -name "ffmpeg-wrapper.*" -newer "$W/plan" 2>/dev/null)" ]] \
  || fail "the private temporary folder was not removed"
# Rotation over 50 MB, by one wrapper.
rm -f "$OUT" "$W/log.1"; truncate -s 51M "$W/log"
plan ok; wrap -i "$IN" -map 0 -c copy "$OUT"
[[ -e "$W/log.1" && $(stat -c %s "$W/log") -lt 1048576 ]] || fail "a log over 50 MB was not rotated"
# Rotation with 20 wrappers starting at once: the history stays in .1 and no line is lost.
if command -v flock > /dev/null; then
  for trial in 1 2 3; do
    rm -f "$W/log" "$W/log.1"
    { echo OLDHISTORY; head -c $((51 * 1024 * 1024)) /dev/zero | tr '\0' a; echo; } > "$W/log"
    pids=()
    for i in $(seq 20); do
      env "${ENV[@]}" LOG_FILE="$W/log" bash "$FFW" -i "$IN" -map 0 -c copy "$W/rec/o$i.mkv" >/dev/null 2>&1 &
      pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p"; done
    hist=$(cat "$W/log" "$W/log.1" 2>/dev/null | grep -c OLDHISTORY)
    started=$(cat "$W/log" "$W/log.1" 2>/dev/null | grep -c 'Remux started')
    finished=$(cat "$W/log" "$W/log.1" 2>/dev/null | grep -c 'Remux finished')
    [[ $hist -eq 1 && $(stat -c %s "$W/log.1") -gt $((50 * 1024 * 1024)) ]] || fail "concurrent rotation trial $trial: the history in .1 was lost"
    [[ $started -eq 20 && $finished -eq 20 ]] || fail "concurrent rotation trial $trial: lines lost ($started started, $finished finished)"
    rm -f "$W"/rec/o*.mkv
  done
else
  echo "remux test: flock not installed here, concurrent rotation check skipped" >&2
fi

# A live recording: FFmpeg gets the server's command exactly as given, in the wrapper's own process.
cat > "$W/fake-live" <<'EOF'
#!/bin/bash
[[ "${1:-}" == -hide_banner ]] && exit 0
echo "$$" > "$FAKE_DIR/live.pid"; printf '%s\n' "$@" > "$FAKE_DIR/live.args"
EOF
chmod +x "$W/fake-live"
live_args=(-y -ignore_unknown -loglevel repeat+info -user_agent "VLC/3.5.0 LibVLC/3.0.18" -reconnect 1 -reconnect_at_eof 1
  -reconnect_streamed 1 -reconnect_delay_max 5 -multiple_requests 1 -timeout 30000000 -analyzeduration 10000000
  -probesize 10000000 -fflags +discardcorrupt+genpts -i http://127.0.0.1:1/x -c copy -max_muxing_queue_size 1024
  -flush_packets 1 "$W/rec/live.part2.ts")
env "${ENV[@]}" FFMPEG_REAL="$W/fake-live" LOG_FILE="$W/log" bash "$FFW" "${live_args[@]}" >/dev/null 2>&1 &
live=$!; wait "$live"
[[ "$(cat "$W/live.pid")" == "$live" ]] || fail "live recording: FFmpeg did not replace the wrapper"
[[ "$(cat "$W/live.args")" == "$(printf '%s\n' "${live_args[@]}")" ]] || fail "live recording: the command was changed: $(tr '\n' ' ' < "$W/live.args")"

# 13. The real FFmpeg and ffprobe of the image, on made-up recordings of 40 seconds.
if [[ -x /usr/bin/ffmpeg.real && -x /usr/bin/ffprobe ]]; then
  FF=(/usr/bin/ffmpeg.real -nostdin -v error -y); V="$W/real"; mkdir -p "$V"
  real(){ LOG_FILE="$V/log" bash "$FFW" -y -i "$1" -c copy "$2" > /dev/null 2> "$V/err" < /dev/null; }
  shown(){ /usr/bin/ffprobe -v error -select_streams v:0 -count_packets -show_entries stream=nb_read_packets -of csv=p=0 "$1" | head -1 | tr -dc 0-9; }
  "${FF[@]}" -f lavfi -i testsrc2=size=320x180:rate=30 -f lavfi -i sine=sample_rate=48000 -t 40 \
    -c:v libx264 -preset ultrafast -g 30 -c:a aac "$V/a.ts" || fail "real FFmpeg: no test recording"
  real "$V/a.ts" "$V/a.mkv" || fail "real FFmpeg: a recording was not converted: $(tail -5 "$V/log")"
  [[ "$(shown "$V/a.mkv")" == 1200 ]] || fail "real FFmpeg: $(shown "$V/a.mkv") of 1200 pictures in the .mkv"
  "${FF[@]}" -xerror -i "$V/a.mkv" -f null - || fail "real FFmpeg: the .mkv does not play"
  # The clock starts over at a splice: still one picture and one sound.
  cat "$V/a.ts" "$V/a.ts" > "$V/clock.ts"; real "$V/clock.ts" "$V/clock.mkv" || fail "real FFmpeg: clock restart: $(tail -5 "$V/log")"
  [[ "$(shown "$V/clock.mkv")" == 2400 ]] || fail "real FFmpeg: clock restart: $(shown "$V/clock.mkv") of 2400 pictures"
  # Two sounds side by side.
  "${FF[@]}" -i "$V/a.ts" -map 0:v -map 0:a -map 0:a -c copy "$V/two.ts"; real "$V/two.ts" "$V/two.mkv" || fail "real FFmpeg: two languages: $(tail -5 "$V/log")"
  # Two languages that both start late: nothing is split.
  "${FF[@]}" -i "$V/a.ts" -itsoffset 15 -i "$V/a.ts" -map 0:v -map 1:a -map 1:a -c copy -t 40 "$V/late.ts"
  real "$V/late.ts" "$V/late.mkv" || fail "real FFmpeg: late.ts was refused: $(grep Check "$V/log" | tail -3)"
  # Sound that the file lists only after 12 seconds.
  "${FF[@]}" -i "$V/a.ts" -map 0:v -c copy -t 12 "$V/mute.ts"; "${FF[@]}" -copyts -ss 12 -i "$V/a.ts" -c copy "$V/rest.ts"
  cat "$V/mute.ts" "$V/rest.ts" > "$V/listed-late.ts"; real "$V/listed-late.ts" "$V/listed-late.mkv" || fail "real FFmpeg: sound listed late: $(grep Check "$V/log" | tail -3)"
  # Other streams from a point on: for everything, or for the sound only. Early, late, for a while, again and
  # again, with next to no bytes after it, as another program, with a second language or another codec. No copy
  # holds all of it, so the .ts must be kept.
  part(){ "${FF[@]}" -copyts -ss "$2" -t "$3" -i "$V/$1.ts" -map 0:v -map 0:a -c copy "${@:5}" "$V/$4.ts"; }
  P=(-streamid 0:768 -streamid 1:769); S=(-streamid 0:256 -streamid 1:900)
  # Long enough for the change to come after FFmpeg's look at the start, and also within it.
  "${FF[@]}" -stream_loop 2 -i "$V/a.ts" -c copy "$V/l.ts"
  part l 0 80 h
  for at in 4 13 45 110; do part l 0 "$at" h; part l "$at" 200 p "${P[@]}"; part l "$at" 200 s "${S[@]}"
    cat "$V/h.ts" "$V/p.ts" > "$V/all$at.ts"; cat "$V/h.ts" "$V/s.ts" > "$V/sound$at.ts"; done
  part l 0 13 h; part l 13 12 p "${P[@]}"; part l 25 200 t; cat "$V/h.ts" "$V/p.ts" "$V/t.ts" > "$V/while.ts"
  part l 0 60 h; part l 60 12 p "${P[@]}"; part l 72 200 t; cat "$V/h.ts" "$V/p.ts" "$V/t.ts" > "$V/later.ts"
  : > "$V/often.ts"; for at in $(seq 0 6 114); do
    if (( at / 6 % 2 )); then part l "$at" 6 p "${P[@]}"; else part l "$at" 6 p; fi; cat "$V/p.ts" >> "$V/often.ts"; done
  part l 0 60 h; part l 60 200 p "${P[@]}" -mpegts_service_id 7 -mpegts_pmt_start_pid 0x500; cat "$V/h.ts" "$V/p.ts" > "$V/program.ts"
  "${FF[@]}" -copyts -ss 60 -i "$V/l.ts" -map 0:v -map 0:a -map 0:a -c copy -streamid 0:256 -streamid 1:900 -streamid 2:257 "$V/p.ts"; cat "$V/h.ts" "$V/p.ts" > "$V/language.ts"
  "${FF[@]}" -copyts -ss 60 -i "$V/l.ts" -map 0:v -map 0:a -c:v copy -c:a ac3 "${P[@]}" "$V/p.ts"; cat "$V/h.ts" "$V/p.ts" > "$V/codec.ts"
  "${FF[@]}" -f lavfi -i color=black:size=320x180:rate=30 -f lavfi -i sine=sample_rate=48000 -t 20 -output_ts_offset 120 \
    -c:v libx264 -preset ultrafast -g 30 -c:a aac "${P[@]}" "$V/black.ts"; cat "$V/l.ts" "$V/black.ts" > "$V/small.ts"
  for n in all4 all13 all45 all110 sound4 sound13 sound45 sound110 while later often program language codec small; do
    [[ -s "$V/$n.ts" ]] || fail "real FFmpeg: $n.ts was not made"
    if real "$V/$n.ts" "$V/n.mkv"; then fail "real FFmpeg: $n.ts, whose streams change part-way, was called converted: $(grep -E 'Check|Remux f' "$V/log" | tail -3)"; fi
    [[ -s "$V/$n.ts" && ! -e "$V/n.mkv" ]] || fail "real FFmpeg: $n.ts: an .mkv was left"
  done
  # Every stream is listed from the start, but the picture and the sound move from one pair to the other:
  # no track holds all of it, so the .ts must be kept.
  part a 0 13 h; part a 13 40 p; "${FF[@]}" -copyts -i "$V/h.ts" -i "$V/p.ts" -map 0:v -map 0:a -map 1:v -map 1:a -c copy "$V/listed.ts"
  if real "$V/listed.ts" "$V/listed.mkv"; then fail "real FFmpeg: listed.ts, split over listed streams, was called converted"; fi
  [[ -s "$V/listed.ts" && ! -e "$V/listed.mkv" ]] || fail "real FFmpeg: listed.ts: an .mkv was left"
  # A larger picture that FFmpeg prefers ends half-way; a small one runs through.
  "${FF[@]}" -i "$V/a.ts" -f lavfi -t 20 -i testsrc2=size=640x360:rate=30 -map 0:v -map 1:v -map 0:a -c copy -c:v:1 libx264 -preset:v:1 ultrafast "$V/larger.ts"
  if real "$V/larger.ts" "$V/larger.mkv"; then
    (( $(shown "$V/larger.mkv") > 1100 )) || fail "real FFmpeg: larger.ts: the .mkv shows $(shown "$V/larger.mkv") of 1200 pictures"
  fi
  # A cut-off .mkv newer than its .ts.
  touch -d '10 minutes ago' "$V/a.ts"; head -c $(( $(stat -c %s "$V/a.mkv") / 3 )) "$V/a.mkv" > "$V/cut"; mv "$V/cut" "$V/a.mkv"
  real "$V/a.ts" "$V/a.mkv" || fail "real FFmpeg: cut-off .mkv: $(tail -5 "$V/log")"
  [[ "$(shown "$V/a.mkv")" == 1200 ]] || fail "real FFmpeg: a cut-off .mkv was kept: $(shown "$V/a.mkv") of 1200 pictures"
  REAL="real FFmpeg conversions"
else
  echo "remux test: no /usr/bin/ffmpeg.real here, real conversions skipped" >&2; REAL="real conversions SKIPPED"
fi

echo "remux test passed: $REAL, temporary output renamed only after a check, existing .mkv never touched, -n, usable-streams copy then re-encode fallback, the input's video and audio kept, C's exit code, space check (statfs, time-limited, after leftovers), no TMPDIR needed, strict remux detection, exec pass-through, libfdk_aac mapping, seven stop signals, stop during ffprobe, SIGKILL and leftovers, stop-restart race, stop after the rename, time limit, data streams, credential masking, sourcing, logging and rotation"
