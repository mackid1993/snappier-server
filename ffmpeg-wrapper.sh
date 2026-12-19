#!/usr/bin/env bash
set -euo pipefail

# -------- Config (env tunables) --------

# Network flags (only flags snappier-server doesn't already pass)
# Snappier natively sets: -reconnect 1, -reconnect_streamed 1, -reconnect_at_eof 1, -reconnect_delay_max 2
# We only add: network error recovery + timeouts
NET_FLAGS=( -reconnect_on_network_error 1 -reconnect_on_http_error 4xx,5xx \
            -rw_timeout 15000000 -timeout 15000000 )
FFMPEG_REAL="/usr/bin/ffmpeg.real"

# Logging
LOG_FILE="/root/SnappierServer/logs/ffmpeg_wrapper.log"
LOG_MAX_BYTES=52428800  # 50 MB, then the log is moved aside once
_log_rotate_checked=0
log(){
  if [[ -n "${LOG_FILE}" ]]; then
    # Rotate if > 50MB (check once per ffmpeg invocation to avoid stat overhead)
    if [[ "${_log_rotate_checked}" == "0" && -f "${LOG_FILE}" ]]; then
      _log_rotate_checked=1
      local size
      size=$(stat -c%s "${LOG_FILE}" 2>/dev/null || echo 0)
      if [[ "$size" -gt "${LOG_MAX_BYTES}" ]]; then
        mv "${LOG_FILE}" "${LOG_FILE}.1" 2>/dev/null || true
      fi
    fi
    printf '[ffmpeg-wrapper] %s %s\n' "$(date -u +%FT%TZ)" "$*" >> "${LOG_FILE}" 2>/dev/null || true
  fi
}

# -------- Helpers --------
is_http_like(){ [[ "$1" == http://* || "$1" == https://* ]]; }
is_progress_flag(){ [[ "$1" == "-progress" || "$1" == "--progress" ]]; }

# -------- [mackid1993/snappier-server] Live recordings keep trying --------
# Snappier starts a live recording with -reconnect_delay_max 5. FFmpeg doubles its wait after every failed
# try and gives up once the wait would pass that number, so a recording survived about seven seconds of its
# channel being unreachable (three or four tries) and then ended for good, with exit code 0. A router
# restart or a provider hiccup of a minute cost the rest of the show.
# For a recording of a live channel that number is now LIVE_RECONNECT_DELAY_MAX (default 30): FFmpeg tries
# at 0, 1, 3, 7 and 15 seconds, so a drop of up to about 50 seconds is ridden out inside the same FFmpeg
# run, with no join in the file. FFmpeg cannot be told to keep a steady pace for longer (its wait only
# doubles, and a higher number means waits of minutes), so anything longer is handled by the restart
# further down. Catch-up, film and series downloads and dashboard playback are left alone: those have an
# end, and at their end FFmpeg must give up quickly.
LIVE_RECONNECT_DELAY_MAX="${LIVE_RECONNECT_DELAY_MAX:-30}"
LIVE_RESTART_WAIT_MAX="${LIVE_RESTART_WAIT_MAX:-30}"
# The file name carries the show's own end. Snappier may record past it (recording padding, up to 180
# minutes after), and it is Snappier that ends the recording. So FFmpeg is started again for up to this
# many minutes past the end in the name; without it, an outage near the end of a show cost the padding.
LIVE_AFTER_END_MINUTES=180
LIVE_FLAGS=()

is_live_recording(){
  local prev="" live_in=0 hls_out=0 arg
  for arg in "$@"; do
    if [[ "$prev" == "-i" ]] && is_http_like "$arg" && [[ "$arg" == */live/* ]]; then live_in=1; fi
    if [[ "$prev" == "-f" && "$arg" == "hls" ]]; then hls_out=1; fi
    prev="$arg"
  done
  [[ "$live_in" == "1" && "$hls_out" == "0" ]]
}

# Snappier also starts a live recording with -timeout 10000000: FFmpeg hangs up when its channel sends
# nothing for 10 seconds, and then connects again. A channel that arrives in bursts (one piece every few
# seconds) passes 10 seconds whenever a single piece is late, and every new connection starts with video
# the file already has, or after video it missed. So a late piece cost a join in the file: a few seconds
# shown twice or lost, and a broken picture until the next full frame. A recording of a live channel now
# waits LIVE_READ_TIMEOUT seconds (default 30) for video before it hangs up, so a late piece is just
# recorded late. A channel that is really gone is noticed after that many seconds instead of 10.
LIVE_READ_TIMEOUT="${LIVE_READ_TIMEOUT:-30}"
[[ "${LIVE_READ_TIMEOUT}" =~ ^[0-9]+$ && "${LIVE_READ_TIMEOUT}" -ge 10 ]] || LIVE_READ_TIMEOUT=30

extend_live_reconnect(){
  local new_args=() i=0 arg before_input=1
  while [[ $i -lt ${#ARGS[@]} ]]; do
    arg="${ARGS[$i]}"
    case "$arg" in
      -reconnect_delay_max|-reconnect_delay_total_max|-reconnect_max_retries)
        i=$((i+2)); continue ;;
      -timeout|-rw_timeout)
        # only the input's own setting, which stands before -i
        if [[ "${before_input}" == "1" ]]; then i=$((i+2)); continue; fi ;;
      -i) before_input=0 ;;
    esac
    new_args+=("$arg")
    i=$((i+1))
  done
  ARGS=("${new_args[@]}")
  LIVE_FLAGS=( -reconnect_delay_max "${LIVE_RECONNECT_DELAY_MAX}" -reconnect_delay_total_max 4294 -reconnect_max_retries 1000000
               -rw_timeout "$(( LIVE_READ_TIMEOUT * 1000000 ))" -timeout "$(( LIVE_READ_TIMEOUT * 1000000 ))" )
  # The general 15-second timeouts are left out for a live recording, so FFmpeg is given one value, not two.
  NET_FLAGS=( -reconnect_on_network_error 1 -reconnect_on_http_error 4xx,5xx )
}

# -------- [mackid1993/snappier-server] A live recording runs until its show ends --------
# FFmpeg's own retrying lasts under a minute (see above), and FFmpeg also ends on its own when the
# stream it is reading breaks in a way it cannot read past. A recording's file name carries the time
# its show ends:  Channel--Show--START--END--id.ts . So when FFmpeg ends before that time, it is started
# again, after a wait that doubles from 1 s to LIVE_RESTART_WAIT_MAX (default 30), and what it records is added to
# the end of the same file. That repeats until the end time. The added part's clock starts at the time
# that has passed since the recording began, so time in the file only moves forward: the file has a jump
# the length of the outage and nothing in it is repeated or out of order.
# Snappier ends a recording by signalling this wrapper; the signal is passed to FFmpeg and the wrapper
# then ends the same way it always did.

# Prints the end of the show as seconds since 1970 for an output file named ...--START--END--id.ts
recording_end_epoch(){
  local name; name="$(basename "$1")"
  [[ "$name" =~ --[0-9]{8}T[0-9]{6}[+-][0-9]{4}--([0-9]{4})([0-9]{2})([0-9]{2})T([0-9]{2})([0-9]{2})([0-9]{2})([+-][0-9]{4})--[0-9a-fA-F-]{36}\.ts$ ]] || return 1
  date -d "${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} ${BASH_REMATCH[4]}:${BASH_REMATCH[5]}:${BASH_REMATCH[6]} ${BASH_REMATCH[7]}" +%s 2>/dev/null
}

LIVE_CHILD=""
live_stopped(){
  if [[ -n "${LIVE_CHILD}" ]]; then
    kill -TERM "${LIVE_CHILD}" 2>/dev/null || true
    wait "${LIVE_CHILD}" 2>/dev/null || true
  fi
  trap - TERM INT
  kill -TERM $$
}

# $1 = end of the show (seconds since 1970). Uses ARGS, NET_FLAGS and LIVE_FLAGS.
run_live_until_show_ends(){
  local end="$1" out="${ARGS[-1]}" began wait_s=1 rc=0 run_start left
  local -a head=("${ARGS[@]:0:${#ARGS[@]}-1}")
  began=$(date +%s)
  trap live_stopped TERM INT

  "${FFMPEG_REAL}" "${NET_FLAGS[@]}" "${LIVE_FLAGS[@]}" "${ARGS[@]}" <&0 &
  LIVE_CHILD=$!; rc=0; wait "${LIVE_CHILD}" || rc=$?

  while :; do
    left=$(( end - $(date +%s) ))
    if (( left + LIVE_AFTER_END_MINUTES * 60 <= 10 )); then break; fi
    if (( left > 0 )); then
      log "Live recording: FFmpeg ended (exit ${rc}) with ${left}s of the show left; starting again in ${wait_s}s"
    else
      log "Live recording: FFmpeg ended (exit ${rc}) $(( -left ))s past the show's end; starting again in ${wait_s}s until Snappier ends the recording"
    fi
    sleep "${wait_s}" & LIVE_CHILD=$!; wait "${LIVE_CHILD}" || true
    wait_s=$(( wait_s * 2 > LIVE_RESTART_WAIT_MAX ? LIVE_RESTART_WAIT_MAX : wait_s * 2 ))
    run_start=$(date +%s)
    "${FFMPEG_REAL}" "${NET_FLAGS[@]}" "${LIVE_FLAGS[@]}" "${head[@]}" -output_ts_offset "$(( run_start - began ))" -f mpegts pipe:1 <&0 >> "${out}" &
    LIVE_CHILD=$!; rc=0; wait "${LIVE_CHILD}" || rc=$?
    # It ran for a while, so the channel was back: the next wait starts small again.
    if (( $(date +%s) - run_start > 60 )); then wait_s=1; fi
  done
  trap - TERM INT
  return "${rc}"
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
    if [[ ! -s "$cache" ]]; then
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

main(){
  START_TIME=$(date +%s%N)
  ARGS=()
  SAW_NET_INPUT=0
  HAS_TS_INPUT=0
  HAS_MKV_OUTPUT=0
  PREV_ARG=""

  for a in "$@"; do
    if is_http_like "$a"; then
      if ! is_progress_flag "$PREV_ARG"; then
        SAW_NET_INPUT=1
      fi
    fi

    if [[ "$PREV_ARG" == "-i" ]] && [[ "$a" == *.ts ]] && ! is_http_like "$a"; then
      HAS_TS_INPUT=1
    fi
    if [[ "$a" == *.mkv ]]; then
      HAS_MKV_OUTPUT=1
    fi

    ARGS+=("$a")
    PREV_ARG="$a"
  done

  # [mackid1993/snappier-server] This image's FFmpeg is built without the
  # non-free libfdk_aac (an FFmpeg build with it may not be redistributed).
  # When Snappier asks for libfdk_aac and this FFmpeg lacks it, use FFmpeg's
  # native AAC encoder with
  # the same bitrate/channel arguments, dropping fdk-only options.
  if [[ " ${ARGS[*]} " == *" libfdk_aac "* ]]; then
    fdk_help="$("${FFMPEG_REAL}" -hide_banner -h encoder=libfdk_aac 2>/dev/null || true)"
    if [[ "$fdk_help" != *"Encoder libfdk_aac"* ]]; then
      map_fdk_to_native_aac
      log "libfdk_aac not available in this FFmpeg; using native aac encoder"
    fi
  fi

  map_video_encoder

  if [[ "$HAS_TS_INPUT" == "1" && "$HAS_MKV_OUTPUT" == "1" ]]; then
    dest="${ARGS[-1]}"
    base_args=("${ARGS[@]:0:${#ARGS[@]}-1}")

    # Log remux start
    REMUX_START_TIME=$(date +%s)
    log "Starting remux operation: $(basename "${base_args[-1]}" .ts) -> $(basename "$dest")"

    # Check available disk space before starting remux
    dest_dir="$(dirname "$dest")"
    available_space=$(df "$dest_dir" 2>/dev/null | awk 'NR==2 {print $4}')  # Available in 1K blocks
    available_gb=$((available_space / 1024 / 1024))  # Convert to GB

    if [[ -n "$available_space" && "$available_gb" -lt 5 ]]; then
      log "ERROR: Insufficient disk space for remux: only ${available_gb}GB available, need at least 5GB"
      log "Remux cannot proceed - destination directory: $dest_dir"
      exit 1
    elif [[ -n "$available_gb" ]]; then
      log "Disk space check: ${available_gb}GB available for remux"
    fi

    copy_args=("${base_args[@]}")
    copy_args+=(
      -fflags +discardcorrupt
      -err_detect ignore_err
      -copyts
      -avoid_negative_ts make_zero
      -bsf:a aac_adtstoasc
      -max_muxing_queue_size 4096
      "$dest"
    )

    # Run with 30-minute timeout for remux operation
    # Note: Must inline ffmpeg call instead of using run_ffmpeg() function,
    # because timeout cannot execute shell functions (only binary executables)
    if [[ "${SAW_NET_INPUT}" == "1" ]]; then
      log "Executing remux (strategy 1): timeout 1800 ${FFMPEG_REAL} ${NET_FLAGS[*]} ... ${copy_args[-1]}"
      set +e
      timeout 1800 "${FFMPEG_REAL}" "${NET_FLAGS[@]}" "${copy_args[@]}" >> "${LOG_FILE}" 2>&1
      strategy1_status=$?
      set -e
    else
      log "Executing remux (strategy 1): timeout 1800 ${FFMPEG_REAL} ... ${copy_args[-1]}"
      set +e
      timeout 1800 "${FFMPEG_REAL}" "${copy_args[@]}" >> "${LOG_FILE}" 2>&1
      strategy1_status=$?
      set -e
    fi

    if [[ $strategy1_status -eq 0 ]]; then
      REMUX_END_TIME=$(date +%s)
      REMUX_DURATION=$((REMUX_END_TIME - REMUX_START_TIME))
      log "Remux strategy 1 (copy) succeeded in ${REMUX_DURATION}s"
      exit 0
    fi

    status=$strategy1_status
    log "Remux copy path failed (status=${status}), trying to preserve audio codec"

    # Fallback 1: Try to preserve original audio codec (AC3/E-AC3) with video copy
    preserve_args=()
    i=0
    while [[ $i -lt ${#base_args[@]} ]]; do
      token="${base_args[$i]}"
      next="${base_args[$((i+1))]:-}"
      if [[ "$token" == "-c" && "$next" == "copy" ]]; then
        preserve_args+=("-c:v" "copy" "-c:a" "copy")
        i=$((i+2))
        continue
      fi
      preserve_args+=("$token")
      i=$((i+1))
    done

    preserve_args+=(
      -fflags +discardcorrupt
      -err_detect ignore_err
      -copyts
      -avoid_negative_ts make_zero
      -max_muxing_queue_size 4096
      "$dest"
    )

    if [[ "${SAW_NET_INPUT}" == "1" ]]; then
      log "Executing remux (strategy 2): timeout 1800 ${FFMPEG_REAL} ${NET_FLAGS[*]} ... ${preserve_args[-1]}"
      set +e
      timeout 1800 "${FFMPEG_REAL}" "${NET_FLAGS[@]}" "${preserve_args[@]}" >> "${LOG_FILE}" 2>&1
      strategy2_status=$?
      set -e
    else
      log "Executing remux (strategy 2): timeout 1800 ${FFMPEG_REAL} ... ${preserve_args[-1]}"
      set +e
      timeout 1800 "${FFMPEG_REAL}" "${preserve_args[@]}" >> "${LOG_FILE}" 2>&1
      strategy2_status=$?
      set -e
    fi

    if [[ $strategy2_status -eq 0 ]]; then
      REMUX_END_TIME=$(date +%s)
      REMUX_DURATION=$((REMUX_END_TIME - REMUX_START_TIME))
      log "Remux strategy 2 (preserve audio) succeeded in ${REMUX_DURATION}s"
      exit 0
    fi

    status=$strategy2_status
    log "Audio codec preservation failed (status=${status}), transcoding to AAC with channel layout preservation"

    # Fallback 2: Transcode audio to AAC while preserving channel layout
    transcode_args=()
    i=0
    while [[ $i -lt ${#base_args[@]} ]]; do
      token="${base_args[$i]}"
      next="${base_args[$((i+1))]:-}"
      if [[ "$token" == "-c" && "$next" == "copy" ]]; then
        transcode_args+=("-c:v" "copy")
        i=$((i+2))
        continue
      fi
      transcode_args+=("$token")
      i=$((i+1))
    done

    # Audio bitrate when the remux has to re-encode the audio (CATCHUP_AUDIO_BITRATE, name kept from the original)
    AUDIO_BITRATE="${CATCHUP_AUDIO_BITRATE:-384k}"
    transcode_args+=(
      -fflags +discardcorrupt
      -err_detect ignore_err
      -copyts
      -avoid_negative_ts make_zero
      -max_muxing_queue_size 4096
      -af "aresample=async=1:first_pts=0"
      -c:a aac
      -b:a "${AUDIO_BITRATE}"
      "$dest"
    )

    if [[ "${SAW_NET_INPUT}" == "1" ]]; then
      log "Executing remux (strategy 3): timeout 1800 ${FFMPEG_REAL} ${NET_FLAGS[*]} ... ${transcode_args[-1]}"
    else
      log "Executing remux (strategy 3): timeout 1800 ${FFMPEG_REAL} ... ${transcode_args[-1]}"
    fi

    set +e
    if [[ "${SAW_NET_INPUT}" == "1" ]]; then
      timeout 1800 "${FFMPEG_REAL}" "${NET_FLAGS[@]}" "${transcode_args[@]}" >> "${LOG_FILE}" 2>&1
    else
      timeout 1800 "${FFMPEG_REAL}" "${transcode_args[@]}" >> "${LOG_FILE}" 2>&1
    fi
    remux_exit_code=$?
    set -e
    REMUX_END_TIME=$(date +%s)
    REMUX_DURATION=$((REMUX_END_TIME - REMUX_START_TIME))
    if [[ $remux_exit_code -eq 0 ]]; then
      log "Remux strategy 3 (transcode audio) succeeded in ${REMUX_DURATION}s"
    else
      log "Remux strategy 3 (transcode audio) failed with code=$remux_exit_code after ${REMUX_DURATION}s"
    fi
    exit $remux_exit_code
  fi

  # Only add network flags if there is at least one network input
  END_TIME=$(date +%s%N)
  DURATION_MS=$(( (END_TIME - START_TIME) / 1000000 ))
  log "Wrapper initialization took ${DURATION_MS}ms before launching ffmpeg"

  # [mackid1993/snappier-server] A recording of a live channel keeps trying when its channel drops
  if [[ "${LIVE_RECONNECT_DELAY_MAX}" != "0" ]] && is_live_recording "${ARGS[@]}"; then
    extend_live_reconnect
  fi

  # [mackid1993/snappier-server] FFmpeg replaces this wrapper (exec) and keeps its process id, so
  # when Snappier stops the process it started (a recording moving on to its next part, a
  # download cancelled), the signal reaches FFmpeg itself. Run as a child, FFmpeg outlived the
  # stopped wrapper, reconnected and kept recording into the old part, holding a provider
  # connection, once per part.
  if [[ "${SAW_NET_INPUT}" == "1" ]]; then
    log "Executing: ${FFMPEG_REAL} ${NET_FLAGS[*]} ${LIVE_FLAGS[*]} ${ARGS[*]}"
    if [[ ${#LIVE_FLAGS[@]} -gt 0 ]] && SHOW_END="$(recording_end_epoch "${ARGS[-1]}")"; then
      log "Live recording: it is kept going until Snappier ends it (show ends $(date -d "@${SHOW_END}" +%H:%M:%S))"
      run_live_until_show_ends "${SHOW_END}"
      exit $?
    fi
    exec "${FFMPEG_REAL}" "${NET_FLAGS[@]}" "${LIVE_FLAGS[@]}" "${ARGS[@]}"
  else
    # Pure file/local remux path: no extra flags at all
    log "Executing: ${FFMPEG_REAL} ${ARGS[*]}"
    exec "${FFMPEG_REAL}" "${ARGS[@]}"
  fi
}

if [[ "${BASH_SOURCE[0]}" != "${0}" ]]; then
  return 0 2>/dev/null || exit 0
fi

main "$@"
