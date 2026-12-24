#!/bin/bash
# [mackid1993/snappier-server] EXPERIMENTAL RECORDING STITCHER. NOT PART OF SNAPPIER SERVER.
#
# This Docker-image helper is not part of Snappier Server and is not supported by Snappy Code,
# the development team behind Snappier IPTV and Snappier Server. Do not contact them for stitcher support.
# It is OFF by default; STITCH_RECORDINGS=true in .env opts in. After checking a merged recording,
# it DELETES the source pieces and associated files. Missing footage from a restart or connection loss
# leaves gaps or jumps. Checks cannot guarantee a usable result: recordings may be corrupted or lost.
# WARNING: THIS CAN CORRUPT FILES OR DESTROY RECORDINGS, EVEN WHEN CHECKS PASS. Verification does
# not guarantee a valid or playable result. Keep independent backups before enabling it.
# No support or warranty is provided. Use entirely at your own risk.
#
# What it does: the server splits one recording into several files when a connection drops or the
# server restarts (<name>.mkv, <name>.part2.mkv, ...), and may add a "(catch-up)" copy of the whole
# window. This helper finds such sets, joins them into ONE file named <name>.mkv, checks the result,
# removes the pieces and runs Comskip on the new file.
#
# How it knows which files belong together: the file name carries the recording's own id, so the
# files of one recording are exactly those sharing everything before ".partN" / " (catch-up)".
# How it joins them: every part is a copy of the SAME provider stream, so a part that overlaps
# another one has identical video packets there. The packets (size + CRC32, read with ffprobe) of
# every part are compared to find where each part sits on one common timeline; overlap is used
# once, never duplicated; and where nothing overlaps (the server was down) the parts are joined end
# to end, without the missing time. The cutting and joining is done by FFmpeg with stream copy.
# Anything that does not fit is left exactly as it is.
#
# Nothing is deleted until the joined file has been checked: its video packets must equal the plan
# packet for packet, its streams and length must fit, its audio must carry on at the joins, and the
# joins and both ends must decode.
#
# Usage: stitch.sh [--dir RECORDINGS] [--config CONFIG.JSON] [--work FOLDER] [--only TEXT]
#                  [--once] [--dry-run]
# Plain bash, awk, jq and FFmpeg; nothing else is needed.

set -u
export LC_ALL=C

REC=/root/SnappierServer/Recordings
CONFIG=/root/SnappierServer/config.json
WORK=""; ONLY=""; ONCE=0; DRY=0
while (( $# )); do
  case "$1" in
    --dir) REC="$2"; shift 2 ;;
    --config) CONFIG="$2"; shift 2 ;;
    --work) WORK="$2"; shift 2 ;;
    --only) ONLY="$2"; shift 2 ;;
    --once) ONCE=1; shift ;;
    --dry-run) DRY=1; shift ;;
    *) echo "usage: stitch.sh [--dir D] [--config C] [--work W] [--only TEXT] [--once] [--dry-run]" >&2; exit 2 ;;
  esac
done

FFMPEG="${STITCH_FFMPEG:-/usr/bin/ffmpeg.real}"
FFPROBE="${STITCH_FFPROBE:-/usr/bin/ffprobe}"
REMUX="${STITCH_REMUX:-/usr/local/bin/ffmpeg}"
COMSKIP="${COMSKIP_PATH:-/usr/local/bin/comskip}"
COMSKIP_INI_FILE="${COMSKIP_INI:-/usr/local/etc/comskip.ini}"
SIG=12            # consecutive keyframes/packets that must agree to say "same place in the stream"
HEAD_SKIP=6       # a file's first packets may be cut short by the connection start
TAIL_SKIP=4       # ... and its last ones by the connection end
MIN_QUIET="${STITCH_MIN_QUIET:-900}"     # seconds since any piece was written
INTERVAL="${STITCH_INTERVAL:-1800}"      # seconds between scans in loop mode
FIRST_DELAY="${STITCH_FIRST_DELAY:-120}"
GAP_QUIET="${STITCH_GAP_QUIET:-21600}"   # ... and before joining across a gap: the server may still fetch a complete catch-up copy
whole_seconds(){ # name value default -> value, or the default when it is not a whole number
  if [[ "$2" =~ ^[0-9]{1,9}$ ]]; then echo $((10#$2)); else
    echo "[stitch] $1 must be a whole number of seconds, not '$2'; using $3" >&2; echo "$3"; fi
}
MIN_QUIET="$(whole_seconds STITCH_MIN_QUIET "$MIN_QUIET" 900)"
INTERVAL="$(whole_seconds STITCH_INTERVAL "$INTERVAL" 1800)"; (( INTERVAL > 0 )) || INTERVAL=1
FIRST_DELAY="$(whole_seconds STITCH_FIRST_DELAY "$FIRST_DELAY" 120)"
GAP_QUIET="$(whole_seconds STITCH_GAP_QUIET "$GAP_QUIET" 21600)"
CATCHUP_N=1000000
NICE=(nice -n 10 ionice -c 3)
renice -n 10 -p $$ >/dev/null 2>&1; ionice -c 3 -p $$ >/dev/null 2>&1    # copying and comparing too
REC="$(cd -- "$REC" && pwd -P)" || { echo "[stitch] no folder $REC" >&2; exit 1; }
[[ "$REC" != "/" ]] || { echo "[stitch] refusing to use the filesystem root as the recordings folder" >&2; exit 1; }
[[ -n "$WORK" ]] || WORK="$REC/.stitch"
if ! mkdir -p -- "$WORK"; then echo "[stitch] cannot create work folder $WORK" >&2; exit 1; fi
if ! WORK="$(cd -- "$WORK" 2>/dev/null && pwd -P)"; then echo "[stitch] cannot open work folder" >&2; exit 1; fi
[[ -n "$WORK" && "$WORK" != "/" ]] || { echo "[stitch] refusing to use the filesystem root as the work folder" >&2; exit 1; }
[[ -d "$WORK" && -w "$WORK" ]] || { echo "[stitch] work folder is not writable" >&2; exit 1; }

log(){ printf '[stitch] %s %s\n' "$(date -u +%FT%TZ)" "$*"; }
SKIPMSG=""; BUSY=0; RETRY=86400      # busy: look again at the next scan; otherwise after RETRY seconds
die(){ SKIPMSG="$*"; return 1; }

# ---------------------------------------------------------------------------------------------
# Probing. A packet file has one line per video packet: index dts pts keyframe size crc and
# the dts ffprobe gave (the first dts is taken from the pts when it is missing).
# ---------------------------------------------------------------------------------------------
PROBE_ERROR=""
probe_packets(){ # file out -> out (packets), out.tok ("size:crc key"), out.kf ("index size:crc dts pts next-size:crc")
  local rc count token_count
  PROBE_ERROR=""
  "${NICE[@]}" "$FFPROBE" -v error -select_streams v:0 -show_entries packet=pts_time,dts_time,size,flags,data_hash \
      -show_data_hash crc32 -of compact=p=0 "$1" </dev/null 2>/dev/null | awk -F'|' '
    { pts = "N/A"; dts = "N/A"; size = ""; fl = ""; h = ""
      for (i = 1; i <= NF; i++) {
        k = $i; sub(/=.*/, "", k); v = substr($i, length(k) + 2)
        if (k == "pts_time") pts = v; else if (k == "dts_time") dts = v; else if (k == "size") size = v
        else if (k == "flags") fl = v; else if (k == "data_hash") h = v }
      if (size == "" || h == "") next
      sub(/^CRC32:/, "", h)
      real = dts
      if (pts == "N/A") pts = (dts == "N/A") ? last : dts
      if (dts == "N/A") dts = pts
      last = pts
      print n++, dts, pts, (fl ~ /K/) ? 1 : 0, size, h, real }' > "$2"
  rc=${PIPESTATUS[0]}
  if [[ $rc -ne 0 || ! -s "$2" ]]; then PROBE_ERROR="ffprobe packet listing cannot be read"; return 1; fi
  if ! count="$("${NICE[@]}" "$FFPROBE" -v error -select_streams v:0 -count_packets -show_entries stream=nb_read_packets -of csv=p=0 "$1" </dev/null 2>/dev/null)"; then
    PROBE_ERROR="ffprobe video packet count cannot be read"; return 1
  fi
  count="${count%,}"      # ffprobe adds one for MPEG-2
  token_count="$(awk 'END { print NR + 0 }' "$2")"
  if [[ ! "$count" =~ ^[0-9]+$ ]] || (( token_count != count )); then
    PROBE_ERROR="packet list is incomplete (expected ${count:-unknown}, got $token_count)"; return 1
  fi
  awk '{print $5 ":" $6, $4}' "$2" > "$2.tok"
  awk '{ if (k != "") print k, $5 ":" $6; k = "" } $4 == 1 { k = $1 " " $5 ":" $6 " " $2 " " $3 } END { if (k != "") print k, "-" }' "$2" > "$2.kf"
}

probe_audio_packets(){ # file out -> "size:crc time" per selected audio packet
  local rc count token_count
  PROBE_ERROR=""
  "${NICE[@]}" "$FFPROBE" -v error -select_streams a:0 -show_entries packet=pts_time,size,data_hash -show_data_hash crc32 -of compact=p=0 "$1" </dev/null 2>/dev/null | awk -F'|' '
    { size=""; h=""; t="N/A"; for (i=1;i<=NF;i++) { k=$i; sub(/=.*/,"",k); v=substr($i,length(k)+2); if(k=="pts_time") t=v; else if(k=="size") size=v; else if(k=="data_hash") h=v }
      if (size != "" && h != "") { sub(/^CRC32:/,"",h); print size ":" h, t } }' > "$2"
  rc=${PIPESTATUS[0]}
  if [[ $rc -ne 0 || ! -s "$2" ]]; then PROBE_ERROR="ffprobe audio packet listing cannot be read"; return 1; fi
  if ! count="$("${NICE[@]}" "$FFPROBE" -v error -select_streams a:0 -count_packets -show_entries stream=nb_read_packets -of csv=p=0 "$1" </dev/null 2>/dev/null)"; then
    PROBE_ERROR="ffprobe audio packet count cannot be read"; return 1
  fi
  count="${count%,}"      # ffprobe adds one for MPEG-2
  token_count="$(awk 'END { print NR + 0 }' "$2")"
  if [[ ! "$count" =~ ^[0-9]+$ ]] || (( token_count != count )); then
    PROBE_ERROR="audio packet list is incomplete (expected ${count:-unknown}, got $token_count)"; return 1
  fi
}

probe_packet_count(){ # file -> number of video packets from the first keyframe on, or failure
  # A .ts that was cut mid-stream starts with packets that nothing can decode; a conversion leaves those out.
  local total counts
  total="$("${NICE[@]}" "$FFPROBE" -v error -select_streams v:0 -count_packets -show_entries stream=nb_read_packets -of json "$1" </dev/null 2>/dev/null \
    | jq -er 'select((.streams | length) == 1) | .streams[0].nb_read_packets | tonumber' 2>/dev/null)" || return 1
  counts="$("${NICE[@]}" "$FFPROBE" -v error -select_streams v:0 -show_entries packet=flags -of compact=p=0 "$1" </dev/null 2>/dev/null \
    | awk '/^flags=/ { all++; if (/K/) on = 1; if (on) n++ } END { print all + 0, n + 0 }')"
  [[ "$total" =~ ^[0-9]+$ && "$counts" == "$total "* ]] || return 1
  printf '%s\n' "${counts#* }"
}

audio_payload_hash(){ # file codec is_ts -> SHA256 of audio packet payloads
  local file=$1 codec=$2 is_ts=$3 hash
  local -a bsf=()
  if (( is_ts )) && [[ "$codec" == aac ]]; then bsf=(-bsf:a aac_adtstoasc); fi
  if ! hash="$("${NICE[@]}" "$FFMPEG" -nostdin -v error -i "$file" -map 0:a:0 -c copy "${bsf[@]}" -f hash -hash SHA256 - </dev/null 2>/dev/null)"; then return 1; fi
  [[ "$hash" =~ ^SHA256=[[:xdigit:]]{64}$ ]] || return 1
  printf '%s\n' "$hash"
}

same_streams_at_end(){ # file.ts -> true if its last part has the streams its beginning has
  # When a provider switches to another source on the way, FFmpeg reads only up to there and reports no error.
  local head tail part
  part="$(stat -c %s -- "$1")" || return 1
  part=$((part / 4)); (( part <= 3000000 )) || part=3000000
  head="$("${NICE[@]}" "$FFPROBE" -v error -show_entries stream=id -of csv=p=0 "$1" </dev/null 2>/dev/null | sort -u)"
  tail="$(tail -c "$part" -- "$1" | "${NICE[@]}" "$FFPROBE" -v error -f mpegts -show_entries stream=id -of csv=p=0 - 2>/dev/null | sort -u)"
  [[ -n "$head" && "$head" == "$tail" ]]
}

probe_info(){ # file -> "videosig|audiosig|duration|start|stream_count|video_count|audio_count"
  "${NICE[@]}" "$FFPROBE" -v error -show_entries \
      stream=index,codec_type,codec_name,width,height,pix_fmt,sample_rate,channels:format=duration,start_time \
      -of json "$1" </dev/null 2>/dev/null | jq -r '
    (.streams // []) as $streams
    | ($streams | map(select(.codec_type == "video")) | first) as $v
    | ($streams | map(select(.codec_type == "audio")) | first) as $a
    | [ ($v | if . == null then "-" else "\(.codec_name),\(.width),\(.height),\(.pix_fmt)" end),
        ($a | if . == null then "-" else "\(.codec_name),\(.sample_rate),\(.channels)" end),
        (.format.duration // 0), (.format.start_time // 0),
        ($streams | length),
        ($streams | map(select(.codec_type == "video")) | length),
        ($streams | map(select(.codec_type == "audio")) | length) ] | join("|")'
}

free_bytes(){ # path -> available bytes, or failure
  local data kb
  data="$(df -Pk -- "$1" 2>/dev/null)" || return 1
  kb="$(awk 'NR == 2 { print $4; exit }' <<< "$data")"
  [[ "$kb" =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "$((kb * 1024))"
}

# ---------------------------------------------------------------------------------------------
# Placing the parts on one timeline
# ---------------------------------------------------------------------------------------------
# Joining may add the stream's parameter sets (under 256 bytes) to keyframes, so in a file this helper
# joined earlier every keyframe is larger than in the pieces by one fixed amount. Such keyframes still count
# as the same packet; everything else must be identical. (One odd keyframe is damage, not a match.) Without
# this, a piece left over from an interrupted clean-up would look like new footage and be joined on again.
agree(){ # tokfileX startX tokfileY startY -> number of packets that agree, from those starts (both keyframes)
  paste -d' ' <(tail -n +$(($2 + 1)) "$1") <(tail -n +$(($4 + 1)) "$3") \
    | awk 'NF < 4 { exit }
           $2 == 1 && $4 == 1 { split($1, a, ":"); split($3, b, ":"); d = a[1] - b[1]
                                if (!k++) grow = d
                                if (d != grow || d >= 256 || d <= -256 || (d == 0 && $1 != $3)) exit
                                n++; next }
           $1 != $3 { exit } { n++ } END { print (grow != 0 && k < 3) ? 0 : n + 0 }'
}

agree_before(){ # tokfileX ox tokfileY sy -> true if the packets before that match agree too
  local len=$(( $4 - HEAD_SKIP )); (( $2 - HEAD_SKIP < len )) && len=$(( $2 - HEAD_SKIP ))
  (( len > 0 )) || return 0
  paste -d' ' <(tail -n +$(($2 - len + 1)) "$1" | head -n $((len + 1))) <(tail -n +$(($4 - len + 1)) "$3" | head -n $((len + 1))) \
    | awk '$2 == 1 && $4 == 1 { split($1, a, ":"); split($3, b, ":"); d = a[1] - b[1]
                                if (!k++) grow = d
                                if (d != grow || (d == 0 && $1 != $3)) { bad = 1; exit }
                                next }
           $1 != $3 { bad = 1; exit } END { exit bad }'
}

try_dir(){ # X Y -> "o-s" if Y starts inside X (offset of Y's start in X's packets), else nothing
  local x=$1 y=$2 sy tok nx ox n
  while read -r sy tok _ _ nx; do
    # Identical content can be on air twice, so every place that matches is tried (20 at most).
    while read -r ox; do
      n="$(agree "$W/$x.pk.tok" "$ox" "$W/$y.pk.tok" "$sy")"
      if (( n >= SIG && ( ox + n >= NPK[x] - TAIL_SKIP || sy + n >= NPK[y] - TAIL_SKIP ) )) &&
         agree_before "$W/$x.pk.tok" "$ox" "$W/$y.pk.tok" "$sy"; then
        echo $((ox - sy)); return 0
      fi
    done < <(awk -v t="$tok" -v x="$nx" '$2 == t || (x != "-" && $5 == x) { print $1; if (++c == 20) exit }' "$W/$x.pk.kf")
  done < <(head -3 "$W/$y.pk.kf")
  return 1
}

shared_packets(){ # COMPS -> "video audio": number of distinct packets that are in more than one group
  local c m
  for c in "${!COMPS[@]}"; do for m in ${COMPS[c]}; do
    awk -v c="$c" '$2 == 0 { split($1, t, ":"); if (t[1] >= 100) print c, "v" $1 }' "$W/$m.pk.tok"
    [[ -e "$W/$m.audio.tok" ]] && awk -v c="$c" '{ print c, "a" $1 }' "$W/$m.audio.tok"
  done; done | awk '{ if (!($2 in own)) own[$2] = $1; else if (own[$2] != $1 && !($2 in seen)) { seen[$2] = 1; n[substr($2, 1, 1)]++ } }
                    END { print n["v"] + 0, n["a"] + 0 }'
}

repeated_packets(){ # ids... -> "video audio": distinct packets the joined file has more often than any single piece does
  local i
  { awk '$2 == 0 { split($1, t, ":"); if (t[1] >= 100) print "o", "v" $1 }' "$W/out.pk.tok"
    [[ -e "$W/expect.audio.tok" ]] && awk '{ print "o", "a" $1 }' "$W/expect.audio.tok"
    for i in "$@"; do
      awk -v i="$i" '$2 == 0 { split($1, t, ":"); if (t[1] >= 100) print i, "v" $1 }' "$W/$i.pk.tok"
      [[ -e "$W/$i.audio.tok" ]] && awk -v i="$i" '{ print i, "a" $1 }' "$W/$i.audio.tok"
    done
  } | awk '$1 == "o" { out[$2]++; next }
           { if ($1 != cur) { cur = $1; split("", c) } if (++c[$2] > most[$2]) most[$2] = c[$2] }
           END { for (k in out) if (out[k] > most[k]) n[substr(k, 1, 1)]++; print n["v"] + 0, n["a"] + 0 }'
}

missing_reason(){ # ids... -> message if a piece holds something the joined file does not
  # Every packet from a piece's first keyframe on must be in the joined file, keyframes too: one that is not
  # means that one of the two is damaged, and which one cannot be told. Only the first and last few packets may
  # differ, because a connection cuts them short; a keyframe there only if the joined file has the longer one.
  local i first last n
  for i in "$@"; do
    n="$(awk -v HEAD="$HEAD_SKIP" -v TAIL="$TAIL_SKIP" '
      function size(x,   a) { split(x, a, ":"); return a[1] }
      FNR == NR { have[$1] = 1; h++; if (pk != "" && !($1 in key)) key[$1] = pk; pk = ($2 == 1) ? $1 : ""; next }
      { t[++n] = $1; k[n] = $2 }
      END {
        if (!h || !n) exit
        for (f = 1; f <= n && k[f] != 1; f++) ;
        for (i = f; i <= n; i++) {
          if (t[i] in have) { if (k[i] == 1) same++; continue }
          edge = (i - f < HEAD || i > n - TAIL)
          if (k[i] != 1) { if (!edge) miss++; continue }
          d = (i < n && (t[i + 1] in key)) ? size(key[t[i + 1]]) - size(t[i]) : 0
          if (edge && (d > 0 || i == n)) continue
          if (d != 0 && d > -256 && d < 256 && (!grown || d == by)) { by = d; grown++; continue }   # joined earlier
          miss++
        }
        if (grown && (same || grown < 3)) miss += grown
        print miss + 0 }' "$W/expect.tok" "$W/$i.pk.tok")"
    if [[ ! "$n" =~ ^[0-9]+$ ]] || (( n > 0 )); then
      echo "$(label "$i") holds ${n:-unknown} video packets that are not in the joined file"; return 0
    fi
    [[ "${SIGSTR#*|}" != "-" ]] || continue
    # Sound outside the piece's own usable video (before its first keyframe) cannot be kept and is not counted.
    first="$(awk '{ print $3; exit }' "$W/$i.pk.kf")"; last="$(awk 'END { print $2 }' "$W/$i.pk")"
    [[ -n "$first" && -n "$last" && -s "$W/$i.audio.tok" ]] || { echo "$(label "$i"): its sound cannot be compared"; return 0; }
    n="$(awk -v f="$first" -v l="$last" 'FNR == NR { have[$1] = 1; h++; next } $2 != "N/A" && ($2 < f + 0.5 || $2 > l - 0.5) { next } !($1 in have) { n++ } END { if (h) print n + 0 }' \
      "$W/expect.audio.tok" "$W/$i.audio.tok")"
    if [[ ! "$n" =~ ^[0-9]+$ ]] || (( n > 12 )); then
      echo "$(label "$i") holds ${n:-unknown} audio packets that are not in the joined file"; return 0
    fi
  done
  return 1
}

meta_file(){ # stem -> the metadata file of exactly that piece (<name>.* would also match <name>.part2.*)
  local e
  for e in ts mkv; do
    [[ -f "$REC/metaData/$1.$e.meta.json" && ! -L "$REC/metaData/$1.$e.meta.json" ]] && { printf '%s\n' "$REC/metaData/$1.$e.meta.json"; return 0; }
  done
  return 1
}

piece_start(){ # id -> when the server started writing that piece, in seconds since 1970
  local f
  f="$(meta_file "${MSTEM[$1]}")" || return 1
  jq -er '.recorded_from | sub("[.][0-9]+Z$"; "Z") | fromdateiso8601' "$f" 2>/dev/null
}

gap_reason(){ # "ids before" "ids after" -> message unless the second group was recorded after the first
  # No packet in common also happens when the provider sends the same programme encoded another way.
  local m t end=0 start=""
  for m in $1; do
    t="$(piece_start "$m")" || { echo "$(label "$m") has no recorded start time, so a gap cannot be told from another copy of the stream"; return 0; }
    t="$(awk -v t="$t" -v d="${DUR[m]}" 'BEGIN { printf "%.0f", t + d }')"; (( t > end )) && end=$t
  done
  for m in $2; do
    t="$(piece_start "$m")" || { echo "$(label "$m") has no recorded start time, so a gap cannot be told from another copy of the stream"; return 0; }
    [[ -z "$start" ]] || (( t < start )) || continue; start=$t
  done
  (( end <= start + 30 )) || { echo "pieces recorded at the same time do not match (another copy of the stream?)"; return 0; }
  return 1
}

relate(){ # X Y -> offset of Y relative to X (negative: Y starts earlier), or nothing
  local o
  if o="$(try_dir "$1" "$2")"; then echo "$o"; return 0; fi
  if o="$(try_dir "$2" "$1")"; then echo $((-o)); return 0; fi
  return 1
}

# One recording's parts that overlap are one component. Sets COMPOF[i] and G0[i].
components(){ # ids...
  local todo=("$@") seed m p off grew c=0 i
  COMPS=()
  while (( ${#todo[@]} )); do
    seed=${todo[0]}; todo=("${todo[@]:1}")
    G0[seed]=0; COMPOF[seed]=$c
    local comp=("$seed")
    grew=1
    while (( grew )); do
      grew=0
      for m in "${todo[@]}"; do
        for p in "${comp[@]}"; do
          if off="$(relate "$p" "$m")"; then
            G0[m]=$(( G0[p] + off )); COMPOF[m]=$c; comp+=("$m"); grew=1
            local nt=(); for i in "${todo[@]}"; do [[ $i != "$m" ]] && nt+=("$i"); done; todo=("${nt[@]}")
            break
          fi
        done
        (( grew )) && break
      done
    done
    COMPS[c]="${comp[*]}"; c=$((c + 1))
  done
}

plan_component(){ # ids -> lines: "ERR text", "P id a b tight"
  awk -v W="$W" -v ids="$1" -v HEAD="$HEAD_SKIP" -v TAIL="$TAIL_SKIP" -v memf="$W/members.tab" '
  function firstkey(m, lo,   j) { for (j = 1; j <= nk[m]; j++) if (kf[m, j] >= lo) return kf[m, j]; return -1 }
  function show(s) { gsub(/_/, " ", s); return s }
  BEGIN {
    while ((getline l < memf) > 0) { split(l, f, "\t"); g0[f[1]] = f[2]; n[f[1]] = f[3]; lab[f[1]] = f[4] }
    cnt = split(ids, idl, " ")
    for (q = 1; q <= cnt; q++) {
      id = idl[q]; nk[id] = 0; file = W "/" id ".pk.kf"
      while ((getline l < file) > 0) { split(l, f, " "); kf[id, ++nk[id]] = f[1] }
      close(file)
    }
    cur = idl[1]
    for (q = 2; q <= cnt; q++) { id = idl[q]; if (g0[id] < g0[cur] || (g0[id] == g0[cur] && n[id] > n[cur])) cur = id }
    a = firstkey(cur, 0)
    if (a < 0) { print "ERR " show(lab[cur]) " has no keyframe"; exit }
    np = 0; pid[np] = cur; pa[np] = a; pb[np] = -1; pt[np] = 0; np++
    start_g = g0[cur] + a
    while (1) {
      end_g = g0[cur] + n[cur]; nc = 0
      for (q = 1; q <= cnt; q++) { m = idl[q]; if (m != cur && g0[m] + n[m] > end_g && g0[m] < end_g - TAIL) c[++nc] = m }
      for (i = 1; i <= nc; i++) for (j = i + 1; j <= nc; j++)
        if (g0[c[j]] + n[c[j]] > g0[c[i]] + n[c[i]]) { t = c[i]; c[i] = c[j]; c[j] = t }
      nxt = ""
      for (i = 1; i <= nc && nxt == ""; i++) {
        m = c[i]; lo = start_g + 1 - g0[m]; if (lo < HEAD) lo = HEAD
        k = firstkey(m, lo)
        if (k >= 0 && g0[m] + k < end_g - TAIL) { nxt = m; kk = k; tight = 1 }
      }
      if (nxt == "" && nc > 0) {
        for (i = 1; i <= nc && nxt == ""; i++) {
          m = c[i]; lo = end_g - TAIL - g0[m]; if (lo < HEAD) lo = HEAD
          k = firstkey(m, lo)
          if (k >= 0 && g0[m] + k <= end_g) { nxt = m; kk = k; tight = 0 }
        }
        # Continuing at a later keyframe would throw away frames that exist in the pieces.
        if (nxt == "") { print "ERR " show(lab[cur]) " and " show(lab[c[1]]) " overlap too briefly to be joined without losing frames"; exit }
      }
      if (nxt == "") break
      pb[np - 1] = (g0[nxt] + kk < end_g) ? g0[nxt] + kk - g0[cur] : -1
      pid[np] = nxt; pa[np] = kk; pb[np] = -1; pt[np] = tight; np++
      cur = nxt; start_g = g0[nxt] + kk
    }
    for (i = 0; i < np; i++) print "P", pid[i], pa[i], pb[i], pt[i]
  }'
}

# ---------------------------------------------------------------------------------------------
# Building and checking
# ---------------------------------------------------------------------------------------------
dts_at(){ # id index -> dts of that packet (the last one if the index is past the end)
  awk -v i="$2" '$1 == i { print $2; found = 1; exit } { last = $2 } END { if (!found) print last }' "$W/$1.pk"
}

build(){ # out hasaudio, pieces in arrays PID PA PB
  local out=$1 hasaudio=$2 i tmp ss to cut=() maps=(-map 0:v:0)
  (( hasaudio )) && maps+=(-map 0:a:0)
  (( hasaudio )) && : > "$W/expect.audio.tok"
  for i in "${!PID[@]}"; do
    tmp="$out.piece$i.mkv"; cut+=("$tmp")
    local cmd=("${NICE[@]}" "$FFMPEG" -nostdin -v error -y -i "${USE[${PID[i]}]}")
    if (( PA[i] > 0 )); then   # drops the packets before the keyframe; none of them has its timestamp
      ss="$(awk -v d="$(dts_at "${PID[i]}" "${PA[i]}")" -v s="${START[${PID[i]}]}" 'BEGIN { printf "%.6f", d - s - 0.0005 }')"
      cmd+=(-ss "$ss")
    fi
    if (( PB[i] >= 0 )); then
      to="$(awk -v d="$(dts_at "${PID[i]}" "${PB[i]}")" -v s="${START[${PID[i]}]}" 'BEGIN { printf "%.6f", d - s }')"
      cmd+=(-to "$to")
    fi
    if ! err="$("${cmd[@]}" "${maps[@]}" -c copy "$tmp" 2>&1 </dev/null)"; then
      rm -f -- "${cut[@]}"; die "ffmpeg could not cut a piece: ${err: -300}"; return 1
    fi
    if (( hasaudio )); then
      if ! probe_audio_packets "$tmp" "$W/audio-piece$i.tok"; then
        rm -f -- "${cut[@]}" "$W/audio-piece$i.tok"; die "${PROBE_ERROR:-audio in a cut piece cannot be checked}"; return 1
      fi
      if ! cat "$W/audio-piece$i.tok" >> "$W/expect.audio.tok"; then
        rm -f -- "${cut[@]}" "$W/audio-piece$i.tok"; die "could not save the planned audio packets"; return 1
      fi
      rm -f -- "$W/audio-piece$i.tok"
    fi
  done
  { echo "ffconcat version 1.0"; for tmp in "${cut[@]}"; do printf "file '%s'\n" "${tmp//\'/\'\\\'\'}"; done; } > "$out.list"
  err="$("${NICE[@]}" "$FFMPEG" -nostdin -v error -y -f concat -safe 0 -i "$out.list" "${maps[@]}" -c copy -f matroska "$out" 2>&1 </dev/null)"
  local rc=$?
  rm -f -- "${cut[@]}" "$out.list"
  (( rc == 0 )) || { die "ffmpeg could not join the pieces: ${err: -300}"; return 1; }
}

play(){ # file start seconds -> "errors pictures": decodes that part as a player would; fails if FFmpeg gives up
  local pictures errors
  "${NICE[@]}" "$FFMPEG" -nostdin -nostats -threads 4 -loglevel repeat+error -ss "$2" -t "$3" -i "$1" -map 0:v:0 -map '0:a:0?' \
    -fps_mode passthrough -progress "$W/play.progress" -f null - </dev/null >/dev/null 2>"$W/play.errors" || return 1
  pictures="$(awk -F= '$1 == "frame" { n = $2 } $1 == "progress" && $2 == "end" { done = 1 } END { if (done) print n + 0 }' "$W/play.progress")"
  errors="$(awk '!/^\[null @/ { n++ } END { print n + 0 }' "$W/play.errors")"      # the null output complains about rounded times
  rm -f -- "$W/play.progress" "$W/play.errors"
  [[ "$pictures" =~ ^[0-9]+$ && "$errors" =~ ^[0-9]+$ ]] || return 1
  echo "$errors $pictures"
}

verify_playback(){ # out joinsfile -> plays the joins in full and samples of the rest
  # Every packet is known to be that of the pieces, so a new fault can only be at a join: 10 s on each side are
  # played (up to the next join). The rest is sampled every 5 minutes, which takes seconds instead of minutes.
  local out=$1 first errors pictures packets was x e b from to n total=0 empty=0 spots=0 at=() tight=()
  first="$(awk '{ print $2; exit }' "$W/out.pk")"
  while read -r x b; do at+=("$(awk -v a="$x" -v f="$first" 'BEGIN { printf "%.3f", a + f }')"); tight+=("$b"); done < "$2"
  for n in "${!at[@]}"; do      # join n is between plan pieces n and n+1
    from="$(awk -v t="${at[n]}" -v p="$( (( n > 0 )) && echo "${at[n-1]}" || echo "$first" )" 'BEGIN { printf "%.3f", (t - 10 > p) ? t - 10 : p }')"
    to="$(awk -v t="${at[n]}" -v x="${at[n+1]:-}" 'BEGIN { printf "%.3f", (x != "" && x < t + 10) ? x : t + 10 }')"
    packets="$(awk -v a="$from" -v b="$to" '$3 >= a && $3 < b { n++ } END { print n + 0 }' "$W/out.pk")"
    if ! x="$(play "$out" "$(minus "$from" "$CHECKED_START")" "$(minus "$to" "$from")")"; then
      die "the joined file cannot be played at join $((n + 1))"; return 1
    fi
    read -r errors pictures <<< "$x"; total=$((total + errors))
    # In some interlaced streams two packets make one picture. After a gap, pictures that refer to the missing
    # time cannot be shown until the next keyframe, and the decoder reports them: that is not a fault of the join.
    (( packets > 0 && pictures * 100 >= packets * (tight[n] ? 40 : 20) )) ||
      { die "only $pictures of $packets pictures come out at join $((n + 1))"; return 1; }
    (( tight[n] && errors > 10 )) || continue
    # The recording may have errors of its own there: play the same seconds of the two pieces.
    was=0; e="$(dts_at "${PID[n]}" "$(( PB[n] >= 0 ? PB[n] : NPK[PID[n]] - 1 ))")"; b="$(dts_at "${PID[n+1]}" "${PA[n+1]}")"
    e="$(minus "$e" "${START[${PID[n]}]}")"; b="$(minus "$b" "${START[${PID[n+1]}]}")"
    for x in "${PID[n]} $(minus "$e" 10)" "${PID[n+1]} $b"; do
      if ! e="$(play "${USE[${x% *}]}" "${x#* }" 10)"; then die "$(label "${x% *}") cannot be played near join $((n + 1))"; return 1; fi
      was=$((was + ${e% *}))
    done
    (( errors <= was + 10 )) || { die "join $((n + 1)) has $errors decoding errors, the same seconds of the pieces $was"; return 1; }
  done
  for x in $(awk -v d="$CHECKED_DUR" 'BEGIN { for (t = 0; t < d - 5; t += 300) print t }'); do
    if ! e="$(play "$out" "$x" 5)"; then die "the joined file cannot be played at $x s"; return 1; fi
    spots=$((spots + 1)); (( ${e#* } > 0 )) || empty=$((empty + 1))
  done
  (( empty * 2 <= spots )) || { die "no picture at $empty of $spots places in the joined file"; return 1; }
  PLAYED="${#at[@]} join(s) played with $total decoding error(s), $((spots - empty)) of $spots samples of the rest show pictures"
}

minus(){ awk -v a="$1" -v b="$2" 'BEGIN { d = a - b; printf "%.3f", (d > 0) ? d : 0 }'; }

verify(){ # out expecttok(file) hasaudio joinsfile -> sets CHECKED_N CHECKED_DUR; fails with a message
  local out=$1 exp=$2 hasaudio=$3 joins=$4 info vsig asig dur st span bad t
  probe_packets "$out" "$W/out.pk" || { die "${PROBE_ERROR:-the joined file cannot be read}"; return 1; }
  # Every video packet must equal the plan. The joining step may add the stream's parameter sets
  # (under 256 bytes) to a keyframe, so a keyframe may be that much larger; nothing else may differ.
  bad="$(awk '
    FNR == NR { t[FNR] = $1; k[FNR] = $2; n = FNR; next }
    { if (t[FNR] != $1) { split(t[FNR], e, ":"); split($1, g, ":"); grow = g[1] - e[1]
        if (!(k[FNR] == 1 && $2 == 1 && grow > 0 && grow < 256)) { print "at video packet " FNR - 1; done = 1; exit } } }
    END { if (!done) print (n > 0 && FNR == n && NR == 2 * n) ? "same" : "in length" }' "$exp" "$W/out.pk.tok")"
  [[ "$bad" == same ]] || { die "the joined file differs from the plan ${bad:-(it could not be compared)}"; return 1; }
  info="$(probe_info "$out")"; IFS='|' read -r vsig asig dur st stream_total video_count audio_count <<< "$info"
  [[ "$stream_total" =~ ^[0-9]+$ && "$video_count" =~ ^[0-9]+$ && "$audio_count" =~ ^[0-9]+$ ]] || { die "the joined file's stream layout cannot be read"; return 1; }
  if (( video_count != 1 || audio_count != hasaudio || stream_total != video_count + audio_count )); then
    die "the joined file contains an unsupported or missing stream"; return 1
  fi
  [[ "$vsig|$asig" == "$SIGSTR" ]] || { die "the joined file's streams differ from the parts'"; return 1; }
  if (( hasaudio )); then
    if ! probe_audio_packets "$out" "$W/out.audio.tok"; then die "${PROBE_ERROR:-audio packet validation failed}"; return 1; fi
    if [[ "$(awk 'FNR == NR { t[FNR] = $1; n = FNR; next } t[FNR] != $1 { bad = 1; exit } END { if (!bad && n > 0 && NR == 2 * n) print "same" }' "$W/expect.audio.tok" "$W/out.audio.tok")" != same ]]; then die "the joined file's audio packets differ from the cut plan"; return 1; fi
  fi
  span="$(awk 'NR == 1 { f = $2 } { l = $2 } END { printf "%.3f", l - f }' "$W/out.pk")"
  awk -v d="$dur" -v s="$span" 'BEGIN { exit !(s != "" && d - s <= 15 + 0.02 * s && s - d <= 3 + 0.02 * s) }' \
    || { die "the joined file's length ($dur s) does not match its video ($span s)"; return 1; }
  first="$(awk 'NR == 1 { print $2 }' "$W/out.pk")"; last="$(awk 'END { print $2 }' "$W/out.pk")"
  if [[ "$asig" != "-" ]]; then      # a piece that starts between keyframes has sound before its first picture
    "${NICE[@]}" "$FFPROBE" -v error -select_streams a:0 -show_entries packet=dts_time -of csv=p=0 "$out" </dev/null 2>/dev/null \
      | awk -F, '$1 ~ /^-?[0-9.]+$/ {print $1}' > "$W/out.audio"
    bad="$(awk -v f="$first" -v l="$last" -v jf="$joins" '
      BEGIN { while ((getline line < jf) > 0) { split(line, p, " "); nj++; jt[nj] = f + p[1]; tight[nj] = p[2] } }
      { a[NR] = $1 }
      END {
        if (NR == 0 || a[1] - f > 2 || f - a[1] > 15 || a[NR] - l > 2 || l - a[NR] > 2) { print "span"; exit }
        for (j = 1; j <= nj; j++) { if (!tight[j]) continue
          for (i = 2; i <= NR; i++) if (a[i] > jt[j] - 1.5 && a[i] < jt[j] + 1.5 && (a[i] - a[i-1] < 0 || a[i] - a[i-1] > 0.25)) { printf "join %.1f", jt[j] - f; exit } }
        print "fine" }' "$W/out.audio")"
    if [[ "$bad" != fine ]]; then
      [[ "$bad" == span ]] && { die "the audio of the joined file does not span its video"; return 1; }
      die "the audio has a hole or a repeat at the ${bad} s"; return 1
    fi
  fi
  # Joining can keep every packet and still put them at the wrong times. Matroska stores no decode times, so
  # ffprobe works them out from rounded ones: two equal ones, and in some recordings small steps back, are
  # already in the pieces and harmless. The joined file may not have more or larger steps back than they do.
  local -a dts_streams=(v:0)
  [[ "$asig" == "-" ]] || dts_streams+=(a:0)
  local stream dtsfile label i
  for stream in "${dts_streams[@]}"; do
    label=video; [[ "$stream" == a:0 ]] && label=audio
    dtsfile="$W/out.${stream//:/_}.dts"
    if ! "${NICE[@]}" "$FFPROBE" -v error -select_streams "$stream" -show_entries packet=dts_time -of csv=p=0 "$out" </dev/null > "$dtsfile" 2>/dev/null; then
      die "the joined file's $label DTS cannot be read"; return 1
    fi
    bad="$({ for i in "${PID[@]}"; do
               if [[ $label == video ]]; then awk -v i="$i" '{ print "piece" i, $7 }' "$W/$i.pk"; else awk -v i="$i" '{ print "piece" i, $2 }' "$W/$i.audio.tok"; fi
             done; awk '{ print "out", $1 }' "$dtsfile"; } | awk '
      $1 != cur { cur = $1; have = 0; if (cur == "out") line = 0; else pieces++ }
      { line++ }
      $2 !~ /^-?[0-9]+([.][0-9]+)?,?$/ { if (cur == "out" && have) { print "packet " line " has missing or invalid DTS: " $2; done = 1; exit } next }
      { t = $2 + 0; back = have ? prev - t : 0; prev = t; have = 1; if (cur == "out") n++
        if (back > 0.0005) { if (cur == "out") { steps++; if (back > most) { most = back; where = line } } else { was++; if (back > wasmost) wasmost = back } } }
      END { if (done) exit
            if (!n || !pieces) print "no numeric DTS"
            else if (steps > was || most > wasmost + 0.002) printf "packet %d steps back %.3f s\n", where, most
            else print "fine" }')"
    [[ "$bad" == fine ]] || { die "the joined file's $label DTS goes wrong: ${bad:-it could not be compared}"; return 1; }
  done
  local -a spots=()
  mapfile -t spots < <(awk -v f="$first" -v l="$last" -v jf="$joins" 'BEGIN {
      print f; print (l - 12 > f) ? l - 12 : f
      while ((getline line < jf) > 0) { split(line, p, " "); x = f + p[1] - 4; print (x > f) ? x : f } }')
  (( ${#spots[@]} >= 2 + $(wc -l < "$joins") )) || { die "the places to decode could not be worked out"; return 1; }
  for t in "${spots[@]}"; do
    err="$("${NICE[@]}" "$FFMPEG" -nostdin -v error -ss "$t" -t 10 -i "$out" -f null - 2>&1 </dev/null)" \
      || { die "the joined file does not decode near $t s: ${err: -200}"; return 1; }
  done
  CHECKED_N="$(wc -l < "$W/out.pk.tok")"; CHECKED_DUR="$dur"; CHECKED_START="$st"
}

# ---------------------------------------------------------------------------------------------
# One recording
# ---------------------------------------------------------------------------------------------
sidecars(){ # stem withmeta -> paths
  local e f
  for e in .edl .txt .log .logo.txt; do [[ -e "$REC/$1$e" ]] && echo "$REC/$1$e"; done
  if (( $2 )) && [[ -d "$REC/metaData" ]]; then
    for f in "$REC/metaData/$1".*.meta.json; do [[ -e "$f" ]] && echo "$f"; done
  fi
}

META_TMP="" META_DEST="" META_SOURCE=""
stage_meta(){ # base ids... : stage earliest available metadata without touching its source
  local base=$1 f i best="" bestn=99999999 source="" suffix=""; shift
  for f in "$REC/metaData/$base".*.meta.json; do
    [[ -e "$f" || -L "$f" ]] || continue
    case "$f" in
      "$REC/metaData/$base".part[0-9]*.*.meta.json|"$REC/metaData/$base (catch-up)".*.meta.json) continue ;;
      *) return 0 ;;
    esac
  done
  [[ -d "$REC/metaData" ]] || return 0
  for i in "$@"; do
    f="$(meta_file "${MSTEM[i]}")" || continue
    if (( MN[i] < bestn )); then best=$i; bestn=${MN[i]}; source=$f; fi
  done
  [[ -n "$source" ]] || return 0
  suffix=${source#"$REC/metaData/${MSTEM[best]}"}
  META_SOURCE="$source"
  META_DEST="$REC/metaData/$base$suffix"
  [[ ! -e "$META_DEST" && ! -L "$META_DEST" ]] || { META_SOURCE=""; META_DEST=""; return 1; }
  META_TMP="$(mktemp -- "$REC/metaData/.stitch-meta.XXXXXX")" || { META_SOURCE=""; META_DEST=""; return 1; }
  if ! cp -p -- "$source" "$META_TMP" || ! cmp -s -- "$source" "$META_TMP"; then
    rm -f -- "$META_TMP"; META_TMP=""; META_SOURCE=""; META_DEST=""; return 1
  fi
}

clear_staged_meta(){
  [[ -n "$META_TMP" ]] && rm -f -- "$META_TMP"
  META_TMP=""; META_DEST=""; META_SOURCE=""
}

validate_staged_meta(){
  [[ -n "$META_TMP" ]] || return 0
  [[ -f "$META_SOURCE" && ! -L "$META_SOURCE" ]] || return 1
  cmp -s -- "$META_SOURCE" "$META_TMP"
}

install_staged_meta(){
  [[ -n "$META_TMP" ]] || return 0
  validate_staged_meta || return 1
  [[ ! -e "$META_DEST" && ! -L "$META_DEST" ]] || return 1
  mv -nT -- "$META_TMP" "$META_DEST" || return 1
  [[ ! -e "$META_TMP" ]]
}

STAGED_OUTPUT=""
stage_output(){ # candidate -> copy/compare in REC; caller revalidates sources before install
  local out=$1
  STAGED_OUTPUT=""
  STAGED_OUTPUT="$(mktemp -- "$REC/.stitch-commit.XXXXXX")" || return 1
  if ! cp -p -- "$out" "$STAGED_OUTPUT" || ! cmp -s -- "$out" "$STAGED_OUTPUT" || ! touch -- "$STAGED_OUTPUT" || ! sync -- "$STAGED_OUTPUT"; then
    rm -f -- "$STAGED_OUTPUT"; STAGED_OUTPUT=""; return 1
  fi
}

clear_staged_output(){
  [[ -n "$STAGED_OUTPUT" ]] && rm -f -- "$STAGED_OUTPUT"
  STAGED_OUTPUT=""
}

install_staged_output(){ # final replace -> same-directory rename of a verified candidate (replace 0: only if final does not exist)
  local final=$1 how=-fT
  (( $2 )) || how=-nT
  [[ -n "$STAGED_OUTPUT" ]] || return 1
  if ! mv "$how" -- "$STAGED_OUTPUT" "$final" || [[ -e "$STAGED_OUTPUT" ]]; then
    clear_staged_output
    return 1
  fi
  STAGED_OUTPUT=""
}

label(){ if (( MN[$1] == CATCHUP_N )); then echo "catch-up"; else echo "part ${MN[$1]}"; fi; }

active_remux_reason(){ # final .mkv path -> message if its server wrapper remux is still active
  local final=$1 dir name prefix f leaf pid mtime now
  dir="${final%/*}"; name="${final##*/}"; prefix=".$name.ffmpeg-wrapper-"; now="$(date +%s)"
  for f in "$dir"/.*.ffmpeg-wrapper-*.mkv "$dir"/.ffmpeg-wrapper/.*.ffmpeg-wrapper-*.mkv; do
    [[ -f "$f" ]] || continue
    leaf="${f##*/}"
    [[ "$leaf" == "$prefix"*.mkv ]] || continue
    pid="${leaf#"$prefix"}"; pid="${pid%.mkv}"
    [[ "$pid" =~ ^[0-9]+$ && "$pid" != "$$" && -e "/proc/$pid" ]] || continue
    mtime="$(stat -c %Y -- "$f" 2>/dev/null)" || mtime=0
    if [[ "$mtime" =~ ^[0-9]+$ ]] && (( mtime > now - 600 )); then
      echo "an FFmpeg remux of the output file is still running"; return 0
    fi
  done
  return 1
}

busy_reason(){ # base ids...
  local base=$1 uuid newest m p why; shift
  uuid="${base: -36}"; uuid="${uuid,,}"
  if [[ -n "${SCHED[$uuid]:-}" ]]; then echo "its recording is still scheduled or running"; return 0; fi
  if why="$(active_remux_reason "$REC/$base.mkv")"; then echo "$why"; return 0; fi
  newest=0; for m in "$@"; do (( MMTIME[m] > newest )) && newest=${MMTIME[m]}; done
  if (( $(date +%s) - newest < MIN_QUIET )); then echo "a piece was written $(( $(date +%s) - newest )) s ago"; return 0; fi
  for p in /proc/[0-9]*; do
    [[ ${p#/proc/} == "$$" || ${p#/proc/} == "$BASHPID" ]] && continue
    if grep -aqF -- "$base" "$p/cmdline" 2>/dev/null; then echo "a process (pid ${p#/proc/}) is working on it"; return 0; fi
  done
  return 1
}

file_stamp(){ stat -c '%d|%i|%s|%y|%z' -- "$1" 2>/dev/null; }

source_change_reason(){ # ids... : returns a message if any source disappeared or changed after its snapshot
  local i data dev inode size epoch mtime ctime current
  for i in "$@"; do
    if [[ ! -f "${MPATH[i]}" || -L "${MPATH[i]}" ]]; then
      echo "a source piece disappeared while it was being checked: ${MNAME[i]}"; return 0
    fi
    if ! data="$(stat -c '%d|%i|%s|%Y|%y|%z' -- "${MPATH[i]}")"; then
      echo "a source piece disappeared while it was being checked: ${MNAME[i]}"; return 0
    fi
    IFS='|' read -r dev inode size epoch mtime ctime <<< "$data"
    current="$dev|$inode|$size|$mtime|$ctime"
    if [[ "$current" != "${MSTAMP[i]}" ]]; then
      echo "a source piece changed while it was being checked: ${MNAME[i]}"; return 0
    fi
  done
  return 1
}

load_schedules(){
  local raw key
  SCHED=()
  if [[ ! -e "$REC/schedules.json" ]]; then
    [[ -L "$REC/schedules.json" ]] && return 1
    return 0
  fi
  if ! raw="$(jq -rs '
    def valid_uuid: test("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$");
    if length == 1 then .[0] else error("empty or damaged schedule file") end |
    if type == "array" then
      if all(.[]; (.key | (type == "string" and valid_uuid))) then .[].key else error("invalid schedule keys") end
    elif type == "object" then
      if all(keys[]; valid_uuid) then keys[] else error("invalid schedule keys") end
    else error("unsupported schedule format") end' "$REC/schedules.json" 2>/dev/null)"; then
    return 1
  fi
  while IFS= read -r key; do [[ -n "$key" ]] && SCHED["${key,,}"]=1; done <<< "$raw"
  return 0
}

stitch_group(){ # base, members in MNAME/MEXT/MN/MSTEM/MPATH/MSIZE/MMTIME
  local base=$1 ids=() i j m why tmp err info source_sig src_vs src_as src_dur src_start src_total src_vcount src_acount src_codec src_vpack normalized_vpack src_audio_hash normalized_audio_hash usable=() unread=() ok=() sigset="" best="" bestn=0 s n
  declare -a SIGOF=(); declare -A SIGN=()
  for i in "${!MNAME[@]}"; do ids+=("$i"); done
  if [[ ! "$base" =~ [0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$ ]]; then
    die "its name does not end in a recording id, so a running recording could not be told from a finished one"; return 1
  fi
  if why="$(busy_reason "$base" "${ids[@]}")"; then BUSY=1; die "$why"; return 1; fi
  # Every piece is looked at as a .mkv, the way the server converts them.
  local need=0 free
  for i in "${ids[@]}"; do [[ ${MEXT[i]} == ts ]] && need=$((need + MSIZE[i])); done
  if (( need )); then
    if ! free="$(free_bytes "$W")"; then BUSY=1; die "cannot determine free space for .ts conversion"; return 1; fi
    if (( free < need * 11 / 10 + 1073741824 )); then RETRY=10800; die "not enough free space to convert the .ts files"; return 1; fi
  fi
  declare -ga USE=() START=() NPK=() DUR=()
  for i in "${ids[@]}"; do
    USE[i]="${MPATH[i]}"; source_sig=""; src_audio_hash=""; normalized_audio_hash=""; src_codec=""; src_vpack=""; normalized_vpack=""
    if [[ ${MEXT[i]} == ts ]]; then
      info="$(probe_info "${MPATH[i]}")"
      IFS='|' read -r src_vs src_as src_dur src_start src_total src_vcount src_acount <<< "$info"
      if [[ ! "$src_total" =~ ^[0-9]+$ || ! "$src_vcount" =~ ^[0-9]+$ || ! "$src_acount" =~ ^[0-9]+$ ]] ||
         (( src_vcount != 1 || src_acount > 1 || src_total != src_vcount + src_acount )) || [[ "$src_vs" == "-" ]]; then
        log "  left alone: ${MNAME[i]} (its TS stream layout cannot be safely checked)"; unread+=("$i"); continue
      fi
      source_sig="$src_vs|$src_as"
      if ! same_streams_at_end "${MPATH[i]}"; then
        log "  left alone: ${MNAME[i]} (its streams change on the way, so it cannot be read to its end)"; unread+=("$i"); continue
      fi
      if ! src_vpack="$(probe_packet_count "${MPATH[i]}")"; then
        log "  left alone: ${MNAME[i]} (its TS video packet count cannot be verified)"; unread+=("$i"); continue
      fi
      if [[ "$src_as" != "-" ]]; then
        src_codec="${src_as%%,*}"
        if ! src_audio_hash="$(audio_payload_hash "${MPATH[i]}" "$src_codec" 1)"; then
          log "  left alone: ${MNAME[i]} (its TS audio packets cannot be verified)"; unread+=("$i"); continue
        fi
      fi
      tmp="$W/conv$i.mkv"
      if ! "${NICE[@]}" "$REMUX" -y -i "${MPATH[i]}" -c copy "$tmp" >/dev/null 2>&1 </dev/null || [[ ! -s "$tmp" ]]; then
        log "  left alone: ${MNAME[i]} (it cannot be converted to .mkv)"; rm -f -- "$tmp"; unread+=("$i"); continue
      fi
      USE[i]="$tmp"
    fi
    if ! probe_packets "${USE[i]}" "$W/$i.pk"; then log "  left alone: ${MNAME[i]} (${PROBE_ERROR:-ffprobe cannot read its video})"; unread+=("$i"); continue; fi
    info="$(probe_info "${USE[i]}")"
    IFS='|' read -r vs as dur st stream_total video_count audio_count <<< "$info"
    if [[ ! "$stream_total" =~ ^[0-9]+$ || ! "$video_count" =~ ^[0-9]+$ || ! "$audio_count" =~ ^[0-9]+$ ]]; then
      log "  left alone: ${MNAME[i]} (its stream layout cannot be read)"; unread+=("$i"); continue
    fi
    if (( video_count != 1 || audio_count > 1 || stream_total != video_count + audio_count )); then
      log "  left alone: ${MNAME[i]} (unsupported stream layout; extra streams are not discarded)"; continue
    fi
    if [[ -n "$source_sig" && "$source_sig" != "$vs|$as" ]]; then
      log "  left alone: ${MNAME[i]} (its TS conversion changed or dropped streams)"; unread+=("$i"); continue
    fi
    if [[ -n "$source_sig" ]]; then
      if ! normalized_vpack="$(probe_packet_count "${USE[i]}")" || [[ "$src_vpack" != "$normalized_vpack" ]]; then
        log "  left alone: ${MNAME[i]} (TS conversion changed its video packet count)"; unread+=("$i"); continue
      fi
      if [[ "$src_as" != "-" ]]; then
        if ! normalized_audio_hash="$(audio_payload_hash "${USE[i]}" "$src_codec" 0)"; then
          log "  left alone: ${MNAME[i]} (its converted audio payload cannot be verified)"; unread+=("$i"); continue
        fi
        if [[ "$src_audio_hash" != "$normalized_audio_hash" ]]; then
          log "  left alone: ${MNAME[i]} (TS conversion changed its audio packet data)"; unread+=("$i"); continue
        fi
      fi
    fi
    if ! awk -v d="$dur" 'BEGIN { exit !(d + 0 > 0) }'; then
      log "  left alone: ${MNAME[i]} (it has no length: a conversion that was cut off?)"; unread+=("$i"); continue
    fi
    [[ "$vs" != "-" ]] || { log "  left alone: ${MNAME[i]} (no video)"; continue; }
    if [[ "$as" != "-" ]] && ! probe_audio_packets "${USE[i]}" "$W/$i.audio.tok"; then
      log "  left alone: ${MNAME[i]} (${PROBE_ERROR:-its sound cannot be read})"; unread+=("$i"); continue
    fi
    SIGOF[i]="$vs|$as"; NPK[i]="$(wc -l < "$W/$i.pk")"; DUR[i]="$dur"; START[i]="$st"
    SIGN["${SIGOF[i]}"]=$(( ${SIGN["${SIGOF[i]}"]:-0} + NPK[i] ))
    usable+=("$i")
  done
  (( ${#usable[@]} )) || { die "no readable files"; return 1; }
  # Joining around a piece that may only be unreadable for the moment would put it out of order later.
  # Fragments under 1 MiB (a connection that ended at once) hold nothing and are ignored.
  for i in "${unread[@]}"; do
    (( MSIZE[i] < 1048576 )) || { die "${MNAME[i]} could not be read, so nothing is joined around it"; return 1; }
  done
  for s in "${!SIGN[@]}"; do (( SIGN[$s] > bestn )) && { best=$s; bestn=${SIGN[$s]}; }; done
  SIGSTR="$best"
  for i in "${usable[@]}"; do
    if [[ "${SIGOF[i]}" != "$SIGSTR" ]]; then log "  left alone: ${MNAME[i]} (its streams differ from the others)"
    elif (( NPK[i] <= SIG + HEAD_SKIP + TAIL_SKIP )); then log "  left alone: ${MNAME[i]} (too short to compare)"
    else ok+=("$i"); fi
  done
  (( ${#ok[@]} >= 2 )) || { die "fewer than two usable files"; return 1; }
  declare -ga G0=() COMPOF=()
  components "${ok[@]}"
  # Components in part-number order; only when that order is certain.
  local c cmin cmax chain=() left=() prevmax=-1 order
  declare -a CMIN=() CMAX=()
  for c in "${!COMPS[@]}"; do
    cmin=99999999; cmax=-1
    for m in ${COMPS[c]}; do (( MN[m] < cmin )) && cmin=${MN[m]}; (( MN[m] > cmax )) && cmax=${MN[m]}; done
    CMIN[c]=$cmin; CMAX[c]=$cmax
  done
  order="$(for c in "${!COMPS[@]}"; do echo "${CMIN[$c]} $c"; done | sort -n | awk '{print $2}')"
  for c in $order; do
    if (( CMIN[c] > prevmax )); then chain+=("$c"); prevmax=${CMAX[c]}; else left+=("$c"); fi
  done
  # Joining only some of the groups would leave the rest to be joined on in the wrong place by a later scan.
  if (( ${#left[@]} )); then
    s=""; for c in "${left[@]}"; do for m in ${COMPS[c]}; do s+="${MNAME[m]}, "; done; done
    die "these cannot be put in order: ${s%, }"; return 1
  fi
  if (( ${#COMPS[@]} > 1 )); then
    # A piece that was left alone may hold the time that is missing between the others.
    for i in "${ids[@]}"; do
      [[ " ${ok[*]} " == *" $i "* ]] || (( MSIZE[i] < 1048576 )) ||
        { die "${MNAME[i]} cannot be joined and may belong in the gap between the others"; return 1; }
    done
    # End to end is right only for pieces of different times. A catch-up copy holds the same time as the parts,
    # and pieces that share packets overlap although one of them is damaged: joining would repeat footage.
    (( prevmax != CATCHUP_N )) || { die "the catch-up copy does not match every part"; return 1; }
    n="$(shared_packets)"
    if [[ ! "$n" =~ ^[0-9]+\ [0-9]+$ ]] || (( ${n% *} >= SIG || ${n#* } >= SIG )); then
      die "pieces that do not line up share ${n:-unknown} video and audio packets (a damaged or very short overlap?)"; return 1
    fi
    for (( c = 1; c < ${#chain[@]}; c++ )); do
      if why="$(gap_reason "${COMPS[${chain[c-1]}]}" "${COMPS[${chain[c]}]}")"; then die "$why"; return 1; fi
    done
    s=0; for m in "${ids[@]}"; do (( MMTIME[m] > s )) && s=${MMTIME[m]}; done
    if (( $(date +%s) - s < GAP_QUIET )); then
      RETRY=$(( GAP_QUIET - $(date +%s) + s )); die "it has a gap; waiting $(( GAP_QUIET / 60 )) minutes after the last piece in case the server still fetches a complete copy"; return 1
    fi
  fi
  # The plan.
  : > "$W/members.tab"
  for i in "${ok[@]}"; do printf '%s\t%s\t%s\t%s\n' "$i" "${G0[i]}" "${NPK[i]}" "$(label "$i" | tr ' ' _)" >> "$W/members.tab"; done
  PID=(); PA=(); PB=(); PT=()
  local used=() ci line kind pid pa pb pt gaps=0 prevlast="" bn
  for ci in "${!chain[@]}"; do
    c=${chain[ci]}
    bn=-1; local lastm=""; for m in ${COMPS[c]}; do (( MN[m] > bn )) && { bn=${MN[m]}; lastm=$m; }; done
    if (( ci )); then
      gaps=$((gaps + 1))
      local firstm=""; bn=99999999; for m in ${COMPS[c]}; do (( MN[m] < bn )) && { bn=${MN[m]}; firstm=$m; }; done
      log "  no overlap between $(label "$prevlast") and $(label "$firstm"): joined end to end (the missing time stays missing)"
    fi
    while IFS= read -r line; do
      case "$line" in
        ERR\ *) die "${line#ERR }"; return 1 ;;
        P\ *) read -r kind pid pa pb pt <<< "$line"; PID+=("$pid"); PA+=("$pa"); PB+=("$pb"); PT+=("$pt") ;;
      esac
    done < <(plan_component "${COMPS[c]}")
    for m in ${COMPS[c]}; do used+=("$m"); done
    prevlast=$lastm
  done
  # One line of facts and one of the plan.
  local fl="" labs
  for i in "${usable[@]}"; do fl+="$(label "$i") $(awk -v d="${DUR[i]}" 'BEGIN { printf "%.0f", d }') s, "; done
  log "  ${#ids[@]} files: ${fl%, }"
  labs="$(for i in "${PID[@]}"; do label "$i"; done | sort -u | paste -sd, - | sed 's/,/, /g')"
  log "  plan: ${#PID[@]} piece(s) from $labs; $(( ${#PID[@]} - 1 - gaps )) join(s) inside overlaps, $gaps without overlap"
  local final="$REC/$base.mkv" whole="" others=() u
  (( ${#PID[@]} == 1 )) && whole=${PID[0]}
  for u in "${used[@]}"; do [[ "${MPATH[u]}" != "$final" ]] && others+=("$u"); done
  if [[ -n "$whole" ]] && (( ${#others[@]} == 0 )); then die "$(basename "$final") is already complete; nothing to join"; return 1; fi
  # A later server conversion of a left-over <name>.ts would write over the joined <name>.mkv.
  if [[ -e "$REC/$base.ts" ]]; then
    local ts_used=0
    for u in "${used[@]}"; do [[ "${MPATH[u]}" == "$REC/$base.ts" ]] && ts_used=1; done
    (( ts_used )) || { die "$base.ts is not part of the plan and could later be converted over the joined file"; return 1; }
  fi
  if (( DRY )); then
    log "  dry run: would $([[ -n $whole ]] && echo keep || echo write) $(basename "$final") and remove ${#others[@]} other file(s)"
    return 0
  fi
  # The expected packets (what the joined file must contain, packet for packet) and where the pieces meet.
  : > "$W/expect.tok"; : > "$W/joins.txt"
  local t_acc=0 p d0 d1
  for p in "${!PID[@]}"; do
    pid=${PID[p]}; pa=${PA[p]}; pb=${PB[p]}
    if (( pb >= 0 )); then
      tail -n +$((pa + 1)) "$W/$pid.pk.tok" | head -n $((pb - pa)) >> "$W/expect.tok"
    else
      tail -n +$((pa + 1)) "$W/$pid.pk.tok" >> "$W/expect.tok"
    fi
    (( p > 0 )) && echo "$t_acc ${PT[p]}" >> "$W/joins.txt"
    d0="$(dts_at "$pid" "$pa")"; d1="$(dts_at "$pid" $(( (pb >= 0 ? pb : NPK[pid]) - 1 )))"
    t_acc="$(awk -v t="$t_acc" -v a="$d0" -v b="$d1" 'BEGIN { printf "%.3f", t + b - a }')"
  done
  local out hasaudio=1
  [[ "${SIGSTR#*|}" == "-" ]] && hasaudio=0
  if [[ -n "$whole" ]]; then
    out="${USE[$whole]}"
    cp -- "$W/$whole.pk.tok" "$W/expect.tok"; : > "$W/joins.txt"
    if (( hasaudio )) && ! probe_audio_packets "$out" "$W/expect.audio.tok"; then
      die "${PROBE_ERROR:-audio in the covering file cannot be checked}"; return 1
    fi
  else
    local rec_free work_free required
    required="$(for p in "${PID[@]}"; do echo "${MSIZE[$p]}"; done | awk '{s += $1} END { printf "%.0f", s * 2.2 + 1073741824 }')"
    if ! rec_free="$(free_bytes "$REC")"; then BUSY=1; die "cannot determine free space on recordings filesystem"; return 1; fi
    if ! work_free="$(free_bytes "$W")"; then BUSY=1; die "cannot determine free space on work filesystem"; return 1; fi
    if (( rec_free < required || work_free < required )); then
      RETRY=10800; die "not enough free space to write the joined file"; return 1
    fi
    out="$W/joined.mkv"
    build "$out" "$hasaudio" || return 1
  fi
  verify "$out" "$W/expect.tok" "$hasaudio" "$W/joins.txt" || return 1
  # Whatever the plan was based on, nothing may be missing from the joined file and nothing may be in it twice.
  if why="$(missing_reason "${used[@]}")"; then die "$why"; return 1; fi
  n="$(repeated_packets "${used[@]}")"
  if [[ ! "$n" =~ ^[0-9]+\ [0-9]+$ ]] || (( ${n% *} >= SIG || ${n#* } >= SIG )); then
    die "the joined file would repeat ${n:-unknown} video and audio packets"; return 1
  fi
  verify_playback "$out" "$W/joins.txt" || return 1
  log "  playback: $PLAYED"
  log "  checked: $CHECKED_N video packets equal the plan, $(awk -v d="$CHECKED_DUR" 'BEGIN { printf "%.0f", d }') s long, same streams, audio spans the video, joins and both ends decode"
  if ! load_schedules; then BUSY=1; die "schedules.json became unreadable during validation"; return 1; fi
  if why="$(busy_reason "$base" "${ids[@]}")"; then BUSY=1; die "$why"; return 1; fi
  if why="$(source_change_reason "${used[@]}")"; then die "$why"; return 1; fi
  # Commit. The joined file takes the recording's own name, and only then are the others removed.
  local changed=1 f final_used=0
  [[ -n "$whole" && "${MPATH[$whole]}" == "$final" ]] && changed=0
  for u in "${used[@]}"; do [[ "${MPATH[u]}" == "$final" ]] && final_used=1; done
  if [[ -e "$final" || -L "$final" ]]; then
    [[ -f "$final" && ! -L "$final" ]] || { die "the base output path is not a regular file"; return 1; }
    (( final_used )) || { die "the base file is not in the checked plan; refusing to replace it"; return 1; }
  fi
  if ! stage_meta "$base" "${others[@]}"; then
    die "could not safely stage metadata for the joined file"; return 1
  fi
  if (( changed )); then
    local room size
    room="$(free_bytes "$REC")" && size="$(stat -c %s -- "$out")" || { clear_staged_meta; BUSY=1; die "cannot determine free space on recordings filesystem"; return 1; }
    (( room >= size + 1073741824 )) || { clear_staged_meta; RETRY=10800; die "not enough free space to put the joined file in place"; return 1; }
  fi
  if (( changed )) && ! stage_output "$out"; then
    clear_staged_meta
    die "could not safely put the joined file in place"; return 1
  fi
  # Staging can take time: re-read schedule state and every source before replacing anything.
  if ! load_schedules; then clear_staged_output; clear_staged_meta; BUSY=1; die "schedules.json became unreadable before commit"; return 1; fi
  if why="$(busy_reason "$base" "${ids[@]}")"; then
    clear_staged_output; clear_staged_meta; BUSY=1; die "$why"; return 1
  fi
  if why="$(source_change_reason "${used[@]}")"; then
    clear_staged_output; clear_staged_meta; die "$why"; return 1
  fi
  if ! validate_staged_meta; then
    clear_staged_output; clear_staged_meta; die "metadata changed while the joined file was being staged"; return 1
  fi
  if (( changed )) && ! install_staged_output "$final" "$final_used"; then
    clear_staged_meta
    die "could not safely put the joined file in place"; return 1
  fi
  if ! install_staged_meta; then
    clear_staged_meta
    die "could not safely install inherited metadata"; return 1
  fi
  META_TMP=""; META_DEST=""; META_SOURCE=""
  local final_stamp; final_stamp="$(file_stamp "$final")"
  if (( changed )) && ! cmp -s -- "$out" "$final"; then
    die "joined file changed after validation; source pieces were kept"; return 1
  fi
  # On disk before anything is deleted, so a power cut cannot lose both the joined file and its pieces.
  if ! sync -- "$final" "$REC"; then die "the joined file could not be flushed to disk; source pieces were kept"; return 1; fi
  # Marks older than the file are those of the piece it replaced: an earlier scan stopped right here.
  if (( changed )) || [[ -e "$REC/$base.edl" && "$final" -nt "$REC/$base.edl" ]]; then
    while IFS= read -r f; do rm -f -- "$f"; done < <(sidecars "$base" 0)   # the old commercial marks no longer fit
  fi
  # The joined file holds everything the pieces do, so stopping here is safe: a later scan finds the
  # leftover pieces inside it. The state is read again before every single removal.
  local removed=0 withmeta
  for u in "${others[@]}"; do
    if ! load_schedules; then die "schedules.json became unreadable; the remaining pieces were kept"; return 1; fi
    if why="$(busy_reason "$base" "${ids[@]}")"; then BUSY=1; die "$why; the remaining pieces were kept"; return 1; fi
    if [[ -z "$final_stamp" || "$(file_stamp "$final")" != "$final_stamp" ]]; then die "the joined file changed; the remaining pieces were kept"; return 1; fi
    if why="$(source_change_reason "$u")"; then die "$why; the remaining pieces were kept"; return 1; fi
    if ! rm -f -- "${MPATH[u]}"; then
      die "a source piece could not be removed; it, its sidecars and the pieces after it were kept: ${MNAME[u]}"; return 1
    fi
    removed=$((removed + 1))
    withmeta=1; [[ "${MSTEM[u]}" == "$base" ]] && withmeta=0     # the recording's own metadata stays
    while IFS= read -r f; do rm -f -- "$f"; done < <(sidecars "${MSTEM[u]}" "$withmeta")
  done
  for i in "${ids[@]}"; do [[ "${USE[i]}" != "${MPATH[i]}" ]] && rm -f -- "${USE[i]}"; done
  log "  joined into $(basename "$final"); $removed other file(s) and their commercial marks removed"
  (( changed )) || [[ ! -e "$REC/$base.edl" ]] || return 0      # no marks: an earlier scan stopped before Comskip
  if (( COMSKIP_ON == 0 )); then
    log "  Comskip not run: commercial detection is off in the dashboard"
  elif [[ -x "$COMSKIP" ]]; then
    local t0=$SECONDS rc
    "${NICE[@]}" "$COMSKIP" --ini="$COMSKIP_INI_FILE" "$final" >/dev/null 2>&1 </dev/null; rc=$?
    case $rc in 0) f="commercials marked" ;; 1) f="no commercials found" ;; *) f="failed, exit $rc" ;; esac
    log "  Comskip on the joined file: $f ($(( SECONDS - t0 )) s)"
  fi
  return 0
}

# ---------------------------------------------------------------------------------------------
# A scan
# ---------------------------------------------------------------------------------------------
declare -A LOOKED=() LOOK_AGAIN=() SCHED=()
COMSKIP_ON=0

scan(){
  local lock="$WORK/.stitch.lock" f name stem ext n b i W=""
  mkdir -p -- "$WORK"
  exec 9>> "$lock"
  flock -n 9 || { log "another scan is running; nothing to do"; return 0; }
  exec 8< "$REC"      # also one scan per recordings folder, whatever --work is
  flock -n 8 || { log "another scan is running in this recordings folder; nothing to do"; flock -u 9; return 0; }
  # Leftovers of a scan that was cut short (a container restart); each can be as large as a recording.
  rm -rf -- "$WORK"/.stitch-run.??????
  (( DRY )) || rm -f -- "$REC"/.stitch-commit.?????? "$REC"/metaData/.stitch-meta.??????
  if ! load_schedules; then
    log "cannot read schedules.json; a recording that is still running could not be told from a finished one, so this scan does nothing"
    flock -u 8; flock -u 9
    return 0
  fi                                                                # no file: the server has not scheduled anything yet
  COMSKIP_ON=0
  [[ "$(jq -r '.enable_comskip // false' "$CONFIG" 2>/dev/null)" == true ]] && COMSKIP_ON=1
  declare -A GM=()
  local total=0
  shopt -s nullglob
  for f in "$REC"/*.mkv "$REC"/*.ts; do
    [[ -f "$f" ]] || continue
    name="${f##*/}"; [[ "$name" == .* ]] && continue
    total=$((total + 1))
    stem="${name%.*}"; ext="${name##*.}"; n=1
    if [[ "$stem" =~ ^(.*)\.part([0-9]+)$ ]]; then stem="${BASH_REMATCH[1]}"; n=$((10#${BASH_REMATCH[2]})); fi
    if [[ "$stem" == *" (catch-up)" ]]; then stem="${stem% (catch-up)}"; n=$CATCHUP_N; fi
    GM["$stem"]+="$n|$ext|$name"$'\n'
  done
  shopt -u nullglob
  local groups=() base
  for base in "${!GM[@]}"; do
    [[ "$base" == *"$ONLY"* ]] || continue
    (( $(grep -c . <<< "${GM[$base]}") > 1 )) && groups+=("$base")
  done
  log "scan: $total recording file(s) in $REC, ${#groups[@]} recording(s) split into several files"
  local done_n=0 skipped=0 looked line
  if (( ${#groups[@]} )); then
    if ! W="$(mktemp -d -- "$WORK/.stitch-run.XXXXXX")"; then
      log "cannot create a private work folder; this scan does nothing"
      flock -u 8; flock -u 9; return 1
    fi
  fi
  while IFS= read -r base; do
    [[ -n "$base" ]] || continue
    log "recording: $base"
    MNAME=(); MEXT=(); MN=(); MSTEM=(); MPATH=(); MSIZE=(); MMTIME=(); MSTAMP=(); i=0; looked=""; unstable=0
    while IFS='|' read -r n ext name; do
      MNAME[i]="$name"; MEXT[i]="$ext"; MN[i]="$n"; MSTEM[i]="${name%.*}"; MPATH[i]="$REC/$name"
      if ! statline="$(stat -c '%d|%i|%s|%Y|%y|%z' -- "$REC/$name")"; then unstable=1; break; fi
      IFS='|' read -r dev inode size epoch mtime ctime <<< "$statline"
      [[ "$size" =~ ^[0-9]+$ && "$epoch" =~ ^-?[0-9]+$ ]] || { unstable=1; break; }
      MSIZE[i]="$size"; MMTIME[i]="$epoch"; MSTAMP[i]="$dev|$inode|$size|$mtime|$ctime"
      looked+="$name ${MSIZE[i]} ${MMTIME[i]};"; i=$((i + 1))
    done < <(sort -t'|' -k1,1n -k2,2 <<< "${GM[$base]}" | grep .)
    if (( unstable )); then
      skipped=$((skipped + 1)); log "  left as it is: a recording file changed while the group was scanned"; continue
    fi
    if [[ "${LOOKED[$base]:-}" == "$looked" && $DRY -eq 0 ]] && (( $(date +%s) < LOOK_AGAIN[$base] )); then
      skipped=$((skipped + 1)); log "  left as it is: looked at before and nothing has changed since"; continue
    fi
    SKIPMSG=""; BUSY=0; RETRY=86400
    if stitch_group "$base"; then
      done_n=$((done_n + 1))
    else
      skipped=$((skipped + 1)); log "  left as it is: ${SKIPMSG:-unexpected error}"
      (( BUSY )) || { LOOKED[$base]="$looked"; LOOK_AGAIN[$base]=$(( $(date +%s) + RETRY )); }
    fi
    for f in "$W"/*; do [[ -e "$f" ]] && rm -rf -- "$f"; done
    release_memory "${MPATH[@]}" "$REC/$base.mkv"      # joined or not
  done < <(printf '%s\n' "${groups[@]}" | sort)
  log "scan finished: $done_n recording(s) joined$( (( DRY )) && echo ' (dry run: nothing changed)'), $skipped left as they were"
  if [[ -n "$W" ]]; then rm -rf -- "$W" || log "could not clean the private scan folder"; fi
  flock -u 8; flock -u 9
}

# Linux keeps what was read from a file in spare memory, and Docker counts that as the container's. Reading all pieces of
# a recording can add many GB. This drops it again: "nocache" with count=0 reads nothing and releases the whole file.
release_memory(){ # files
  local f
  for f in "$@"; do [[ -f "$f" ]] && dd if="$f" of=/dev/null iflag=nocache count=0 status=none 2>/dev/null; done
  return 0
}

log "recording stitcher started (experimental, not part of Snappier Server; recordings in $REC)"
(( ONCE || DRY )) || sleep "$FIRST_DELAY"
while :; do
  scan
  (( ONCE || DRY )) && exit 0
  sleep "$INTERVAL"
done
