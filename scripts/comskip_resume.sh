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
#
# A scan that finds no commercials also leaves an empty .txt and no .edl, so each recording is retried
# once only: its name is kept in Recordings/.comskip-resume-done, and names of recordings that no longer
# exist are dropped from that list.
#
# REMOVE WHEN STABLE IS 2.0.8-5 OR NEWER
# Why it is here: Snappier Server 2.0.8-5 and newer finish interrupted scans themselves, about a minute after
# they start. Older versions do not, and the stable release was still 2.0.7-15 when this note was written.
# What it does until then: on 2.0.8-5 or newer it writes one line to its log and stops, so a recording is never
# scanned by both. It goes by the version that is running, not by stable or beta. If the version is not known, it runs.
# When to remove it: once "version" in https://snappierserver.app/latest.json (stable) is 2.0.8-5 or newer. Someone
# who sets SNAPPIER_VERSION to an older release loses this helper then.
# How to remove it:
#   1. Delete scripts/comskip_resume.sh and tests/comskip-resume.test.sh.
#   2. Dockerfile: the COPY and RUN chmod lines for comskip_resume.sh, and its line under "Build-time tests".
#   3. entrypoint.sh: the COMSKIP_RESUME variable, the block marked REMOVE WHEN STABLE IS 2.0.8-5 OR NEWER (it also
#      holds the "Beta track" and "Recording wait" log lines), and the two mentions in the header.
#   4. tests/entrypoint.test.sh: the fake helper, ENTRYPOINT_TEST_COMSKIP and the checks of comskip_resume.log.
#   5. README.md: "Interrupted commercial scans", "Scans cut short by a stop" and the "Resumed Comskip scans" log.
#   Then "git grep -i -e comskip_resume -e comskip-resume" must find nothing.
set -u

# The first Snappier Server version that finishes interrupted scans itself.
BUILT_IN_SINCE="2.0.8-5"

RECORDINGS_DIR="/root/SnappierServer/Recordings"
CONFIG_FILE="/root/SnappierServer/config.json"
COMSKIP_BIN="${COMSKIP_PATH:-/usr/local/bin/comskip}"
COMSKIP_INI_FILE="${COMSKIP_INI:-/usr/local/etc/comskip.ini}"
DELAY="${COMSKIP_RESUME_DELAY:-60}"
DONE_FILE="$RECORDINGS_DIR/.comskip-resume-done"

log(){ printf '[comskip-resume] %s %s\n' "$(date -u +%FT%TZ)" "$*"; }

# Commercial detection is switched on in Snappier's dashboard and saved in config.json.
enabled(){
  [[ "$(jq -r '.enable_comskip // false' "$CONFIG_FILE" 2>/dev/null)" == "true" ]]
}

# Still being written, converted or scanned: leave it to whatever is working on it.
busy(){
  local f="$1" base="${1%.*}" age
  [[ "$f" == *.mkv && -e "${base}.ts" ]] && return 0
  age=$(( $(date +%s) - $(stat -c %Y "$f" 2>/dev/null || echo 0) ))
  (( age < 120 )) && return 0
  ps -eo args= | grep -F -- "$(basename "$base")" | grep -q comskip && return 0
  return 1
}

# True if the running server (SNAPPIER_SERVER_VERSION, set by snappier-select.sh) is BUILT_IN_SINCE or newer.
built_in(){
  local v="${SNAPPIER_SERVER_VERSION:-}"
  [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9]+)?$ ]] || return 1
  [[ "$(printf '%s\n' "$BUILT_IN_SINCE" "$v" | sort -V | head -1)" == "$BUILT_IN_SINCE" ]]
}

# entrypoint.sh asks this first, so it can say in the start-up log which of the two does the job.
[[ "${1:-}" == --built-in ]] && { built_in; exit; }

built_in && { log "Snappier Server $SNAPPIER_SERVER_VERSION finishes interrupted scans itself; nothing to do"; exit 0; }
enabled || { log "commercial detection is off; nothing to do"; exit 0; }
[[ -x "$COMSKIP_BIN" ]] || { log "no Comskip at $COMSKIP_BIN; nothing to do"; exit 0; }
sleep "$DELAY"

found=0
shopt -s nullglob
touch "$DONE_FILE" 2>/dev/null
# Forget recordings that are gone.
if [[ -s "$DONE_FILE" ]]; then
  while IFS= read -r n; do if [[ -e "$RECORDINGS_DIR/$n" ]]; then printf '%s\n' "$n"; fi; done < "$DONE_FILE" > "$DONE_FILE.tmp" \
    && mv -f "$DONE_FILE.tmp" "$DONE_FILE"
fi
for f in "$RECORDINGS_DIR"/*.mkv "$RECORDINGS_DIR"/*.ts "$RECORDINGS_DIR"/*.mp4; do
  base="${f%.*}"
  [[ -e "${base}.txt" && ! -s "${base}.txt" && ! -e "${base}.edl" ]] || continue
  if grep -qxF -- "$(basename "$f")" "$DONE_FILE" 2>/dev/null; then
    continue
  fi
  if busy "$f"; then
    log "skipping $(basename "$f"): it is still being worked on"
    continue
  fi
  found=$((found + 1))
  log "scan was cut short, scanning again: $(basename "$f")"
  started=$(date +%s)
  nice -n 10 "$COMSKIP_BIN" --ini="$COMSKIP_INI_FILE" "$f" >/dev/null 2>&1
  rc=$?
  basename "$f" >> "$DONE_FILE"
  took=$(( $(date +%s) - started ))
  case $rc in
    0) log "done in ${took}s, commercials marked: $(basename "$f")" ;;
    1) log "done in ${took}s, no commercials found: $(basename "$f")" ;;
    *) log "Comskip failed (exit $rc) after ${took}s: $(basename "$f")" ;;
  esac
done
log "finished: $found scan(s) picked up"
