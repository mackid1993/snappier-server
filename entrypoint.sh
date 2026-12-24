#!/bin/bash
# Entrypoint for the Snappier Server image. snappier-select.sh runs it as the server's user
# (PUID:PGID, not root) once the program is installed. It prepares the data folder, starts
# the comskip_resume helper, prints where to reach the server, and then replaces itself with
# the server (exec), so tini's stop signal reaches the server directly. The server's output
# passes through a filter that drops a few kinds of noisy lines before `docker logs`.
# Its output continues the start-up block snappier-select.sh opens, and closes it.
#
# Settings: TZ (default UTC, passed on to the server), SNAPPIER_API_TOKEN (written into
# config.json as api_token, never printed), HOST_IP, HOST_PORT and PUBLIC_BASE_URL (only
# printed), SNAPPIER_SERVER_VERSION (set by snappier-select.sh, shown in the banner).
# STITCH_RECORDINGS (default false): true starts the experimental stitcher. It CAN CORRUPT FILES OR
# DESTROY RECORDINGS even when checks pass, and deletes original pieces after checks. Keep backups. It is NOT
# part of Snappier Server (see the README).
# Test-only overrides (tests/entrypoint.test.sh): ENTRYPOINT_TEST_DATA_DIR,
# ENTRYPOINT_TEST_CONFIG, ENTRYPOINT_TEST_SERVER, ENTRYPOINT_TEST_COMSKIP, ENTRYPOINT_TEST_STITCH,
# ENTRYPOINT_TEST_LIVE_SHIM.

set -euo pipefail

DATA_DIR="${ENTRYPOINT_TEST_DATA_DIR:-/root/SnappierServer}"
CONFIG_FILE="${ENTRYPOINT_TEST_CONFIG:-$DATA_DIR/config.json}"
SERVER_BIN="${ENTRYPOINT_TEST_SERVER:-/opt/SnappierServer/snappier-server-cli}"
COMSKIP_RESUME="${ENTRYPOINT_TEST_COMSKIP:-/opt/scripts/comskip_resume.sh}"
STITCH="${ENTRYPOINT_TEST_STITCH:-/opt/scripts/stitch.sh}"
SERVER_DIR="$(dirname -- "$SERVER_BIN")"
SERVER_PORT=8000
SERVER_HOST=0.0.0.0
HEAP_MB=16384

# The same layout as snappier-select.sh's output. No colors.
RULE="━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
log()     { printf '   %s\n' "$*"; }
item()    { printf '   %-16s %s\n' "$1" "$2"; }
section() { printf '\n %s\n' "$1"; }

# Writes SNAPPIER_API_TOKEN into config.json as api_token. jq gets the token through the
# environment ($ENV), never on a command line. The new file is written next to the old one,
# given its permissions, flushed and moved over it, so a stop halfway never leaves a broken
# config.json. A config.json that is not a JSON object is never replaced: it holds the
# user's providers, logins and paired devices.
apply_api_token(){
  local target dir tmp content kind
  if [[ -z "${SNAPPIER_API_TOKEN:-}" ]]; then
    item "API token:" "not set in .env; Snappier Server keeps its own in config.json"
    return 0
  fi
  export SNAPPIER_API_TOKEN
  # Work on the real file if config.json is a link.
  target="$(readlink -f -- "$CONFIG_FILE" 2>/dev/null)" || target="$CONFIG_FILE"
  if [[ ! -f "$target" ]]; then
    item "API token:" "WARNING: $CONFIG_FILE is missing or not a file; not written"
    return 0
  fi
  if ! content="$(cat -- "$target" 2>/dev/null)"; then
    item "API token:" "WARNING: could not read $CONFIG_FILE; not written"
    return 0
  fi

  if [[ -z "${content//[[:space:]]/}" ]]; then
    kind=empty
  else
    # Exactly one JSON value, and it is an object.
    kind="$(jq -rs 'if length == 1 and (.[0] | type) == "object" then "object" else "other" end' \
              -- "$target" 2>/dev/null)" || kind=other
  fi
  case "$kind" in
    empty) ;;
    object)
      if [[ "$(jq -r '(.api_token | type) == "string" and .api_token == $ENV.SNAPPIER_API_TOKEN' \
                 -- "$target" 2>/dev/null)" == true ]]; then
        item "API token:" "already set in config.json"
        return 0
      fi ;;
    *)
      item "API token:" "WARNING: config.json is not a JSON object (broken JSON?); left as it is, token not written"
      return 0 ;;
  esac

  dir="$(dirname -- "$target")"
  if ! tmp="$(mktemp -- "$dir/.config.json.XXXXXX" 2>/dev/null)"; then
    item "API token:" "WARNING: could not create a temporary file in $dir; not written"
    return 0
  fi
  # A stop while the new file is being prepared removes it; the original is untouched.
  trap 'rm -f -- "$tmp"; exit 143' TERM
  trap 'rm -f -- "$tmp"; exit 130' INT
  if [[ "$kind" == empty ]]; then
    jq -n '{api_token: $ENV.SNAPPIER_API_TOKEN}' > "$tmp" 2>/dev/null || kind=failed
  else
    jq '.api_token = $ENV.SNAPPIER_API_TOKEN' -- "$target" > "$tmp" 2>/dev/null || kind=failed
  fi
  if [[ "$kind" != failed ]] && [[ -s "$tmp" ]] \
     && chmod --reference="$target" -- "$tmp" 2>/dev/null \
     && sync -- "$tmp" 2>/dev/null \
     && mv -f -- "$tmp" "$target" 2>/dev/null; then
    sync -- "$dir" 2>/dev/null || true
    trap - TERM INT
    item "API token:" "written to config.json"
    return 0
  fi
  rm -f -- "$tmp"
  trap - TERM INT
  item "API token:" "WARNING: could not update config.json; left as it is, token not written"
}

# Copies its input to the given file descriptor line by line, dropping health polling and
# three kinds of [Xtream] progress lines. It must never stall the server: it ignores stop
# and broken-pipe signals (the server gets tini's signal and the filter ends at end of
# input), and if grep stops for any reason, cat keeps reading so the pipe never fills.
output_filter(){
  trap '' TERM INT HUP PIPE
  exec 1>&"$1" 2>/dev/null
  LC_ALL=C grep -a --line-buffered -v -E \
    -e 'GET /serverStats ' \
    -e '^\[Xtream\] Fetching from:' \
    -e '^\[Xtream\] Loaded (.* )?categories' \
    -e '^\[Xtream\] Mapped (.* )?channel URLs' || true
  exec cat > /dev/null
}

section "Data and settings"

# The server reads TZ itself; /etc is root's (snappier-select.sh sets it there).
export TZ="${TZ:-UTC}"
if [[ "$TZ" != *..* && -f "/usr/share/zoneinfo/$TZ" ]]; then
  item "Time zone:" "$TZ"
else
  item "Time zone:" "WARNING: unknown time zone '$TZ'; the container default is used"
fi

made=()
for name in Recordings Movies TVSeries logs epg; do
  [[ -d "$DATA_DIR/$name" ]] && continue
  if err="$(mkdir -p -- "$DATA_DIR/$name" 2>&1)"; then
    made+=("$name")
  else
    item "Folders:" "WARNING: could not create $DATA_DIR/$name: ${err:-unknown error}"
  fi
done
item "Data folder:" "$DATA_DIR"
if [[ ${#made[@]} -gt 0 ]]; then
  printf -v list '%s, ' "${made[@]}"
  item "Created:" "${list%, }"
fi

if [[ ! -e "$CONFIG_FILE" && ! -L "$CONFIG_FILE" ]]; then
  if err="$( { printf '{}\n' > "$CONFIG_FILE"; } 2>&1)"; then
    item "config.json:" "created as {} (Snappier Server fills it in)"
  else
    item "config.json:" "WARNING: could not create $CONFIG_FILE: ${err:-unknown error}"
  fi
fi
apply_api_token || true

# EXPERIMENTAL, off unless STITCH_RECORDINGS is true. Not part of Snappier Server. It runs detached
# (setsid); its output goes to the container log and to logs/stitch.log.
case "${STITCH_RECORDINGS:-false}" in
  true|TRUE|True|1|yes|YES|Yes|on|ON|On)
    section "Recording stitcher (EXPERIMENTAL)"
    log "UNSUPPORTED EXPERIMENT. NOT PART OF SNAPPIER SERVER; NOT SUPPORTED by Snappy Code."
    log "Do not contact the Snappier IPTV and Snappier Server development team for stitcher support."
    log "It joins split recordings and DELETES source pieces and associated files after checking the result."
    log "Missing footage from a restart or connection loss cannot be restored; expect gaps and jumps."
    log "WARNING: CAN CORRUPT FILES OR DESTROY RECORDINGS, EVEN WHEN CHECKS PASS."
    log "Verification does not guarantee a valid or playable result. Keep independent backups."
    log "No support or warranty is provided. Use entirely at your own risk."
    if [[ -f "$STITCH" ]]; then
      out="$DATA_DIR/logs/stitch.log"
      if ! { : >> "$out"; } 2>/dev/null; then out=/dev/null; fi
      ( setsid bash "$STITCH" --dir "$DATA_DIR/Recordings" --config "$CONFIG_FILE" 2>&1 < /dev/null | tee -a "$out" & )
      item "Stitcher:" "started in the background (log: $out)"
    else
      item "Stitcher:" "WARNING: $STITCH is missing; not started"
    fi ;;
esac

# A packaged Node.js program; merging large TV guides needs a big heap. Which variable it
# reads depends on how it was packaged, so all three are set.
export PKG_NODE_OPTIONS="--max-old-space-size=$HEAP_MB"
export NODE_OPTIONS="--max-old-space-size=$HEAP_MB"
export UV_V8_OPTIONS="--max-old-space-size=$HEAP_MB"
item "Memory:" "JavaScript heap limit ${HEAP_MB} MB"

if [[ ! -f "$SERVER_BIN" || ! -x "$SERVER_BIN" ]]; then
  log "ERROR: $SERVER_BIN is missing or not executable; contents of $SERVER_DIR:"
  # shellcheck disable=SC2012  # a listing for people to read
  ls -la -- "$SERVER_DIR" 2>&1 | while IFS= read -r line; do log "  $line"; done || true
  exit 1
fi
cd -- "$SERVER_DIR"

section "Helpers in this image"

# REMOVE WHEN STABLE IS 2.0.8-5 OR NEWER (see the top of scripts/comskip_resume.sh for the full list of what goes).
# Snappier Server 2.0.8-5 and newer finish interrupted Comskip scans and wait out provider pauses by themselves. This
# block says so in the log, and starts the comskip_resume helper only on older versions. The helper knows the version
# limit (--built-in). It runs detached in its own session (re-parented to tini, which reaps it), so the entrypoint does
# not wait for it and nothing sent to the entrypoint's group reaches it.
if [[ -f "$COMSKIP_RESUME" && -x "$COMSKIP_RESUME" ]]; then
  if "$COMSKIP_RESUME" --built-in < /dev/null > /dev/null 2>&1; then
    server="Snappier Server ${SNAPPIER_SERVER_VERSION:-}"
    if [[ "${SNAPPIER_VERSION:-}" == [Bb][Ee][Tt][Aa] ]]; then
      item "Beta track:" "$server now does some of this image's work itself:"
    fi
    item "Comskip resume:" "off; $server finishes interrupted scans itself"
    if [[ -n "${SNAPPIER_RECORDING_SILENCE_SECONDS:-}" ]]; then
      item "Recording wait:" "$SNAPPIER_RECORDING_SILENCE_SECONDS seconds from .env, unless one is saved in the dashboard"
    else
      item "Recording wait:" "set by Snappier Server (dashboard: Settings > Recordings)"
    fi
  else
    out="$DATA_DIR/logs/comskip_resume.log"
    if ! { : >> "$out"; } 2>/dev/null; then
      item "Comskip resume:" "WARNING: cannot write $out; the helper's output is discarded"
      out=/dev/null
    fi
    ( setsid "$COMSKIP_RESUME" < /dev/null >> "$out" 2>&1 & )
    item "Comskip resume:" "on; started in the background (log: $out)"
  fi
fi
# END of the block to remove when stable is 2.0.8-5 or newer.

# REMOVE WHEN FIXED: starts the server with the live TV shim (see shims/live_join.js). The shim is checked first; a
# server version it does not fit is started without it.
LIVE_SHIM="${ENTRYPOINT_TEST_LIVE_SHIM:-/opt/shims/live_join.js}"
shim=()
if [[ -f "$LIVE_SHIM" ]]; then
  SERVER_REAL="$(readlink -f -- "$SERVER_BIN")"
  if LIVE_JOIN_SELFTEST=1 PKG_EXECPATH="$SERVER_REAL" timeout 30 "$SERVER_REAL" "$LIVE_SHIM" > /dev/null 2>&1 < /dev/null; then
    export PKG_EXECPATH="$SERVER_REAL"
    SERVER_BIN="$SERVER_REAL"
    shim=("$LIVE_SHIM")
    item "Live TV helper:" "on; temporary, a later image will drop it"
  else
    item "Live TV helper:" "off; not made for this server version"
  fi
fi
# END of the block to remove; also remove ${shim[@]+"${shim[@]}"} from the last command.

# HOST_IP and HOST_PORT are the host side of the published port (from .env), so this is
# only as right as .env; the server always listens on SERVER_PORT inside.
ip="${HOST_IP:-}" port="${HOST_PORT:-8000}"
section "Address"
case "$ip" in
  ''|127.0.0.1|localhost|::1|'[::1]')
    log "Dashboard and app address: http://127.0.0.1:$port"
    log "NOTE: the server can be reached only from this machine (HOST_IP is ${ip:-empty})."
    log "      That is right for a VPS or a reverse proxy on the same machine. If the"
    log "      Snappier IPTV app or another computer cannot connect, set HOST_IP in .env"
    log "      to this machine's LAN IP and run: docker compose up -d" ;;
  0.0.0.0|::|'[::]')
    log "Dashboard and app address: http://<this machine's IP>:$port"
    log "NOTE: the port is open on every address of this machine, public ones included." ;;
  *:*)
    ip="${ip#[}"
    log "Dashboard and app address: http://[${ip%]}]:$port" ;;
  *)
    log "Dashboard and app address: http://$ip:$port" ;;
esac
if [[ -n "${PUBLIC_BASE_URL:-}" ]]; then
  log "Address the app is given (PUBLIC_BASE_URL): $PUBLIC_BASE_URL"
fi
printf '%s\n Starting Snappier Server%s\n' "$RULE" "${SNAPPIER_SERVER_VERSION:+ $SNAPPIER_SERVER_VERSION}"
item "Program:" "$SERVER_BIN"
item "Listening on:" "$SERVER_HOST:$SERVER_PORT inside the container"
printf '%s\n' "$RULE"

# Keep the original stdout and stderr for the filters, send the server's output through
# them, and close the spare descriptors in the server. Each filter gets its own output
# explicitly, so neither holds the other's pipe open.
exec {orig_out}>&1 {orig_err}>&2
exec > >(output_filter "$orig_out") 2> >(output_filter "$orig_err")
exec "$SERVER_BIN" ${shim[@]+"${shim[@]}"} -p "$SERVER_PORT" -h "$SERVER_HOST" \
  --recordings "$DATA_DIR/Recordings" --movies "$DATA_DIR/Movies" --series "$DATA_DIR/TVSeries" \
  "$@" {orig_out}>&- {orig_err}>&-
