#!/usr/bin/env bash
set -euo pipefail

log(){ printf "[entrypoint] %s %s\n" "$(date -u +%FT%TZ)" "$*"; }

# -----------------------------
# Core env (with sane defaults)
# -----------------------------
PORT="${PORT:-8000}"
HOST="${HOST:-0.0.0.0}"
TZ="${TZ:-America/New_York}"

ENABLE_EPG="${ENABLE_EPG:-0}"
EPG_URL="${EPG_URL:-}"
# Support both EPG_URLS_JSON and legacy EPG_URLS
EPG_URLS_JSON="${EPG_URLS_JSON:-${EPG_URLS:-}}"
EPG_INTERVAL_HOURS="${EPG_INTERVAL_HOURS:-${EPG_REFRESH_INTERVAL:-24}}"

ENABLE_REMUX="${ENABLE_REMUX:-0}"
DOWNLOAD_SPEED_LIMIT_MBS="${DOWNLOAD_SPEED_LIMIT_MBS:-0}"
GRACEFUL_SHUTDOWN_TIMEOUT="${GRACEFUL_SHUTDOWN_TIMEOUT:-10}"  # seconds to wait for processes to shutdown gracefully

RECORDINGS_DIR="${RECORDINGS_DIR:-/root/SnappierServer/Recordings}"
MOVIES_DIR="${MOVIES_DIR:-/root/SnappierServer/Movies}"
SERIES_DIR="${SERIES_DIR:-/root/SnappierServer/TVSeries}"

EPG_CACHE="${EPG_CACHE:-/root/SnappierServer/epg/epg_cache.json}"

LOG_ROOT="${LOG_ROOT:-/logs}"

# API token
SNAPPIER_API_TOKEN="${SNAPPIER_API_TOKEN:-}"

# -----------------------------
# Configure timezone dynamically
# -----------------------------
if [ -n "${TZ}" ] && [ -f "/usr/share/zoneinfo/${TZ}" ]; then
  log "Setting timezone to ${TZ}"
  ln -sf "/usr/share/zoneinfo/${TZ}" /etc/localtime
  echo "${TZ}" > /etc/timezone
else
  log "Warning: Invalid or missing TZ=${TZ}, using container default"
fi


# Layout / directories
# -----------------------------
mkdir -p "${LOG_ROOT}" /root/SnappierServer/epg /root/SnappierServer/logs || true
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
  SNAPPIER_API_TOKEN="${SNAPPIER_API_TOKEN}" python3 -c "
import json, os, shutil, sys
path = sys.argv[1]
token = os.environ['SNAPPIER_API_TOKEN']
try:
    with open(path) as f: text = f.read()
    cfg = json.loads(text) if text.strip() else {}
except (OSError, ValueError):
    sys.exit(3)
if not isinstance(cfg, dict):
    sys.exit(3)
if cfg.get('api_token') == token:
    sys.exit(0)
cfg['api_token'] = token
tmp = path + '.tmp'
with open(tmp, 'w') as f:
    json.dump(cfg, f, indent=2)
    f.flush()
    os.fsync(f.fileno())
shutil.copymode(path, tmp)
os.replace(tmp, path)
" "${CONFIG_FILE}" 2>/dev/null
  case $? in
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
log "  ENABLE_EPG=${ENABLE_EPG}  INTERVAL=${EPG_INTERVAL_HOURS}"
if [[ -n "${EPG_URLS_JSON}" ]]; then
  log "  EPG_URLS_JSON: present"
elif [[ -n "${EPG_URL}" ]]; then
  log "  EPG_URL: ${EPG_URL}"
else
  log "  EPG: disabled or no sources"
fi
log "  ENABLE_REMUX=${ENABLE_REMUX}  SPEED_LIMIT=${DOWNLOAD_SPEED_LIMIT_MBS} MB/s"
log "  RECORDINGS=${RECORDINGS_DIR}"
log "  MOVIES=${MOVIES_DIR}"
log "  SERIES=${SERIES_DIR}"
log "==================================="

# -----------------------------
# Helpers: other background jobs
# -----------------------------
start_helpers () {
  # metadata_fixer.py — fixes bare time strings in catch-up .meta.json files
  if [[ -f /opt/scripts/metadata_fixer.py ]]; then
    log "Starting metadata_fixer ..."
    ( exec python3 -u /opt/scripts/metadata_fixer.py >>"${LOG_ROOT}/metadata_fixer.log" 2>&1 ) & echo $! > /tmp/metadata_fixer.pid
  fi

  # [mackid1993] comskip_resume.sh — finishes commercial scans a container stop cut short
  if [[ -x /opt/scripts/comskip_resume.sh ]]; then
    log "Starting comskip_resume ..."
    ( exec /opt/scripts/comskip_resume.sh >>/root/SnappierServer/logs/comskip_resume.log 2>&1 ) &
  fi
}

# -----------------------------
# Build CLI args for snappier
# -----------------------------
build_args () {
  ARGS=( -p "${PORT}" -h "${HOST}" )

  # EPG switches
  if [[ "${ENABLE_EPG,,}" == "1" || "${ENABLE_EPG,,}" == "true" ]]; then
    ARGS+=( -e )
    if [[ -n "${EPG_URLS_JSON}" ]]; then
      ARGS+=( -m "${EPG_URLS_JSON}" )
    elif [[ -n "${EPG_URL}" ]]; then
      ARGS+=( -u "${EPG_URL}" )
    fi
    ARGS+=( -i "${EPG_INTERVAL_HOURS}" )
  fi

  # Remux
  if [[ "${ENABLE_REMUX,,}" == "1" || "${ENABLE_REMUX,,}" == "true" ]]; then
    ARGS+=( -r )
  fi

  # Directories
  ARGS+=( --recordings "${RECORDINGS_DIR}" --movies "${MOVIES_DIR}" --series "${SERIES_DIR}" )
}

# -----------------------------
# Cleanup on stop
# -----------------------------
cleanup () {
  log "shutting down ..."

  # Kill all background processes with graceful shutdown
  for f in /tmp/metadata_fixer.pid; do
    if [[ -f "$f" ]]; then
      local pid=$(cat "$f" 2>/dev/null)
      if [[ -n "$pid" ]]; then
        # Try graceful shutdown first (SIGTERM)
        if kill -0 "$pid" 2>/dev/null; then
          log "Shutting down process $pid gracefully..."
          kill -TERM "$pid" 2>/dev/null || true

          # Wait up to GRACEFUL_SHUTDOWN_TIMEOUT seconds for graceful shutdown
          # to allow remux operations to complete and be logged
          local max_iterations=$((GRACEFUL_SHUTDOWN_TIMEOUT * 2))  # 0.5s per iteration
          local count=0
          while kill -0 "$pid" 2>/dev/null && [[ $count -lt $max_iterations ]]; do
            sleep 0.5
            count=$((count + 1))
          done

          # Force kill if still running
          if kill -0 "$pid" 2>/dev/null; then
            log "Process $pid did not shutdown gracefully, forcing kill..."
            kill -9 "$pid" 2>/dev/null || true
          fi
        fi
      fi
      rm -f "$f"
    fi
  done

  exit 0
}
trap cleanup SIGINT SIGTERM

# -----------------------------
# Boot sequence
# -----------------------------
# 1) Bring up the helper
start_helpers

# 3) Locate binary
SNAPPIER_BIN="/opt/SnappierServer/snappier-server-cli"
if [[ ! -x "${SNAPPIER_BIN}" ]]; then
  # try versioned fallback
  SNAPPIER_BIN="/opt/SnappierServer/snappier-server-cli-v${SNAPPIER_SERVER_VERSION:-}-$(uname -m || echo linux-x64)"
fi
if [[ ! -x "${SNAPPIER_BIN}" ]]; then
  ALT_BIN="/opt/SnappierServer/snappier-server"
  if [[ -x "${ALT_BIN}" ]]; then
    SNAPPIER_BIN="${ALT_BIN}"
  fi
fi
if [[ ! -x "${SNAPPIER_BIN}" ]]; then
  ALT_MATCH="$(find /opt/SnappierServer -maxdepth 1 -type f -name 'snappier-server*' | head -n1)"
  if [[ -n "${ALT_MATCH}" && -x "${ALT_MATCH}" ]]; then
    SNAPPIER_BIN="${ALT_MATCH}"
  fi
fi
if [[ ! -x "${SNAPPIER_BIN}" ]]; then
  log "ERROR: Snappier Server CLI not found in /opt/SnappierServer"
  ls -la /opt/SnappierServer/ || true
  exit 1
fi

# [mackid1993] 3b) A recording that was running when the container stopped carries on after the restart.
# A marker file is written before the server is launched and removed as soon as it answers. If the marker
# is still there at the next start, that start did not finish, and resume_guard.py sets any recording
# whose show is still on to begin again in a few seconds (ffmpeg-wrapper.sh carries on in its file).
# When a start finishes normally the marker is gone and nothing here runs.
START_MARKER="/root/SnappierServer/.start-in-progress"
if [[ -e "${START_MARKER}" && -f /opt/scripts/resume_guard.py ]]; then
  python3 /opt/scripts/resume_guard.py 2>&1 | tee -a /root/SnappierServer/logs/resume_guard.log || true
fi
: > "${START_MARKER}" || true
(
  for _ in $(seq 1 600); do
    if timeout 2 bash -c "echo > /dev/tcp/127.0.0.1/${PORT}" 2>/dev/null; then
      rm -f "${START_MARKER}"
      exit 0
    fi
    sleep 1
  done
) &

# 4) Build args & launch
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
