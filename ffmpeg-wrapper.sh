#!/bin/bash
# FFmpeg wrapper for the Snappier Server image, installed as /usr/local/bin/ffmpeg (and
# /usr/bin/ffmpeg). It adjusts the server's command and hands it to the real FFmpeg:
#   - libfdk_aac becomes FFmpeg's native AAC encoder when the real FFmpeg lacks it;
#   - software video encodes move to the GPU (see map_video_encoder);
#   - a .ts to .mkv stream copy (a "remux") goes to a hidden temporary file next to the
#     .mkv, is checked, and only then renamed to the .mkv; if the copy fails it is repeated
#     with only usable streams, then with the audio re-encoded. A .mkv this run did not
#     write is never touched;
#   - anything else runs with exec, so the server's stop signal reaches FFmpeg directly.
#
# Settings: FFMPEG_REAL (default /usr/bin/ffmpeg.real), FFPROBE (default /usr/bin/ffprobe),
# LOG_FILE (default /root/SnappierServer/logs/ffmpeg_wrapper.log), REMUX_AUDIO_BITRATE
# (default 384k; the older CATCHUP_AUDIO_BITRATE is still read).
# Sourcing this file only defines things (the build tests rely on that).

# Strict mode only when executed, so sourcing never changes the caller's shell options.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
fi

FFMPEG_REAL="${FFMPEG_REAL:-/usr/bin/ffmpeg.real}"
FFPROBE="${FFPROBE:-/usr/bin/ffprobe}"
LOG_FILE="${LOG_FILE:-/root/SnappierServer/logs/ffmpeg_wrapper.log}"

# The arguments being worked on; the mapping functions read and replace it.
ARGS=()

LOG_MAX_BYTES=$((50 * 1024 * 1024))
_log_size_checked=0

# Moves the log to "<LOG_FILE>.1" once it is past LOG_MAX_BYTES (checked once per run).
# Many wrappers run at once, so the move happens under a lock and the size is read again
# there: only the first one rotates, and .1 is never replaced by a near-empty log. If the
# lock is not free within 2 s, a later run rotates.
rotate_log_once(){
  [[ $_log_size_checked -eq 0 ]] || return 0
  _log_size_checked=1
  (( $(stat -c %s -- "$LOG_FILE" 2>/dev/null || echo 0) > LOG_MAX_BYTES )) || return 0
  ( flock -w 2 9 && (( $(stat -c %s -- "$LOG_FILE") > LOG_MAX_BYTES )) && mv -f -- "$LOG_FILE" "$LOG_FILE.1" ) \
    2>/dev/null 9>> "$LOG_FILE.lock" || true
}

# Appends "[ffmpeg-wrapper] <UTC time> <message>" to LOG_FILE. Never fails and never
# prints: the server reads FFmpeg's stdout and stderr.
log(){
  {
    rotate_log_once
    printf '[ffmpeg-wrapper] %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG_FILE"
  } 2>/dev/null || true
}

# Prints the arguments as one shell-quoted line for the log, with credentials shown as ***:
# the user part of any URL (up to the last "@", so a password may hold "@"); the path token
# of the server's local relay (http://127.0.0.1:PORT/TOKEN, http://localhost:PORT/TOKEN);
# Xtream paths (/live|movie|series|timeshift/USER/PASS/, and /USER/PASS/123); the listed
# query keys; the Authorization, Cookie, X-Api-Key and X-Plex-Token header values; and the
# value after -cookies. Names match without regard to case. If sed fails or the number of
# arguments changes, every argument is shown as "<hidden>" rather than risk a secret.
quote_args(){
  local i out
  local -a shown=()
  [[ $# -gt 0 ]] || return 0
  mapfile -d '' -t shown < <(printf '%s\0' "$@" | LC_ALL=C sed -z -E \
    -e 's%([A-Za-z][A-Za-z0-9+.-]*://)[^/?#[:space:]]*@%\1***@%g' \
    -e 's%(://(127\.0\.0\.1|localhost):[0-9]+/)[^/?#[:space:]]+%\1***%gI' \
    -e 's%(://[^/[:space:]]+/(live|movie|series|timeshift)/)[^/[:space:]]+/[^/[:space:]]+/%\1***/***/%gI' \
    -e 's%(://[^/[:space:]]+/)[^/?#[:space:]]+/[^/?#[:space:]]+/([0-9]+(\.[A-Za-z0-9]+)?([?#[:space:]]|$))%\1***/***/\2%g' \
    -e 's%([?&;](username|user|password|pass|passwd|pwd|token|access_token|play_token|x-plex-token|auth|key|apikey|api_key|secret|sig|signature)=)[^&#[:space:]]*%\1***%gI' \
    -e 's%((authorization|cookie|x-api-key|x-plex-token)[[:blank:]]*:[[:blank:]]*)[^[:cntrl:]]*%\1***%gI' 2>/dev/null)
  if [[ ${#shown[@]} -ne $# ]]; then
    shown=()
    for ((i = 0; i < $#; i++)); do shown+=("<hidden>"); done
  fi
  for ((i = 1; i < ${#shown[@]}; i++)); do
    if [[ "${shown[i-1]}" == -cookies ]]; then shown[i]="***"; fi
  done
  printf -v out '%q ' "${shown[@]}"
  printf '%s' "${out% }"
}

# [mackid1993/snappier-server] Rewrites libfdk_aac encoder arguments for
# FFmpeg's native "aac" encoder (see the call in main).
map_fdk_to_native_aac(){
  local new_args=() i=0 arg next
  while [[ $i -lt ${#ARGS[@]} ]]; do
    arg="${ARGS[$i]}"
    next="${ARGS[$((i+1))]:-}"
    case "$arg" in
      # fdk-only encoder options (each takes a value): drop them
      -vbr|-vbr:a|-afterburner|-afterburner:a|-eld_sbr|-eld_sbr:a|-eld_v2|-eld_v2:a|-signaling|-signaling:a|-latm|-latm:a|-header_period|-header_period:a)
        i=$((i+2)); continue ;;
      # HE/LD/ELD profiles don't exist in the native encoder: use AAC-LC
      -profile:a|-profile:a:*)
        if [[ "$next" == aac_he* || "$next" == aac_ld || "$next" == aac_eld ]]; then
          new_args+=("$arg" "aac_low"); i=$((i+2)); continue
        fi ;;
    esac
    if [[ "$arg" == "libfdk_aac" ]]; then
      new_args+=("aac")
    else
      new_args+=("$arg")
    fi
    i=$((i+1))
  done
  ARGS=("${new_args[@]}")
}

# -------- [mackid1993/snappier-server] Video encoding on the GPU --------
# A software video encode (libx264/libx265, or -c:v h264/hevc) is moved to the
# GPU the container was given, with no setting to turn it off:
#   Intel:  Quick Sync   (h264_qsv / hevc_qsv)
#   AMD:    VA-API       (h264_vaapi / hevc_vaapi, frames uploaded with hwupload)
#   NVIDIA: NVENC        (h264_nvenc / hevc_nvenc)
# Encoder options that only x264/x265 understand are translated or dropped:
# -crf becomes the GPU encoder's quality setting, -tune and -x26x-params go, and
# a forced yuv420p becomes nv12 where the GPU needs it. Stream copies (-c copy),
# audio and everything else are left alone. A command using -filter_complex is
# left on the CPU, since its filter graph may not accept GPU frames, and so is
# an encode the GPU cannot do (each GPU encoder is tested once with one frame).
GPU_LIB="${GPU_LIB:-/usr/local/lib/snappier/gpu.sh}"
# shellcheck source=/dev/null
[[ -r "$GPU_LIB" ]] && source "$GPU_LIB"

map_video_encoder(){
  local vendor node i a next enc codecs="" new_args=() mapped=0 first_input=-1 last_input=-1 vf_idx=-1
  type -t gpu_vendor >/dev/null || return 0
  [[ " ${ARGS[*]} " == *" -filter_complex "* ]] && return 0
  # Options after the last -i belong to the output; a -c:v before an -i picks a decoder and is
  # never touched.
  for ((i = 0; i < ${#ARGS[@]}; i++)); do
    [[ "${ARGS[$i]}" == "-i" ]] && last_input=$i
  done
  # Anything to do? (GPU detection only runs when there is a video encode.)
  for ((i = last_input + 1; i < ${#ARGS[@]}; i++)); do
    case "${ARGS[$i]}" in
      -c:v|-c:v:0|-codec:v|-codec:v:0|-vcodec)
        case "${ARGS[$((i+1))]:-}" in
          libx264|h264) mapped=$((mapped + 1)); codecs="$codecs h264" ;;
          libx265|hevc) mapped=$((mapped + 1)); codecs="$codecs hevc" ;;
        esac ;;
    esac
  done
  [[ $mapped -gt 0 ]] || return 0
  vendor="$(gpu_vendor)"
  [[ "$vendor" == none ]] && return 0
  # Each GPU encoder is tried once with a single test frame before it is used (cached). Intel:
  # Quick Sync, else VA-API on the same GPU (Quick Sync needs a runtime for the GPU's
  # generation). AMD: VA-API. NVIDIA: NVENC. If the GPU cannot encode a codec the command
  # asks for, the command stays on the CPU exactly as given.
  case "$vendor" in
    intel)
      if ! encoders_work qsv $codecs; then
        if encoders_work vaapi $codecs; then
          log "Quick Sync cannot encode here; encoding through VA-API"
          vendor=amd
        else
          log "The GPU cannot encode${codecs}; staying on the CPU"; return 0
        fi
      fi ;;
    amd)    encoders_work vaapi $codecs || { log "VA-API cannot encode${codecs}; staying on the CPU"; return 0; } ;;
    nvidia) encoders_work nvenc $codecs || { log "NVENC cannot encode${codecs}; staying on the CPU"; return 0; } ;;
  esac
  # VA-API encoders need their frames uploaded per output; with more than one encoded output
  # the command is left on the CPU.
  [[ "$vendor" == amd && $mapped -gt 1 ]] && return 0
  node="$(gpu_node)"
  i=0
  while [[ $i -lt ${#ARGS[@]} ]]; do
    a="${ARGS[$i]}"; next="${ARGS[$((i+1))]:-}"
    if [[ $i -le $last_input ]]; then
      [[ "$a" == "-i" && $first_input -lt 0 ]] && first_input=${#new_args[@]}
      new_args+=("$a"); i=$((i+1)); continue
    fi
    case "$a" in
      -c:v|-c:v:0|-codec:v|-codec:v:0|-vcodec)
        case "$next" in
          libx264|h264) enc=h264 ;;
          libx265|hevc) enc=hevc ;;
          *) new_args+=("$a" "$next"); i=$((i+2)); continue ;;
        esac
        case "$vendor" in
          intel)  new_args+=("$a" "${enc}_qsv") ;;
          nvidia) new_args+=("$a" "${enc}_nvenc") ;;
          amd)    new_args+=("$a" "${enc}_vaapi") ;;
        esac
        i=$((i+2)); continue ;;
      -crf|-crf:v)
        case "$vendor" in
          intel)  new_args+=(-global_quality "$next") ;;
          nvidia) new_args+=(-cq "$next") ;;
          amd)    new_args+=(-qp "$next") ;;
        esac
        i=$((i+2)); continue ;;
      -preset|-preset:v)
        if [[ "$vendor" == intel ]]; then
          case "$next" in ultrafast|superfast) next=veryfast ;; placebo) next=veryslow ;; esac
          new_args+=("$a" "$next")
        fi
        i=$((i+2)); continue ;;
      -tune|-tune:v|-x264-params|-x265-params|-x264opts)
        i=$((i+2)); continue ;;
      -profile:v|-profile:v:0)
        # VA-API names the baseline profile constrained_baseline.
        [[ "$vendor" == amd && "$next" == baseline ]] && next=constrained_baseline
        new_args+=("$a" "$next"); i=$((i+2)); continue ;;
      -pix_fmt|-pix_fmt:v)
        if [[ "$vendor" != nvidia && "$next" == yuv420p ]]; then next=nv12; fi
        [[ "$vendor" == amd ]] || new_args+=("$a" "$next")
        i=$((i+2)); continue ;;
      -vf|-filter:v)
        vf_idx=${#new_args[@]}
        new_args+=("$a" "$next"); i=$((i+2)); continue ;;
    esac
    new_args+=("$a"); i=$((i+1))
  done
  if [[ "$vendor" == amd ]]; then
    # VA-API encoders take GPU frames: open the device and upload after any filters.
    if [[ $vf_idx -ge 0 ]]; then
      new_args[$((vf_idx+1))]="${new_args[$((vf_idx+1))]},format=nv12,hwupload"
    else
      local last=$(( ${#new_args[@]} - 1 ))
      new_args=("${new_args[@]:0:$last}" -vf "format=nv12,hwupload" "${new_args[$last]}")
    fi
    if [[ $first_input -ge 0 ]]; then
      new_args=("${new_args[@]:0:$first_input}" -vaapi_device "$node" "${new_args[@]:$first_input}")
    fi
  fi
  ARGS=("${new_args[@]}")
  log "Video encoding moved to the GPU ($vendor)"
}

# True when every named codec (h264, hevc) encodes one test frame on the GPU through the given
# kind (qsv, vaapi, nvenc). Each result is kept in /tmp for the life of the container.
# SNAPPIER_ENC_OK=1|0 (and SNAPPIER_QSV_OK for Quick Sync) override the test; the build
# tests use them.
encoders_work(){
  local kind="$1" codec cache node; shift
  for codec in "$@"; do
    if [[ "$kind" == qsv && -n "${SNAPPIER_QSV_OK:-}" ]]; then
      [[ "$SNAPPIER_QSV_OK" == 1 ]] || return 1; continue
    fi
    if [[ -n "${SNAPPIER_ENC_OK:-}" ]]; then
      [[ "$SNAPPIER_ENC_OK" == 1 ]] || return 1; continue
    fi
    cache="/tmp/snappier-enc-${kind}-${codec}"
    # A failure is tried again after 10 minutes: the GPU may only have been busy.
    if [[ ! -s "$cache" || ( "$(cat "$cache" 2>/dev/null)" != 1 && -n "$(find "$cache" -mmin +10 2>/dev/null)" ) ]]; then
      node="$(gpu_node)"
      local -a hw=() vf=(-vf format=nv12)
      case "$kind" in
        qsv)   hw=(-init_hw_device "qsv=qsv:hw_any,child_device=${node}") ;;
        vaapi) hw=(-vaapi_device "$node"); vf=(-vf format=nv12,hwupload) ;;
        nvenc) vf=() ;;
      esac
      if timeout 15 "${FFMPEG_REAL}" -hide_banner -v error "${hw[@]}" -f lavfi -i "nullsrc=s=256x144:d=0.1" \
           "${vf[@]}" -c:v "${codec}_${kind}" -frames:v 1 -f null - >/dev/null 2>&1; then
        echo 1 > "$cache"
      else
        echo 0 > "$cache"
      fi
    fi
    [[ "$(cat "$cache" 2>/dev/null)" == 1 ]] || return 1
  done
  return 0
}

# -------- Remux of a finished recording (.ts to .mkv) --------
# Every attempt writes "<folder>/.ffmpeg-wrapper/.<name>.ffmpeg-wrapper-<pid>.mkv" (unique to
# this run, and in a folder of its own, so that it is not taken for a recording). It is renamed
# over the .mkv (atomic within one folder) only when FFmpeg exits 0 AND the file is proven whole:
# ffprobe finds a stream, a duration above 0 and the input's kinds of stream (video, audio); the
# .ts can be read to its end; the .mkv holds its video packets and as much audible sound; and
# the .mkv is on the disk. An exit 0 means that the .ts is no longer needed, so whatever cannot
# be checked counts as a failure. On a failure or a stop only this run's temporary file is
# deleted, so an existing .mkv survives and two runs cannot delete each other's work. A killed
# run leaves at most its temporary file, which the next remux in that folder removes.
# Runs for one .mkv can overlap or follow each other, for example after a recording is stopped
# early. They wait for each other, and one that finds the work done reports success.

# Attempts B and C. -dn: Matroska cannot hold data streams (SCTE-35, ID3), and FFmpeg
# refuses the whole copy if one is mapped. The larger queue avoids "Too many packets
# buffered" on streams that start far apart.
REMUX_OUTPUT_OPTS=(-dn -max_muxing_queue_size 4096)
REMUX_TIMEOUT=1800          # seconds per FFmpeg attempt or full read; more for a large file on a slow disk
REMUX_SLOWEST=2000000       # bytes a second that are still waited for
REMUX_PROBE_TIMEOUT=20      # seconds for ffprobe to describe the output
REMUX_INPUT_TIMEOUT=120     # the same for the input, whose disk may have to spin up first
REMUX_STAT_TIMEOUT=10       # seconds per file size / free space query
REMUX_KILL_AFTER=10         # seconds a helper gets to stop after a TERM before it is killed
REMUX_LOG_LINES=100         # lines of each attempt's FFmpeg output kept in LOG_FILE

# FFmpeg options that take no value (FFmpeg 8 and 9; any of them may also carry a "no"
# prefix, such as -nostdin). Every other option is taken to have a value. A wrong guess
# only makes is_remux say "not a remux", and the command then runs unchanged.
FFMPEG_FLAG_OPTIONS=" L accurate_seek an auto_conversion_filters autorotate autoscale
  benchmark benchmark_all bitexact bsfs buildconf codecs colors copy_unknown copyinkf copyts
  debug_ts decoders demuxers devices display_hflip display_vflip dispositions dn dump encoders
  filters find_stream_info fix_sub_duration fix_sub_duration_heartbeat force_fps formats hex
  hide_banner hwaccels ignore_unknown layouts license muxers n pix_fmts print_graphs
  protocols re recast_media report sample_fmts shortest sn start_at_zero stats stdin version
  vn vstats xerror y "

REMUX_INPUT=""              # set by is_remux: first local .ts input, without "file:"
REMUX_OUTPUT=""             # set by is_remux: the .mkv, without "file:"
REMUX_NO_OVERWRITE=0        # set by is_remux: 1 when the server gave -n
REMUX_RC=0                  # exit code of the last attempt
CHILD_RC=0                  # exit code of the last helper
CAPTURED=""                 # standard output of the last capture
_remux_dir=""
_remux_in_types=""          # the input's streams, "index,codec,kind" per line, once probed
_remux_in_sound=""          # "stream length" of the input's decoded sound, once measured
_remux_full=0               # 1 when the disk was full
_remux_unreadable=0         # 1 when the input could not be read to its end
_remux_tmp=""               # this run's temporary output while it may exist
_remux_priv=""              # private folder for FFmpeg's output (log only)
_remux_child=""             # process id of the running helper
_remux_stop=""              # name of the first stop signal received
_remux_signals=0

is_url(){ [[ "$1" =~ ^[A-Za-z][A-Za-z0-9+.-]*:// ]]; }
# FFmpeg's names for standard input/output and other pipes.
is_pipe_name(){ [[ "$1" == - || "$1" == pipe:* || "$1" == fd:* ]]; }

# True when ARGS converts a local .ts file to one local .mkv file: exactly one output, the
# last argument, ending in .mkv, a local path ("file:" allowed), matroska if -f is given for
# it; at least one input is a local .ts; and no input or option value is a pipe, since a
# remux runs FFmpeg with stdin and stdout redirected. Arguments are read the way FFmpeg
# reads them: an option takes the next argument unless it is a flag, anything else is an
# output.
is_remux(){
  local n=${#ARGS[@]} i a v name path outputs=0 out_idx=-1 out_format="" last_format=""
  REMUX_INPUT=""; REMUX_OUTPUT=""; REMUX_NO_OVERWRITE=0
  for ((i = 0; i < n; i++)); do
    a="${ARGS[i]}"
    if [[ "$a" == -i ]]; then
      (( i + 1 < n )) || return 1
      v="${ARGS[i+1]}"
      is_pipe_name "$v" && return 1
      path="${v#file:}"
      if [[ -z "$REMUX_INPUT" && "${path,,}" == *.ts ]] && ! is_url "$path"; then
        REMUX_INPUT="$path"
      fi
      i=$((i + 1)); last_format=""
    elif [[ "$a" == -?* ]]; then
      name="${a#-}"; name="${name%%:*}"
      if [[ "$FFMPEG_FLAG_OPTIONS" == *[[:space:]]"$name"[[:space:]]* ||
            ( "$name" == no?* && "$FFMPEG_FLAG_OPTIONS" == *[[:space:]]"${name#no}"[[:space:]]* ) ]]; then
        [[ "$name" == n ]] && REMUX_NO_OVERWRITE=1
        continue
      fi
      (( i + 1 < n )) || return 1
      v="${ARGS[i+1]}"
      is_pipe_name "$v" && return 1
      [[ "$name" == f ]] && last_format="$v"
      i=$((i + 1))
    else
      outputs=$((outputs + 1)); out_idx=$i; out_format="$last_format"; last_format=""
    fi
  done
  # FFmpeg ignores options after the last output.
  [[ $outputs -eq 1 && $out_idx -eq $((n - 1)) && -n "$REMUX_INPUT" ]] || return 1
  path="${ARGS[n-1]#file:}"
  [[ "${path,,}" == *.mkv ]] && ! is_url "$path" && ! is_pipe_name "$path" || return 1
  [[ -z "$out_format" || "$out_format" == matroska ]] || return 1
  REMUX_OUTPUT="$path"
}

# Whole MiB, for log messages.
mib(){ printf '%s' "$(( $1 / 1048576 ))"; }

# Remembers the first stop signal and stops the running helper. TERM whatever the signal:
# timeout(1) passes it on to FFmpeg (which treats it as "finish now") and kills FFmpeg if
# it is still running REMUX_KILL_AFTER seconds later.
remux_on_signal(){
  _remux_signals=$((_remux_signals + 1))
  [[ -n "$_remux_stop" ]] || _remux_stop="$1"
  if [[ -n "$_remux_child" ]]; then kill -s TERM "$_remux_child" 2>/dev/null || true; fi
}

# Every helper (FFmpeg, ffprobe, stat) runs as "setpriv --pdeathsig TERM -- timeout -k
# REMUX_KILL_AFTER <limit> <command>" in the background while the wrapper waits, so a stop
# signal is acted on at once. setpriv has the kernel TERM timeout if this shell is
# SIGKILLed, and timeout passes that on.

# Waits for the running helper and sets CHILD_RC. A trapped signal makes wait return early
# (status above 128) while the helper still runs, so it waits again until it has ended.
remux_wait_child(){
  local seen
  while :; do
    seen=$_remux_signals
    CHILD_RC=0
    wait "$_remux_child" || CHILD_RC=$?
    [[ $CHILD_RC -gt 128 && $_remux_signals -ne $seen && -e /proc/$_remux_child ]] || break
  done
  _remux_child=""
}

# Runs a short query (stat, ffprobe) and puts its standard output in CAPTURED, read through
# a pipe, so a full TMPDIR cannot lose the answer. Returns the query's exit code, or 1 when
# not started because a stop came in.
capture(){
  local limit="$1" fd
  shift
  CAPTURED=""; CHILD_RC=1
  [[ -z "$_remux_stop" ]] || return 1
  exec {fd}< <(exec setpriv --pdeathsig TERM -- timeout -k "$REMUX_KILL_AFTER" "$limit" "$@" </dev/null 2>/dev/null)
  _remux_child=$!
  # A stop that came in while the helper was being started is passed on now.
  if [[ -n "$_remux_stop" ]]; then kill -s TERM "$_remux_child" 2>/dev/null || true; fi
  # A stop signal runs its handler during this read; the helper then ends and the pipe closes.
  IFS= read -r -d '' -u "$fd" CAPTURED || true
  exec {fd}<&-
  remux_wait_child
  return "$CHILD_RC"
}

# EXIT trap of a remux: removes this run's temporary output (never the .mkv) and private folder.
remux_cleanup(){
  if [[ -n "$_remux_tmp" && -e "$_remux_tmp" ]]; then
    if rm -f -- "$_remux_tmp" 2>/dev/null; then
      log "Removed this run's temporary file $_remux_tmp"
    else
      log "Could not remove this run's temporary file $_remux_tmp"
    fi
  fi
  _remux_tmp=""
  if [[ -n "$_remux_priv" ]]; then rm -rf -- "$_remux_priv" 2>/dev/null || true; fi
  _remux_priv=""
}

# After a stop signal: exit 128 + its number (the EXIT trap removes the temporary file).
remux_exit_if_stopped(){
  local signum
  [[ -n "$_remux_stop" ]] || return 0
  signum="$(kill -l "$_remux_stop")"
  log "Remux stopped by SIG$_remux_stop; exiting with $((128 + signum))"
  exit $((128 + signum))
}

# Fills the caller's array "server" with the server's arguments without its output, for
# attempt $1. A: unchanged. B and C: "-map N" (every stream of input N) becomes "-map N:u"
# (only usable streams), or every input's usable streams when no -map was given; FFmpeg looks
# further into the first input; "-c copy" is limited to video and audio, so FFmpeg picks its
# Matroska default for subtitles, and a subtitle copy option goes. C also leaves out the audio
# copy, as the audio is re-encoded.
remux_server_args(){
  local n=$(( ${#ARGS[@]} - 1 )) i a next inputs=0 maps=0
  server=()
  for ((i = 0; i < n; i++)); do
    a="${ARGS[i]}"; next="${ARGS[i+1]}"
    if [[ "$a" == -i ]]; then
      [[ "$1" == A || $inputs -gt 0 ]] || server+=("${REMUX_LOOK[@]}")
      inputs=$((inputs + 1))
    fi
    [[ "$a" == -map ]] && maps=1
    if [[ "$1" != A && $((i + 1)) -lt $n ]]; then
      if [[ "$a" == -map && "$next" =~ ^[0-9]+$ ]]; then
        server+=(-map "$next:u"); i=$((i + 1)); continue
      fi
      if [[ "$next" == copy ]]; then
        case "$a" in
          -c|-codec) server+=(-c:v copy); [[ "$1" == C ]] || server+=(-c:a copy); i=$((i + 1)); continue ;;
          -c:a|-codec:a|-acodec) if [[ "$1" == C ]]; then i=$((i + 1)); continue; fi ;;
          -c:s|-codec:s|-scodec) i=$((i + 1)); continue ;;
        esac
      fi
    fi
    server+=("$a")
  done
  if [[ "$1" != A && $maps -eq 0 ]]; then
    for ((i = 0; i < inputs; i++)); do server+=(-map "$i:u"); done
  fi
}

# Reads the .mkv $1 to its end and sets COUNTED to the packets of its first picture track and
# COUNTED_SOUND to those of its first sound track, the ones a player uses (0: none). Fails when the
# file cannot be read to its end, which FFmpeg and ffprobe do not report: both stop at a read error
# and exit 0.
COUNTED=0
COUNTED_SOUND=0
remux_count(){
  # shellcheck disable=SC2016 # expanded by the inner bash
  capture "$REMUX_TIMEOUT" bash -c 'set -o pipefail; cat -- "$1" | "$2" -v error -count_packets \
    -show_entries stream=index,codec_type,nb_read_packets -of csv=p=0 pipe:0' _ "$1" "$FFPROBE" || return 1
  read -r COUNTED COUNTED_SOUND <<< "$(awk -F, '($2 in n) || $3 !~ /^[0-9]+$/ { next } { n[$2] = $3 }
    END { print n["video"] + 0, n["audio"] + 0 }' <<< "$CAPTURED")"
}

# Reads the recording to its end, with the same failure, and sets _remux_scan to a line "index kind
# packets elsewhere" for each video and audio stream. "elsewhere" is how many packets another stream
# of the kind had while this one had none for a while (100 packets, some 2 seconds): the picture or
# the sound may have moved there, and a copy of this one is only a part.
# A stream that starts after FFmpeg's look at the file is in no list and in no copy. FFmpeg reports
# it, and _remux_late then names its kind. It may be the rest of the picture or sound under another
# number (a channel that changes its streams) or an extra language; the two cannot be told apart
# with certainty, so either one keeps the .ts.
REMUX_LOOK=(-analyzeduration 30000000 -probesize 50000000)     # sound may start seconds after the picture
_remux_scan=""
_remux_late=""
remux_scan_input(){
  # shellcheck disable=SC2016 # expanded by the inner bash
  capture "$REMUX_TIMEOUT" bash -c 'set -o pipefail; f="$1" p="$2" a="$3"; shift 3
    cat -- "$f" | "$p" -v error "$@" -show_entries packet=codec_type,stream_index -of csv=p=0 pipe:0 | awk -F, "$a"' _ "$REMUX_INPUT" "$FFPROBE" '
    ($1 == "video" || $1 == "audio") && $2 ~ /^[0-9]+$/ {
      k = $2
      if (!(k in kind)) { for (o in kind) if (kind[o] == $1) run[k, o] = n[o]; kind[k] = $1 }
      n[k]++
      for (o in kind) if (o != k && kind[o] == $1) { run[o, k]++; if (run[k, o] >= 100) away[k, o] += run[k, o]; run[k, o] = 0 } }
    END {
      for (k in kind) {
        most = 0
        for (o in kind) if (o != k && kind[o] == kind[k]) { a = away[k, o] + (run[k, o] >= 100 ? run[k, o] : 0); if (a > most) most = a }
        print k, kind[k], n[k], most
      } }' "${REMUX_LOOK[@]}" || return 1
  _remux_scan="$CAPTURED"
  # shellcheck disable=SC2016 # expanded by the inner bash
  capture "$REMUX_TIMEOUT" bash -c 'set -o pipefail; f="$1" ff="$2"; shift 2
    cat -- "$f" | LC_ALL=C "$ff" -hide_banner -nostats -loglevel info "$@" -f mpegts -i pipe:0 -map "0:v?" -map "0:a?" -c copy -f null - 2>&1 |
      sed -n -E "s/.*New (video|audio) stream .*/\1/p" | sort -u' _ "$REMUX_INPUT" "$FFMPEG_REAL" "${REMUX_LOOK[@]}" || return 1
  _remux_late="${CAPTURED//$'\n'/ }"
}

# For the kind $1 (video, audio), sets NEED to the packets the copy of input stream $2 must hold, and
# succeeds when that stream has only a part of the picture or sound. Without a known number the
# largest stream counts, and any stream with only a part.
NEED=0
remux_judge(){
  local answer
  answer="$(awk -v kind="$1" -v want="$2" '
    $2 != kind { next }
    { if ($3 > max) max = $3 }
    want == "" || $1 == want {
      n = $3; all = $3 + $4; ok = 300 + all / 1000; if (ok > all / 2) ok = all / 2
      if ($4 > ok) part = 1 }
    END { print (want != "" && n != "" ? n : max) + 0, part + 0 }' <<< "$_remux_scan")"
  NEED="${answer% *}"
  [[ "${answer#* }" == 1 ]]
}

# A copy may lack the pictures before the first keyframe and a few damaged ones: 300 packets
# and 0.1% are allowed, but never more than half.
remux_allowed(){
  local allowed=$(( 300 + $1 / 1000 ))
  (( allowed <= $1 / 2 )) || allowed=$(( $1 / 2 ))
  echo "$allowed"
}

# Decodes the sound of file $1 (its stream $2, such as 0:1; more words are input options) and sets
# COUNTED to its length in bytes of 8 kHz mono (8000 a
# second). A copied .mkv can hold every packet and still go silent: it keeps the first AAC
# layout only, so after a channel changes from stereo to 5.1 nothing decodes any more.
remux_sound(){
  # shellcheck disable=SC2016 # expanded by the inner bash
  capture "$REMUX_TIMEOUT" bash -c 'f="$1" ff="$2" m="$3"; shift 3
    "$ff" -nostdin -v quiet "$@" -i "file:$f" -map "$m" -vn -sn -dn -ac 1 -ar 8000 -f u8 pipe:1 | wc -c' _ "$1" "$FFMPEG_REAL" "$2" "${@:3}" || return 1
  COUNTED="${CAPTURED//[[:space:]]/}"
  [[ "$COUNTED" =~ ^[0-9]+$ ]]
}

# True when the .mkv $1 holds the whole input and is on the disk (remux_allowed says how many
# pictures may be missing). Of the sound, 300 packets or 1% may be missing from a copy, and a tenth
# may decode differently (damaged packets). $2 and $3 are the input's streams that became its first
# picture and its first sound, empty when not known; $4 is 1 when the sound was re-encoded.
remux_whole(){
  local out="$1" video="$2" audio="$3" need sound allowed
  if [[ -z "$_remux_scan" ]] && ! remux_scan_input; then
    [[ -n "$_remux_stop" ]] || _remux_unreadable=1
    log "Check failed: $REMUX_INPUT could not be read to its end"
    return 1
  fi
  if [[ -n "$_remux_late" ]]; then
    log "Check failed: another ${_remux_late% } stream starts part-way through the recording, and a copy would leave it out"
    return 1
  fi
  if remux_judge audio "$audio"; then
    log "Check failed: the recording's sound is split over several streams, and the .mkv would play only one of them"
    return 1
  fi
  sound=$NEED
  if remux_judge video "$video"; then
    log "Check failed: the recording's picture is split over several streams, and the .mkv would play only one of them"
    return 1
  fi
  need=$NEED
  remux_count "$out" || { log "Check failed: the output could not be read to its end"; return 1; }
  if (( COUNTED < need - $(remux_allowed "$need") )); then
    log "Check failed: the output holds $COUNTED of the input's $need video packets"
    return 1
  fi
  need="$COUNTED of $need"
  allowed=$(( sound / 100 > 300 ? sound / 100 : 300 )); (( allowed <= sound / 2 )) || allowed=$(( sound / 2 ))
  if [[ "${4:-0}" != 1 ]] && (( COUNTED_SOUND < sound - allowed )); then
    log "Check failed: the output holds $COUNTED_SOUND of the input's $sound sound packets"
    return 1
  fi
  if [[ "$_remux_in_types" == *,audio$'\n'* ]]; then
    audio="0:${audio:-a:0}"
    if [[ "$_remux_in_sound" != "$audio "* ]]; then
      remux_sound "$REMUX_INPUT" "$audio" "${REMUX_LOOK[@]}" || { log "Check failed: the input's sound could not be measured"; return 1; }
      _remux_in_sound="$audio $COUNTED"
    fi
    remux_sound "$out" 0:a:0 || { log "Check failed: the output's sound could not be measured"; return 1; }
    if (( COUNTED < ${_remux_in_sound#* } - ${_remux_in_sound#* } / 10 )); then
      log "Check failed: the output plays $((COUNTED / 8000)) s of the input's $((${_remux_in_sound#* } / 8000)) s of sound"
      return 1
    fi
  fi
  # A full or failing disk may only show when the data is written out. Some network file
  # systems do not know this request; that is not an error.
  # shellcheck disable=SC2016 # expanded by the inner bash
  if ! capture "$REMUX_TIMEOUT" bash -c 'e="$(LC_ALL=C sync -- "$1" 2>&1)" || [[ "$e" == *"Invalid argument"* || "$e" == *"not supported"* ]]' _ "$out"; then
    log "Check failed: the output could not be written to the disk"
    return 1
  fi
  log "Check passed: $need video packets, all of the sound, written to the disk"
}

# Runs one attempt: the real FFmpeg with the given arguments (output last), then the check
# of its output. Sets REMUX_RC to FFmpeg's exit code, or 1 when FFmpeg exited 0 but the
# output failed the check. Returns 0 only for a good output.
remux_attempt(){
  local label="$1" started out=/dev/null line streams=0 duration="" missing="" t block stamp from_video="" from_audio=""
  shift
  log "Attempt $label: $FFMPEG_REAL $(quote_args "$@")"
  # FFmpeg's output goes to a private file for the log; without one it is not logged.
  if [[ -n "$_remux_priv" ]] && : 2>/dev/null > "$_remux_priv/ffmpeg-$label.txt"; then
    out="$_remux_priv/ffmpeg-$label.txt"
  else
    log "No writable temporary folder: FFmpeg's output of attempt $label is not logged"
  fi
  started=$SECONDS
  CHILD_RC=1
  if [[ -z "$_remux_stop" ]]; then
    setpriv --pdeathsig TERM -- timeout -k "$REMUX_KILL_AFTER" "$REMUX_TIMEOUT" "$FFMPEG_REAL" "$@" </dev/null >"$out" 2>&1 &
    _remux_child=$!
    if [[ -n "$_remux_stop" ]]; then kill -s TERM "$_remux_child" 2>/dev/null || true; fi
    remux_wait_child
  fi
  REMUX_RC=$CHILD_RC

  # The last REMUX_LOG_LINES lines go to LOG_FILE framed, in one write (built in a file
  # first). FFmpeg redraws its progress line with carriage returns, so those become line
  # breaks; only the last 64 KiB are read, which keeps the block small enough.
  if [[ -s "$out" && "$out" != /dev/null ]]; then
    block="$_remux_priv/block"
    {
      stamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      {
        printf '[ffmpeg-wrapper] %s FFmpeg output of attempt %s (last %s lines):\n' "$stamp" "$label" "$REMUX_LOG_LINES"
        tail -c 65536 -- "$out" | tr '\r' '\n' | sed '/^[[:space:]]*$/d' | tail -n "$REMUX_LOG_LINES"
        printf '[ffmpeg-wrapper] %s End of attempt %s output\n' "$stamp" "$label"
      } > "$block"
      rotate_log_once
      cat -- "$block" >> "$LOG_FILE"
    } 2>/dev/null
    rm -f -- "$block" 2>/dev/null
  fi
  # FFmpeg says which stream went where: "Stream #0:3 -> #0:1 (copy)".
  if [[ "$out" != /dev/null ]]; then
    while read -r line; do
      t="$(awk -F, -v i="$line" '$1 == i { print $3; exit }' <<< "$_remux_in_types")"
      if [[ "$t" == video && -z "$from_video" ]]; then from_video="$line"; fi
      if [[ "$t" == audio && -z "$from_audio" ]]; then from_audio="$line"; fi
    done < <(LC_ALL=C sed -n -E 's/^ *Stream #0:([0-9]+).* -> #0:[0-9]+ .*/\1/p' -- "$out" 2>/dev/null)
  fi
  if [[ $REMUX_RC -ne 0 && "$out" != /dev/null ]] && grep -q 'No space left on device' -- "$out" 2>/dev/null; then _remux_full=1; fi
  [[ "$out" == /dev/null ]] || rm -f -- "$out"

  if [[ $REMUX_RC -eq 124 ]]; then
    log "Attempt $label hit the ${REMUX_TIMEOUT}s time limit"
  fi
  log "Attempt $label ended with exit code $REMUX_RC after $((SECONDS - started))s"
  remux_exit_if_stopped
  [[ $REMUX_RC -eq 0 ]] || return 1

  # FFmpeg can exit 0 and still leave nothing usable (every packet cut away, or the video
  # dropped). The output needs each kind of stream (video, audio) the input has.
  if [[ ! -s "$_remux_tmp" ]]; then
    log "Check failed: the output is missing or empty"
  else
    if ! capture "$REMUX_PROBE_TIMEOUT" "$FFPROBE" -v error -show_entries stream=index,codec_type:format=duration \
         -of default=noprint_wrappers=1 "file:$_remux_tmp"; then
      log "Check failed: ffprobe could not read the output"
    else
      while IFS= read -r line; do
        case "$line" in
          index=*) streams=$((streams + 1)) ;;
          duration=*) duration="${line#duration=}" ;;
        esac
      done <<< "$CAPTURED"
      for t in video audio; do
        if [[ "$_remux_in_types" == *[$'\n',]"$t"$'\n'* && "$CAPTURED" != *"codec_type=$t"* ]]; then missing+=" $t"; fi
      done
      # A duration above 0: a plain decimal number with a non-zero digit in it.
      if [[ $streams -ge 1 && -z "$missing" && "$duration" =~ ^[0-9]*\.?[0-9]+$ && "$duration" =~ [1-9] ]]; then
        log "Check passed: $streams stream(s), ${duration}s"
        if remux_whole "$_remux_tmp" "$from_video" "$from_audio" "$([[ $label != C ]] || echo 1)"; then
          remux_exit_if_stopped
          return 0
        fi
      else
        log "Check failed: ffprobe found $streams stream(s), duration '${duration:-none}'${missing:+ and no$missing} in the output"
      fi
    fi
  fi
  remux_exit_if_stopped
  REMUX_RC=1
  return 1
}

# Sets _remux_in_types to the input's streams, a line "index,codec,kind" each. Fails when
# ffprobe finds neither video nor audio.
remux_input_types(){
  [[ -z "$_remux_in_types" ]] || return 0
  capture "$REMUX_INPUT_TIMEOUT" "$FFPROBE" -v error "${REMUX_LOOK[@]}" -show_entries stream=index,codec_name,codec_type -of csv=p=0 "file:$REMUX_INPUT" || return 1
  [[ "$CAPTURED" == *,video* || "$CAPTURED" == *,audio* ]] || return 1
  _remux_in_types=$'\n'"$CAPTURED"$'\n'
}

# True when another attempt is pointless because of the input itself.
remux_give_up(){
  if [[ -n "$_remux_late" ]]; then
    log "Remux failed: no copy can hold all of this recording; the .ts, which does, is kept"
    return 0
  fi
  [[ $_remux_unreadable -eq 1 ]] || return 1
  log "Remux failed: the input is damaged or its disk does not answer; it is kept as it is"
}

# Renames the checked temporary file over the .mkv. With -n from the server an existing
# .mkv is kept (mv -n; it may have appeared while the attempt ran) and this fails. Once
# renamed, the result is final: a later stop does not remove it.
remux_finalize(){
  local how=-fT rc=0
  [[ $REMUX_NO_OVERWRITE -eq 0 ]] || how=-nT
  mv "$how" -- "$_remux_tmp" "$REMUX_OUTPUT" 2>/dev/null || rc=$?
  if [[ $rc -ne 0 || -e "$_remux_tmp" || ! -s "$REMUX_OUTPUT" ]]; then
    log "Could not rename $_remux_tmp to $REMUX_OUTPUT$([[ $REMUX_NO_OVERWRITE -eq 1 ]] && echo ' (it exists and -n was given)')"
    return 1
  fi
  _remux_tmp=""
}

# Returns 0 on success or when -n was given and the .mkv exists (as FFmpeg does), 1 when
# there is not enough space or the result could not be put in place, otherwise the last
# attempt's exit code. Called as "run_remux || rc=$?", so errexit is off in here.
run_remux(){
  local s f pid lock prefix size="" avail="" blocks bsize need rc=0 n=0
  local rate="${REMUX_AUDIO_BITRATE:-${CATCHUP_AUDIO_BITRATE:-384k}}"
  local -a server=() overwrite=(-y) bsf=() teletext=()
  # From here on a stop signal is remembered and acted on at the next safe point, and every
  # exit removes this run's temporary file.
  for s in TERM INT HUP USR1 USR2 ALRM PIPE; do
    # shellcheck disable=SC2064 # $s is meant to be expanded now
    trap "remux_on_signal $s" "$s"
  done
  trap remux_cleanup EXIT
  log "Remux started: $REMUX_INPUT -> $REMUX_OUTPUT"
  _remux_dir="$(dirname -- "$REMUX_OUTPUT")"
  name="$(basename -- "$REMUX_OUTPUT")"

  # One run at a time for each .mkv. The lock goes with this process.
  if { exec {lock}>> "/tmp/snappier-remux-$(printf '%s' "$REMUX_OUTPUT" | sha256sum | cut -c1-32).lock"; } 2>/dev/null; then
    until flock -n "$lock"; do remux_exit_if_stopped; sleep 1; done
    remux_exit_if_stopped
  fi
  if [[ -s "$REMUX_OUTPUT" && ( ! -e "$REMUX_INPUT" || "$REMUX_OUTPUT" -nt "$REMUX_INPUT" ) ]]; then
    # With the .ts still there the .mkv is checked first: a conversion that was cut off (by an older
    # image or another program) leaves one that is newer, too.
    if [[ ! -e "$REMUX_INPUT" ]] || { remux_input_types && remux_whole "$REMUX_OUTPUT" "" ""; }; then
      log "Remux not run: $REMUX_OUTPUT was already made from this recording"
      return 0
    fi
    remux_exit_if_stopped
    if [[ $REMUX_NO_OVERWRITE -eq 1 ]]; then
      log "Remux not run: $REMUX_OUTPUT exists and -n was given, but it could not be shown to hold the whole recording"
      return 1
    fi
    _remux_unreadable=0
    log "The .mkv that is there could not be shown to hold the whole recording: converting again"
  fi

  # A file name can have 255 bytes; a long one is replaced by its checksum in the temporary name.
  if (( $(LC_ALL=C; printf '%s' "${#name}") > 200 )); then name="$(printf '%s' "$name" | sha256sum | cut -c1-32)"; fi
  prefix="$_remux_dir/.ffmpeg-wrapper/.$name.ffmpeg-wrapper-"
  mkdir -- "$_remux_dir/.ffmpeg-wrapper" 2>/dev/null || true
  _remux_priv="$(mktemp -d -t ffmpeg-wrapper.XXXXXX 2>/dev/null)"

  if [[ $REMUX_NO_OVERWRITE -eq 1 ]]; then
    overwrite=()
    if [[ -e "$REMUX_OUTPUT" ]]; then
      log "Remux not run: $REMUX_OUTPUT exists and -n was given"
      return 0
    fi
  fi

  # Leftovers of earlier runs (also beside the .mkv, where older images put them) go first, so their space counts as free in the check. A file
  # is kept only while its run may still be going: its process exists (and is not this one)
  # and the file changed in the last 10 minutes (a running FFmpeg writes all the time; the
  # time covers a process id reused after a container restart).
  for f in "$_remux_dir"/.ffmpeg-wrapper/.*.ffmpeg-wrapper-*.mkv "$_remux_dir/.$name.ffmpeg-wrapper-"*.mkv; do
    pid="${f##*.ffmpeg-wrapper-}"; pid="${pid%.mkv}"
    [[ -f "$f" && "$pid" =~ ^[0-9]+$ ]] || continue
    if [[ "$pid" != "$$" && -e /proc/$pid ]] && (( $(stat -c %Y -- "$f" 2>/dev/null || echo 0) > EPOCHSECONDS - 600 )); then
      continue
    fi
    rm -f -- "$f" 2>/dev/null && log "Removed a temporary file left by an earlier run: $f"
  done

  # Free space must be at least the input's size plus 10%; if either number cannot be read
  # the remux goes ahead. statfs (stat -f), unlike df's text, cannot be misread when a
  # mount's source name contains spaces.
  capture "$REMUX_STAT_TIMEOUT" stat -L -c %s -- "$REMUX_INPUT" && size="${CAPTURED//[[:space:]]/}"
  remux_exit_if_stopped
  capture "$REMUX_STAT_TIMEOUT" stat -f -c '%a %S' -- "$_remux_dir" || rc=$?
  remux_exit_if_stopped
  if [[ $rc -eq 0 ]]; then
    read -r blocks bsize _ <<< "$CAPTURED"
    if [[ "$blocks" =~ ^[0-9]+$ && "$bsize" =~ ^[0-9]+$ ]]; then avail=$(( blocks * bsize )); fi
  elif [[ $rc -eq 124 || $rc -eq 137 ]]; then
    log "The folder $_remux_dir did not answer within ${REMUX_STAT_TIMEOUT}s"
  fi
  if [[ "$size" =~ ^[0-9]+$ ]] && (( size / REMUX_SLOWEST > REMUX_TIMEOUT )); then REMUX_TIMEOUT=$(( size / REMUX_SLOWEST )); fi
  if [[ ! "$size" =~ ^[0-9]+$ || ! "$avail" =~ ^[0-9]+$ ]]; then
    log "Space check skipped: could not read the input size or the free space in $_remux_dir"
  else
    need=$(( size + size / 10 ))
    if [[ $avail -lt $need ]]; then
      log "Space check failed: $(mib "$avail") MiB free in $_remux_dir, $(mib "$need") MiB needed (input $(mib "$size") MiB plus 10%)"
      log "Remux not run: not enough free space"
      _remux_full=1
      return 1
    fi
    log "Space check passed: $(mib "$avail") MiB free in $_remux_dir, $(mib "$need") MiB needed"
  fi
  _remux_tmp="$prefix$$.mkv"

  # The input's streams ("codec,kind" per line). Each AAC audio stream (n = its place among
  # the audio streams) gets the explicit ADTS filter in A and B: the muxer's own aborts the
  # copy on a corrupt AAC packet, and FFmpeg refuses the filter on any other audio.
  # MPEG-TS lists each stream twice (in its program and on its own): count each index once.
  if ! remux_input_types; then
    remux_exit_if_stopped
    log "Remux not run: ffprobe could not tell what $REMUX_INPUT holds, so a copy could not be checked"
    return 1
  fi
  local seen=" " x
  while IFS=, read -r x s f; do
    [[ -z "$x" || "$seen" == *" $x "* ]] && continue; seen+="$x "
    [[ "$s" == dvb_teletext ]] && teletext+=(-map "-0:$x")
    [[ "$f" == audio ]] && { [[ "$s" == aac ]] && bsf+=("-bsf:a:$n" aac_adtstoasc); n=$((n + 1)); }
  done <<< "$_remux_in_types"

  # Attempt A: the server's own copy, as plain FFmpeg would run it.
  remux_server_args A
  if remux_attempt A "${server[@]}" "${bsf[@]}" "${overwrite[@]}" "file:$_remux_tmp"; then
    remux_finalize || return 1
    log "Remux finished: $REMUX_OUTPUT (streams copied)"
    return 0
  fi
  rm -f -- "$_remux_tmp" 2>/dev/null
  remux_give_up && return 1

  # Attempt B: video and audio copied, only usable streams, no data streams, subtitles in
  # FFmpeg's Matroska default. DVB teletext is left out: Matroska cannot hold it, and this
  # FFmpeg cannot convert it.
  remux_server_args B
  log "Copy failed: retrying with usable streams only"
  if remux_attempt B "${server[@]}" "${teletext[@]}" "${bsf[@]}" "${REMUX_OUTPUT_OPTS[@]}" "${overwrite[@]}" "file:$_remux_tmp"; then
    remux_finalize || return 1
    log "Remux finished: $REMUX_OUTPUT (usable streams copied)"
    return 0
  fi
  rm -f -- "$_remux_tmp" 2>/dev/null
  remux_give_up && return 1

  # Attempt C: as B, but audio re-encoded to AAC and no subtitles. No audio filter: with
  # real FFmpeg, aresample=async=1 moved the audio 35 to 70 ms late after a timestamp jump,
  # while plain re-encoding keeps the input's timestamps.
  if [[ ! "$rate" =~ ^([0-9]+(\.[0-9]+)?[kKM]|[0-9]{4,})$ || ! "$rate" =~ [1-9] ]]; then
    log "REMUX_AUDIO_BITRATE '$rate' is not a bitrate (such as 192k, 384k or 256000): using 384k"
    rate=384k
  fi
  remux_server_args C
  log "Copy failed: retrying with the audio re-encoded to AAC at $rate"
  if remux_attempt C "${server[@]}" -c:a aac -b:a "$rate" -sn \
       "${REMUX_OUTPUT_OPTS[@]}" "${overwrite[@]}" "file:$_remux_tmp"; then
    remux_finalize || return 1
    log "Remux finished: $REMUX_OUTPUT (video copied, audio re-encoded)"
    return 0
  fi
  log "Remux failed: all three attempts failed, last exit code $REMUX_RC"
  return "$REMUX_RC"
}

main(){
  local a list rc=0
  ARGS=("$@")

  for a in "${ARGS[@]}"; do
    [[ "$a" == libfdk_aac ]] || continue
    list="$(timeout 15 "$FFMPEG_REAL" -hide_banner -encoders </dev/null 2>/dev/null)" || list=""
    if [[ ! "$list" =~ [[:space:]]libfdk_aac[[:space:]] ]]; then
      map_fdk_to_native_aac
      log "libfdk_aac is not in $FFMPEG_REAL: using the native aac encoder instead"
    fi
    break
  done

  map_video_encoder || log "GPU mapping returned an error; arguments left as they were"

  if is_remux; then
    run_remux || rc=$?
    if [[ $rc -ne 0 && ! -e "$REMUX_INPUT" && -s "$REMUX_OUTPUT" ]]; then
      log "The .ts is gone and its .mkv is there: nothing left to do"
      rc=0
    fi
    # The server shows the user why, from the last lines FFmpeg prints.
    if [[ $rc -ne 0 ]]; then
      if [[ $_remux_full -eq 1 ]]; then echo "$REMUX_OUTPUT: No space left on device" >&2
      else echo "$REMUX_OUTPUT: not converted, the .ts is kept (see logs/ffmpeg_wrapper.log)" >&2; fi
    fi
    exit "$rc"
  fi

  log "Running: $FFMPEG_REAL $(quote_args "${ARGS[@]}")"
  exec "$FFMPEG_REAL" "${ARGS[@]}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
