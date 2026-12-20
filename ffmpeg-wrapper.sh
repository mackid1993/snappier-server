#!/usr/bin/env bash
set -euo pipefail

# -------- Config (env tunables) --------

# [mackid1993] The server's own network and reconnect options are passed to FFmpeg as they are. Since
# 2.0.7 the server records through its own local relay and handles a source that drops itself, so the
# wrapper adds nothing to them.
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
  HAS_TS_INPUT=0
  HAS_MKV_OUTPUT=0
  PREV_ARG=""

  for a in "$@"; do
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
    log "Executing remux (strategy 1): timeout 1800 ${FFMPEG_REAL} ... ${copy_args[-1]}"
    set +e
    timeout 1800 "${FFMPEG_REAL}" "${copy_args[@]}" >> "${LOG_FILE}" 2>&1
    strategy1_status=$?
    set -e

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

    log "Executing remux (strategy 2): timeout 1800 ${FFMPEG_REAL} ... ${preserve_args[-1]}"
    set +e
    timeout 1800 "${FFMPEG_REAL}" "${preserve_args[@]}" >> "${LOG_FILE}" 2>&1
    strategy2_status=$?
    set -e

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

    log "Executing remux (strategy 3): timeout 1800 ${FFMPEG_REAL} ... ${transcode_args[-1]}"

    set +e
    timeout 1800 "${FFMPEG_REAL}" "${transcode_args[@]}" >> "${LOG_FILE}" 2>&1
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

  END_TIME=$(date +%s%N)
  DURATION_MS=$(( (END_TIME - START_TIME) / 1000000 ))
  log "Wrapper initialization took ${DURATION_MS}ms before launching ffmpeg"

  # [mackid1993/snappier-server] FFmpeg replaces this wrapper (exec) and keeps its process id, so a
  # stop signal from the server reaches FFmpeg itself and nothing is left running.
  log "Executing: ${FFMPEG_REAL} ${ARGS[*]}"
  exec "${FFMPEG_REAL}" "${ARGS[@]}"
}

if [[ "${BASH_SOURCE[0]}" != "${0}" ]]; then
  return 0 2>/dev/null || exit 0
fi

main "$@"
