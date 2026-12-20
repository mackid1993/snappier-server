#!/usr/bin/env bash
set -euo pipefail

log(){ printf "[entrypoint] %s %s\n" "$(date -u +%FT%TZ)" "$*"; }

# -----------------------------
# Fixed values and the two settings read from the environment
# -----------------------------
# [mackid1993] The port inside the container, the folders and the wait at shutdown are the same for
# everyone, so they are fixed here. HOST_PORT in .env chooses the port on your network.
PORT=8000
HOST=0.0.0.0
TZ="${TZ:-UTC}"


DATA_ROOT="/root/SnappierServer"
RECORDINGS_DIR="${DATA_ROOT}/Recordings"
MOVIES_DIR="${DATA_ROOT}/Movies"
SERIES_DIR="${DATA_ROOT}/TVSeries"
# [mackid1993] Helper logs go to logs/ in the data folder, next to the server's own, so they are still
# there after the container is re-created.
LOG_ROOT="${DATA_ROOT}/logs"

# API token
SNAPPIER_API_TOKEN="${SNAPPIER_API_TOKEN:-}"

# -----------------------------
# Configure timezone dynamically
# -----------------------------
# [mackid1993] /etc/localtime is set by snappier-select.sh while it is still root; TZ itself is
# passed on to the server, which reads it directly.
if [ -n "${TZ}" ] && [ -f "/usr/share/zoneinfo/${TZ}" ]; then
  log "Time zone ${TZ}"
else
  log "Warning: Invalid or missing TZ=${TZ}, using container default"
fi


# Layout / directories
# -----------------------------
mkdir -p "${LOG_ROOT}" "${DATA_ROOT}/epg" || true
mkdir -p "${RECORDINGS_DIR}" "${MOVIES_DIR}" "${SERIES_DIR}" || true

# -----------------------------
# Persist API token into config.json
# -----------------------------
CONFIG_FILE="/root/SnappierServer/config.json"
if [[ ! -f "${CONFIG_FILE}" ]]; then
  echo '{}' > "${CONFIG_FILE}"
fi
if [[ -n "${SNAPPIER_API_TOKEN}" ]]; then
  # [mackid1993] A config.json that cannot be read as JSON is left exactly as it is: writing a fresh file with only the
  # token in its place would throw away every provider, playlist login and paired device in it. The new
  # file is written beside the old one and moved over it, so a stop in the middle cannot leave half a file.
  rc=0
  if ! cfg_old="$(jq -e 'if type == "object" then . else error end' "${CONFIG_FILE}" 2>/dev/null)"; then
    if [[ -s "${CONFIG_FILE}" ]] && grep -q '[^[:space:]]' "${CONFIG_FILE}"; then rc=3; else cfg_old='{}'; fi
  fi
  if [[ $rc -eq 0 && "$(jq -r '.api_token // empty' <<<"${cfg_old}")" != "${SNAPPIER_API_TOKEN}" ]]; then
    if jq --arg t "${SNAPPIER_API_TOKEN}" '.api_token = $t' <<<"${cfg_old}" > "${CONFIG_FILE}.tmp"; then
      chmod --reference="${CONFIG_FILE}" "${CONFIG_FILE}.tmp" 2>/dev/null || true
      sync "${CONFIG_FILE}.tmp" 2>/dev/null || true
      mv -f "${CONFIG_FILE}.tmp" "${CONFIG_FILE}" || rc=1
    else
      rc=1; rm -f "${CONFIG_FILE}.tmp"
    fi
  fi
  case $rc in
    0) log "API token is in config.json" ;;
    3) log "WARN: config.json is not valid JSON; it was left untouched and the API token was not written" ;;
    *) log "WARN: failed to write API token" ;;
  esac
fi

# -----------------------------
# Pretty banner
# -----------------------------
log "==================================="
log "Snappier starting with:"
log "  PORT=${PORT}  HOST=${HOST}  TZ=${TZ}"
log "  RECORDINGS=${RECORDINGS_DIR}"
log "  MOVIES=${MOVIES_DIR}"
log "  SERIES=${SERIES_DIR}"
log "==================================="

# -----------------------------
# Helpers: other background jobs
# -----------------------------
start_helpers () {
  # [mackid1993] comskip_resume.sh — finishes commercial scans a container stop cut short
  if [[ -x /opt/scripts/comskip_resume.sh ]]; then
    log "Starting comskip_resume ..."
    ( exec /opt/scripts/comskip_resume.sh >>"${LOG_ROOT}/comskip_resume.log" 2>&1 ) &
  fi
}

# -----------------------------
# Build CLI args for snappier
# -----------------------------
build_args () {
  ARGS=( -p "${PORT}" -h "${HOST}" )

  # Directories
  ARGS+=( --recordings "${RECORDINGS_DIR}" --movies "${MOVIES_DIR}" --series "${SERIES_DIR}" )
}

# -----------------------------
# Cleanup on stop
# -----------------------------
cleanup () {
  log "shutting down ..."

  exit 0
}
trap cleanup SIGINT SIGTERM

# -----------------------------
# Boot sequence
# -----------------------------
# 1) Bring up the helpers
start_helpers

# 2) The server program, where snappier-select.sh installed it
SNAPPIER_BIN="/opt/SnappierServer/snappier-server-cli"
if [[ ! -x "${SNAPPIER_BIN}" ]]; then
  log "ERROR: Snappier Server CLI not found in /opt/SnappierServer"
  ls -la /opt/SnappierServer/ || true
  exit 1
fi

# 3) Build args & launch
build_args

# Increase Node.js heap size to 16GB for EPG processing to prevent OOM crashes
# when merging large EPG datasets from multiple sources (1M+ programmes)
# PKG_NODE_OPTIONS works with pkg-compiled binaries (pkg v5.8+)
# NODE_OPTIONS/UV_V8_OPTIONS are fallbacks for non-pkg Node.js binaries
export PKG_NODE_OPTIONS="--max-old-space-size=16384"
export NODE_OPTIONS="--max-old-space-size=16384"
export UV_V8_OPTIONS="--max-old-space-size=16384"

log "Launching: ${SNAPPIER_BIN} ${ARGS[*]}"
cd /opt/SnappierServer

# Filter noisy lines from container stdout to keep docker logs clean:
# - /serverStats health checks
# - Per-provider [Xtream] fetch lines (keep only the Total: summary)
FILTER_PIPE="/tmp/snappier_stdout"
mkfifo "$FILTER_PIPE" 2>/dev/null || true
grep --line-buffered -vE 'GET /serverStats |^\[Xtream\] (Fetching from:|Loaded .* categories|Mapped .* channel URLs)' < "$FILTER_PIPE" &
exec "${SNAPPIER_BIN}" "${ARGS[@]}" > "$FILTER_PIPE" 2>&1
