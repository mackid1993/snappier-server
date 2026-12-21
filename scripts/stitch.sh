#!/bin/bash
# [mackid1993/snappier-server] EXPERIMENTAL RECORDING STITCHER. NOT PART OF SNAPPIER SERVER.
#
# This is a design of this container, not of Snappier Server and not of its developer, who does not
# know about it, does not support it and has nothing to do with it. It is OFF unless
# STITCH_RECORDINGS=true is set in .env. It rewrites and DELETES files in the Recordings folder.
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
CATCHUP_N=1000000
NICE=(nice -n 10 ionice -c 3)
REC="$(cd -- "$REC" && pwd)" || { echo "[stitch] no folder $REC" >&2; exit 1; }
[[ -n "$WORK" ]] || WORK="$REC/.stitch"
mkdir -p -- "$WORK"; WORK="$(cd -- "$WORK" && pwd)"
W="$WORK"

log(){ printf '[stitch] %s %s\n' "$(date -u +%FT%TZ)" "$*"; }
SKIPMSG=""; BUSY=0
die(){ SKIPMSG="$*"; return 1; }

# ---------------------------------------------------------------------------------------------
# Probing. A packet file has one line per video packet: index dts pts keyframe size crc.
# ---------------------------------------------------------------------------------------------
probe_packets(){ # file out -> out (packets), out.tok ("size:crc key"), out.kf ("index size:crc dts pts")
  local rc
  "${NICE[@]}" "$FFPROBE" -v error -select_streams v:0 -show_entries packet=pts_time,dts_time,size,flags,data_hash \
      -show_data_hash crc32 -of compact=p=0 "$1" </dev/null 2>/dev/null | awk -F'|' '
    { pts = "N/A"; dts = "N/A"; size = ""; fl = ""; h = ""
      for (i = 1; i <= NF; i++) {
        k = $i; sub(/=.*/, "", k); v = substr($i, length(k) + 2)
        if (k == "pts_time") pts = v; else if (k == "dts_time") dts = v; else if (k == "size") size = v
        else if (k == "flags") fl = v; else if (k == "data_hash") h = v }
      if (size == "" || h == "") next
      sub(/^CRC32:/, "", h)
      if (pts == "N/A") pts = (dts == "N/A") ? last : dts
      if (dts == "N/A") dts = pts
      last = pts
      print n++, dts, pts, (fl ~ /K/) ? 1 : 0, size, h }' > "$2"
  rc=${PIPESTATUS[0]}
  [[ $rc -eq 0 && -s "$2" ]] || return 1
  awk '{print $5 ":" $6, $4}' "$2" > "$2.tok"
  awk '$4 == 1 {print $1, $5 ":" $6, $2, $3}' "$2" > "$2.kf"
}

probe_info(){ # file -> "videosig|audiosig|duration|start"
  "${NICE[@]}" "$FFPROBE" -v error -show_entries \
      stream=index,codec_type,codec_name,width,height,pix_fmt,sample_rate,channels:format=duration,start_time \
      -of json "$1" </dev/null 2>/dev/null | jq -r '
    (.streams | map(select(.codec_type == "video")) | first) as $v
    | (.streams | map(select(.codec_type == "audio")) | first) as $a
    | [ ($v | if . == null then "-" else "\(.codec_name),\(.width),\(.height),\(.pix_fmt)" end),
        ($a | if . == null then "-" else "\(.codec_name),\(.sample_rate),\(.channels)" end),
        (.format.duration // 0), (.format.start_time // 0) ] | join("|")'
}

# ---------------------------------------------------------------------------------------------
# Placing the parts on one timeline
# ---------------------------------------------------------------------------------------------
agree(){ # tokfileX startX tokfileY startY -> number of packets that agree, from those starts
  paste -d' ' <(tail -n +$(($2 + 1)) "$1" | cut -d' ' -f1) <(tail -n +$(($4 + 1)) "$3" | cut -d' ' -f1) \
    | awk '$1 != $2 { exit } { n++ } END { print n + 0 }'
}

try_dir(){ # X Y -> "o-s" if Y starts inside X (offset of Y's start in X's packets), else nothing
  local x=$1 y=$2 sy tok ox n
  while read -r sy tok _; do
    ox="$(awk -v t="$tok" '$2 == t { print $1; exit }' "$W/$x.pk.kf")"
    [[ -n "$ox" ]] || continue
    n="$(agree "$W/$x.pk.tok" "$ox" "$W/$y.pk.tok" "$sy")"
    if (( n >= SIG && ( ox + n >= NPK[x] - TAIL_SKIP || sy + n >= NPK[y] - TAIL_SKIP ) )); then
      echo $((ox - sy)); return 0
    fi
  done < <(head -3 "$W/$y.pk.kf")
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

plan_component(){ # ids -> lines: "NOTE text", "ERR text", "P id a b tight"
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
          if (k >= 0) { nxt = m; kk = k; lost = g0[m] + k - end_g; if (lost < 0) lost = 0; tight = 0 }
        }
        if (nxt == "") { print "ERR " show(lab[c[1]]) " runs on past " show(lab[cur]) " but has no keyframe to continue from"; exit }
        print "NOTE short overlap between " show(lab[cur]) " and " show(lab[nxt]) ": continuing at the next keyframe (" lost " video frame(s) missing)"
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
  done
  { echo "ffconcat version 1.0"; for tmp in "${cut[@]}"; do printf "file '%s'\n" "${tmp//\'/\'\\\'\'}"; done; } > "$out.list"
  err="$("${NICE[@]}" "$FFMPEG" -nostdin -v error -y -f concat -safe 0 -i "$out.list" "${maps[@]}" -c copy -f matroska "$out" 2>&1 </dev/null)"
  local rc=$?
  rm -f -- "${cut[@]}" "$out.list"
  (( rc == 0 )) || { die "ffmpeg could not join the pieces: ${err: -300}"; return 1; }
}

verify(){ # out expecttok(file) hasaudio joinsfile -> sets CHECKED_N CHECKED_DUR; fails with a message
  local out=$1 exp=$2 hasaudio=$3 joins=$4 info vsig asig dur st span bad t
  probe_packets "$out" "$W/out.pk" || { die "the joined file cannot be read"; return 1; }
  # Every video packet must equal the plan. The joining step may add the stream's parameter sets
  # (under 256 bytes) to a keyframe, so a keyframe may be that much larger; nothing else may differ.
  bad="$(paste -d' ' "$exp" "$W/out.pk.tok" | awk '
    { split($1, e, ":"); split($3, g, ":")
      if ($1 != $3) { grow = g[1] - e[1]; if (!($2 == 1 && $4 == 1 && grow > 0 && grow < 256)) { print NR - 1; exit } } }')"
  if [[ -n "$bad" ]] || (( $(wc -l < "$exp") != $(wc -l < "$W/out.pk.tok") )); then
    die "the joined file differs from the plan at video packet ${bad:-$(wc -l < "$exp")} ($(wc -l < "$W/out.pk.tok") packets, plan $(wc -l < "$exp"))"; return 1
  fi
  info="$(probe_info "$out")"; IFS='|' read -r vsig asig dur st <<< "$info"
  [[ "$vsig|$asig" == "$SIGSTR" ]] || { die "the joined file's streams differ from the parts'"; return 1; }
  span="$(awk 'NR == 1 { f = $2 } { l = $2 } END { printf "%.3f", l - f }' "$W/out.pk")"
  awk -v d="$dur" -v s="$span" 'BEGIN { exit !((d - s > 3 + 0.02 * s) || (s - d > 3 + 0.02 * s)) }' \
    && { die "the joined file's length ($dur s) does not match its video ($span s)"; return 1; }
  first="$(awk 'NR == 1 { print $2 }' "$W/out.pk")"; last="$(awk 'END { print $2 }' "$W/out.pk")"
  if [[ "$asig" != "-" ]]; then
    "${NICE[@]}" "$FFPROBE" -v error -select_streams a:0 -show_entries packet=dts_time -of csv=p=0 "$out" </dev/null 2>/dev/null \
      | awk -F, '$1 ~ /^-?[0-9.]+$/ {print $1}' > "$W/out.audio"
    bad="$(awk -v f="$first" -v l="$last" -v jf="$joins" '
      BEGIN { while ((getline line < jf) > 0) { split(line, p, " "); nj++; jt[nj] = f + p[1]; tight[nj] = p[2] } }
      { a[NR] = $1 }
      END {
        if (NR == 0 || a[1] - f > 2 || f - a[1] > 2 || a[NR] - l > 2 || l - a[NR] > 2) { print "span"; exit }
        for (j = 1; j <= nj; j++) { if (!tight[j]) continue
          for (i = 2; i <= NR; i++) if (a[i] > jt[j] - 1.5 && a[i] < jt[j] + 1.5 && (a[i] - a[i-1] < 0 || a[i] - a[i-1] > 0.1)) { printf "join %.1f", jt[j] - f; exit } } }' "$W/out.audio")"
    if [[ -n "$bad" ]]; then
      [[ "$bad" == span ]] && { die "the audio of the joined file does not span its video"; return 1; }
      die "the audio has a hole or a repeat at the ${bad} s"; return 1
    fi
  fi
  # Stream-copy concatenation can preserve packet bytes while creating duplicate/backwards DTS.
  # Reject that candidate before replacing the recording or deleting its source parts.
  local -a dts_streams=(v:0)
  [[ "$asig" == "-" ]] || dts_streams+=(a:0)
  local stream dtsfile label
  for stream in "${dts_streams[@]}"; do
    label=video; [[ "$stream" == a:0 ]] && label=audio
    dtsfile="$W/out.${stream//:/_}.dts"
    if ! "${NICE[@]}" "$FFPROBE" -v error -select_streams "$stream" -show_entries packet=dts_time -of csv=p=0 "$out" </dev/null > "$dtsfile" 2>/dev/null; then
      die "the joined file's $label DTS cannot be read"; return 1
    fi
    bad="$(awk '
      { if ($0 !~ /^-?[0-9]+([.][0-9]+)?$/) { if (!n) next; printf "packet %d has missing or invalid DTS: %s", NR, $0; bad=1; exit }
        d = $1 + 0; if (n && d <= prev) { printf "packet %d DTS %.6f is not after %.6f", NR, d, prev; bad=1; exit } prev=d; n++ }
      END { if (!n && !bad) { print "no numeric DTS"; bad=1 } exit bad }
    ' "$dtsfile")"
    [[ -z "$bad" ]] || { die "the joined file's $label DTS is not strictly increasing: $bad"; return 1; }
  done
  for t in $(awk -v f="$first" -v l="$last" -v jf="$joins" 'BEGIN {
      print f; print (l - 12 > f) ? l - 12 : f
      while ((getline line < jf) > 0) { split(line, p, " "); x = f + p[1] - 4; print (x > f) ? x : f } }'); do
    err="$("${NICE[@]}" "$FFMPEG" -nostdin -v error -ss "$t" -t 10 -i "$out" -f null - 2>&1 </dev/null)" \
      || { die "the joined file does not decode near $t s: ${err: -200}"; return 1; }
  done
  CHECKED_N="$(wc -l < "$W/out.pk.tok")"; CHECKED_DUR="$dur"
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

inherit_meta(){ # base ids... : a recording whose own metadata is gone takes the earliest piece's
  local base=$1 f i best="" bestn=99999999; shift
  for f in "$REC/metaData/$base".*.meta.json; do [[ -e "$f" ]] && return 0; done
  [[ -d "$REC/metaData" ]] || return 0
  for i in "$@"; do (( MN[i] < bestn )) && { best=$i; bestn=${MN[i]}; }; done
  [[ -n "$best" ]] || return 0
  for f in "$REC/metaData/${MSTEM[best]}".*.meta.json; do
    [[ -e "$f" ]] && { cp -p -- "$f" "$REC/metaData/$base${f#"$REC/metaData/${MSTEM[best]}"}"; return 0; }
  done
}

label(){ if (( MN[$1] == CATCHUP_N )); then echo "catch-up"; else echo "part ${MN[$1]}"; fi; }

busy_reason(){ # base ids...
  local base=$1 uuid newest m p; shift
  uuid="${base: -36}"
  if [[ -n "${SCHED[$uuid]:-}" ]]; then echo "its recording is still scheduled or running"; return 0; fi
  newest=0; for m in "$@"; do (( MMTIME[m] > newest )) && newest=${MMTIME[m]}; done
  if (( $(date +%s) - newest < MIN_QUIET )); then echo "a piece was written $(( $(date +%s) - newest )) s ago"; return 0; fi
  for p in /proc/[0-9]*; do
    [[ ${p#/proc/} == "$$" ]] && continue
    if grep -aqF -- "$base" "$p/cmdline" 2>/dev/null; then echo "a process (pid ${p#/proc/}) is working on it"; return 0; fi
  done
  return 1
}

stitch_group(){ # base, members in MNAME/MEXT/MN/MSTEM/MPATH/MSIZE/MMTIME
  local base=$1 ids=() i j m why tmp err info usable=() ok=() sigset="" best="" bestn=0 s
  declare -a SIGOF=(); declare -A SIGN=()
  for i in "${!MNAME[@]}"; do ids+=("$i"); done
  if why="$(busy_reason "$base" "${ids[@]}")"; then BUSY=1; die "$why"; return 1; fi
  # Every piece is looked at as a .mkv, the way the server converts them.
  local need=0; for i in "${ids[@]}"; do [[ ${MEXT[i]} == ts ]] && need=$((need + MSIZE[i])); done
  if (( $(df -Pk "$W" | awk 'NR == 2 { print $4 }') * 1024 < need * 11 / 10 + 1073741824 )); then die "not enough free space to convert the .ts files"; return 1; fi
  declare -ga USE=() START=() NPK=() DUR=()
  for i in "${ids[@]}"; do
    USE[i]="${MPATH[i]}"
    if [[ ${MEXT[i]} == ts ]]; then
      if [[ -e "$REC/${MSTEM[i]}.mkv" ]]; then log "  left alone: ${MNAME[i]} (the same piece exists as .mkv, which is used instead)"; continue; fi
      tmp="$W/conv$i.mkv"
      if ! "${NICE[@]}" "$REMUX" -y -i "${MPATH[i]}" -c copy "$tmp" >/dev/null 2>&1 </dev/null || [[ ! -s "$tmp" ]]; then
        log "  left alone: ${MNAME[i]} (it cannot be converted to .mkv)"; rm -f -- "$tmp"; continue
      fi
      USE[i]="$tmp"
    fi
    if ! probe_packets "${USE[i]}" "$W/$i.pk"; then log "  left alone: ${MNAME[i]} (ffprobe cannot read its video)"; continue; fi
    info="$(probe_info "${USE[i]}")"
    IFS='|' read -r vs as dur st <<< "$info"
    [[ "$vs" != "-" ]] || { log "  left alone: ${MNAME[i]} (no video)"; continue; }
    SIGOF[i]="$vs|$as"; NPK[i]="$(wc -l < "$W/$i.pk")"; DUR[i]="$dur"; START[i]="$st"
    SIGN["${SIGOF[i]}"]=$(( ${SIGN["${SIGOF[i]}"]:-0} + NPK[i] ))
    usable+=("$i")
  done
  (( ${#usable[@]} )) || { die "no readable files"; return 1; }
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
  for c in "${left[@]}"; do
    s=""; for m in ${COMPS[c]}; do s+="${MNAME[m]}, "; done
    log "  left alone (they cannot be put in order): ${s%, }"
  done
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
        NOTE\ *) log "  ${line#NOTE }" ;;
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
  else
    if (( $(df -Pk "$REC" | awk 'NR == 2 { print $4 }') * 1024 < $(for p in "${PID[@]}"; do echo "${MSIZE[$p]}"; done | awk '{s += $1} END { printf "%.0f", s * 2.2 + 1073741824 }') )) ||
       (( $(df -Pk "$W" | awk 'NR == 2 { print $4 }') * 1024 < $(for p in "${PID[@]}"; do echo "${MSIZE[$p]}"; done | awk '{s += $1} END { printf "%.0f", s * 2.2 + 1073741824 }') )); then
      die "not enough free space to write the joined file"; return 1
    fi
    out="$W/joined.mkv"
    build "$out" "$hasaudio" || return 1
  fi
  verify "$out" "$W/expect.tok" "$hasaudio" "$W/joins.txt" || return 1
  log "  checked: $CHECKED_N video packets equal the plan, $(awk -v d="$CHECKED_DUR" 'BEGIN { printf "%.0f", d }') s long, same streams, audio spans the video, joins and both ends decode"
  # Commit. The joined file takes the recording's own name, and only then are the others removed.
  local changed=1 f
  [[ -n "$whole" && "${MPATH[$whole]}" == "$final" ]] && changed=0
  inherit_meta "$base" "${others[@]}"
  if (( changed )); then
    while IFS= read -r f; do rm -f -- "$f"; done < <(sidecars "$base" 0)   # the old commercial marks no longer fit
  fi
  mv -f -- "$out" "$final" || { die "could not put the joined file in place"; return 1; }
  for u in "${others[@]}"; do
    rm -f -- "${MPATH[u]}"
    local withmeta=1; [[ "${MSTEM[u]}" == "$base" ]] && withmeta=0     # the recording's own metadata stays
    while IFS= read -r f; do rm -f -- "$f"; done < <(sidecars "${MSTEM[u]}" "$withmeta")
  done
  for i in "${ids[@]}"; do [[ "${USE[i]}" != "${MPATH[i]}" ]] && rm -f -- "${USE[i]}"; done
  log "  joined into $(basename "$final"); ${#others[@]} other file(s) and their commercial marks removed"
  (( changed )) || return 0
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
declare -A LOOKED=() SCHED=()
COMSKIP_ON=0

scan(){
  local lock="$W/.lock" f name stem ext n b i
  exec 9> "$lock"
  flock -n 9 || { log "another scan is running; nothing to do"; return 0; }
  for f in "$W"/*; do [[ -e "$f" ]] && rm -rf -- "$f"; done        # leftovers of a scan that was cut short
  SCHED=()
  if [[ -e "$REC/schedules.json" ]]; then
    if ! f="$(jq -r 'if type == "array" then .[].key else keys[] end' "$REC/schedules.json" 2>/dev/null)"; then
      log "cannot read schedules.json; a recording that is still running could not be told from a finished one, so this scan does nothing"
      return 0
    fi
    while IFS= read -r b; do [[ -n "$b" ]] && SCHED[$b]=1; done <<< "$f"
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
  while IFS= read -r base; do
    [[ -n "$base" ]] || continue
    log "recording: $base"
    MNAME=(); MEXT=(); MN=(); MSTEM=(); MPATH=(); MSIZE=(); MMTIME=(); i=0; looked=""
    while IFS='|' read -r n ext name; do
      MNAME[i]="$name"; MEXT[i]="$ext"; MN[i]="$n"; MSTEM[i]="${name%.*}"; MPATH[i]="$REC/$name"
      MSIZE[i]="$(stat -c %s "$REC/$name")"; MMTIME[i]="$(stat -c %Y "$REC/$name")"
      looked+="$name ${MSIZE[i]} ${MMTIME[i]};"; i=$((i + 1))
    done < <(sort -t'|' -k1,1n -k2,2 <<< "${GM[$base]}" | grep .)
    if [[ "${LOOKED[$base]:-}" == "$looked" && $DRY -eq 0 ]]; then
      skipped=$((skipped + 1)); log "  left as it is: looked at before and nothing has changed since"; continue
    fi
    SKIPMSG=""; BUSY=0
    if stitch_group "$base"; then
      done_n=$((done_n + 1))
    else
      skipped=$((skipped + 1)); log "  left as it is: ${SKIPMSG:-unexpected error}"
      (( BUSY )) || LOOKED[$base]="$looked"
    fi
    for f in "$W"/*; do [[ -e "$f" ]] && rm -rf -- "$f"; done
  done < <(printf '%s\n' "${groups[@]}" | sort)
  log "scan finished: $done_n recording(s) joined$( (( DRY )) && echo ' (dry run: nothing changed)'), $skipped left as they were"
  flock -u 9
}

log "recording stitcher started (experimental, not part of Snappier Server; recordings in $REC)"
(( ONCE || DRY )) || sleep "$FIRST_DELAY"
while :; do
  scan
  (( ONCE || DRY )) && exit 0
  sleep "$INTERVAL"
done
