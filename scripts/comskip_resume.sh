#!/usr/bin/env bash
# [mackid1993/snappier-server] Finishes commercial scans that a container stop cut short.
#
# Snappier Server starts Comskip when a recording ends and does not start it again after a restart. A stop
# in the middle of a scan (a nightly backup, an update, a reboot) therefore left that recording without
# commercial markers for good. Comskip creates an empty <recording>.txt when it starts and fills it, and
# writes <recording>.edl, when it finishes. So a recording with an empty .txt and no .edl was being scanned
# when the container stopped, and nothing else looks like that: a finished scan has a filled .txt, and a
# recording that was never scanned has no .txt at all.
#
# Runs once per container start, after the server is up: each such recording is scanned again, one at a
# time, with the same program and settings file the server uses.
set -u

RECORDINGS_DIR="${RECORDINGS_DIR:-/root/SnappierServer/Recordings}"
CONFIG_FILE="${CONFIG_FILE:-/root/SnappierServer/config.json}"
COMSKIP_BIN="${COMSKIP_PATH:-/usr/local/bin/comskip}"
COMSKIP_INI_FILE="${COMSKIP_INI:-/usr/local/etc/comskip.ini}"
DELAY="${COMSKIP_RESUME_DELAY:-60}"

log(){ printf '[comskip-resume] %s %s\n' "$(date -u +%FT%TZ)" "$*"; }

enabled(){
  case "${ENABLE_COMSKIP:-}" in 1|true|TRUE|True) return 0 ;; esac
  [[ "$(jq -r '.enable_comskip // false' "$CONFIG_FILE" 2>/dev/null)" == "true" ]]
}

# Still being written, converted or scanned: leave it to whatever is working on it.
busy(){
  local f="$1" base="${1%.*}" age
  [[ "$f" == *.mkv && -e "${base}.ts" ]] && return 0
  age=$(( $(date +%s) - $(stat -c %Y "$f" 2>/dev/null || echo 0) ))
  (( age < 120 )) && return 0
  pgrep -f -- "comskip.*$(basename "$base")" >/dev/null 2>&1 && return 0
  return 1
}

enabled || { log "commercial detection is off; nothing to do"; exit 0; }
[[ -x "$COMSKIP_BIN" ]] || { log "no Comskip at $COMSKIP_BIN; nothing to do"; exit 0; }
sleep "$DELAY"

found=0
shopt -s nullglob
for f in "$RECORDINGS_DIR"/*.mkv "$RECORDINGS_DIR"/*.ts "$RECORDINGS_DIR"/*.mp4; do
  base="${f%.*}"
  [[ -e "${base}.txt" && ! -s "${base}.txt" && ! -e "${base}.edl" ]] || continue
  if busy "$f"; then
    log "skipping $(basename "$f"): it is still being worked on"
    continue
  fi
  found=$((found + 1))
  log "scan was cut short, scanning again: $(basename "$f")"
  started=$(date +%s)
  nice -n 10 "$COMSKIP_BIN" --ini="$COMSKIP_INI_FILE" "$f" >/dev/null 2>&1
  rc=$?
  took=$(( $(date +%s) - started ))
  case $rc in
    0) log "done in ${took}s, commercials marked: $(basename "$f")" ;;
    1) log "done in ${took}s, no commercials found: $(basename "$f")" ;;
    *) log "Comskip failed (exit $rc) after ${took}s: $(basename "$f")" ;;
  esac
done
log "finished: $found scan(s) picked up"
