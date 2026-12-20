#!/bin/bash
# Installs the Snappier Server CLI chosen by SNAPPIER_VERSION at container
# start, then hands off to the stock entrypoint unchanged.
#
#   SNAPPIER_VERSION=stable    latest stable release (default; "latest" works too)
#   SNAPPIER_VERSION=beta      latest beta
#   SNAPPIER_VERSION=2.0.8-2   that exact release (stable or beta; 2.0.7 or newer)
#
# Downloads come from snappierserver.app and are verified with the publisher's
# minisign key before use. Builds are cached under the appdata mount, so a
# restart without a new release downloads nothing. If the site can't be
# reached, the last verified build is used.

REQ="${SNAPPIER_VERSION:-stable}"
SITE="https://snappierserver.app"
PUBKEY="RWTX5W4+F8l4vXGixpj7+eZtv1u4zxGZRdOMcxMzuQowFbYKm51XfcW0"
CACHE="/root/SnappierServer/.snappier-cli"
DEST="/opt/SnappierServer"
STOCK_ENTRYPOINT="/usr/local/bin/entrypoint.sh"

log() { echo "[snappier-select] $*" >&2; }

# [mackid1993] The server runs as PUID:PGID (default 99:100, Unraid's nobody:users), not root. As
# root, this part creates that user, gives it the GPU's device groups, hands it the data folder once,
# then runs the rest of this script as that user.
if [ "$(id -u)" = 0 ]; then
  PUID="${PUID:-99}"; PGID="${PGID:-100}"
  groupadd -o -g "$PGID" snappier 2>/dev/null || groupmod -o -g "$PGID" snappier 2>/dev/null || true
  if getent passwd snappier >/dev/null; then
    usermod -o -u "$PUID" -g "$PGID" snappier >/dev/null 2>&1 || true
  else
    useradd -o -u "$PUID" -g "$PGID" -d /root -M -s /bin/bash snappier >/dev/null 2>&1
  fi
  # Intel and AMD: join whichever group owns the render nodes (video, render, or a host GID).
  for node in /dev/dri/renderD* /dev/dri/card*; do
    [ -e "$node" ] || continue
    gid="$(stat -c %g "$node")"; [ "$gid" = 0 ] && continue
    grp="$(getent group "$gid" | cut -d: -f1)"
    [ -n "$grp" ] || { grp="gpu$gid"; groupadd -o -g "$gid" "$grp" 2>/dev/null || true; }
    usermod -aG "$grp" snappier 2>/dev/null || true
  done
  # NVIDIA: the toolkit's device nodes are usually open to all; join video in case they are not.
  [ -e /dev/nvidia0 ] && usermod -aG video snappier 2>/dev/null || true
  # Time zone, which only root can set.
  TZ="${TZ:-UTC}"
  if [ -f "/usr/share/zoneinfo/$TZ" ]; then ln -sf "/usr/share/zoneinfo/$TZ" /etc/localtime; echo "$TZ" > /etc/timezone; fi
  # The data folder: an install that ran as root (or as another user) is handed over once.
  DATA=/root/SnappierServer
  mkdir -p "$DATA"
  if [ "$(stat -c %u:%g "$DATA")" != "$PUID:$PGID" ]; then
    log "giving $DATA to $PUID:$PGID (once, after a change of PUID/PGID or an update from a root image)"
    chown -R "$PUID:$PGID" "$DATA"
  fi
  mkdir -p "$DEST" && chown -R "$PUID:$PGID" "$DEST"
  log "running as snappier ($PUID:$PGID, groups: $(id -Gn snappier | tr ' ' ','))"
  exec gosu snappier "$0" "$@"
fi
# Default 0000 so recordings can be deleted over SMB (same as the Channels DVR image).
umask "${UMASK:-0000}"

case "$(uname -m)" in
  aarch64|arm64) ARCH="linux-arm64" ;;
  x86_64|amd64)  ARCH="linux-x64" ;;
  *) log "unsupported architecture $(uname -m)"; exit 1 ;;
esac

case "$REQ" in
  stable|latest) MODE="stable" ;;
  beta)          MODE="beta" ;;
  [0-9]*)        MODE="pinned" ;;
  *) log "SNAPPIER_VERSION must be stable, beta or a release like 2.0.8-2 (got '$REQ')"; exit 1 ;;
esac

# Prints "<version> <zip url>" for the requested build, or fails.
resolve() {
  local v base
  case "$MODE" in
    pinned)
      for base in files betaFiles; do
        if curl -fsI -m 20 "$SITE/$base/v$REQ/snappier-server-cli-v$REQ-$ARCH.zip" >/dev/null; then
          echo "$REQ $SITE/$base/v$REQ/snappier-server-cli-v$REQ-$ARCH.zip"
          return 0
        fi
      done
      return 1 ;;
    beta)
      v="$(curl -fsSL -m 30 "$SITE/betaFiles/" | grep -oE "cli: *'[0-9][^']*'" | head -n1 | grep -oE "[0-9][^']*")"
      [ -n "$v" ] || return 1
      echo "$v $SITE/betaFiles/v$v/snappier-server-cli-v$v-$ARCH.zip" ;;
    stable)
      curl -fsSL -m 30 "$SITE/latest.json" | jq -er --arg os "${ARCH%%-*}" --arg arch "${ARCH#*-}" \
        '"\(.version) \(.cli[$os][$arch].url)"' ;;
  esac
}

# Downloads, verifies and unpacks one build into the cache. Prints its folder.
fetch() {
  local ver="$1" url="$2" dir="$CACHE/$1-$ARCH" tmp
  if [ -x "$dir/snappier-server-cli-v$ver-$ARCH" ]; then
    echo "$dir"; return 0
  fi
  tmp="$(mktemp -d)"
  log "downloading $ver ($ARCH)"
  if ! curl -fsSL -m 600 -o "$tmp/cli.zip" "$url" ||
     ! curl -fsSL -m 60 -o "$tmp/cli.zip.minisig" "$url.minisig"; then
    log "download failed"; rm -rf "$tmp"; return 1
  fi
  if ! minisign -Vm "$tmp/cli.zip" -x "$tmp/cli.zip.minisig" -P "$PUBKEY" -q; then
    log "SIGNATURE CHECK FAILED for $ver, not using it"; rm -rf "$tmp"; return 1
  fi
  log "signature verified for $ver"
  mkdir -p "$tmp/x" && unzip -q -o "$tmp/cli.zip" -d "$tmp/x" &&
    [ -f "$tmp/x/snappier-server-cli-v$ver-$ARCH" ] || { log "unexpected archive layout"; rm -rf "$tmp"; return 1; }
  # Same permissions step as the upstream image's build.
  find "$tmp/x" -maxdepth 2 -type f \( -name "*.sh" -o -name "snappier*" -o -name "*.bin" -o -name "wireproxy" \) -exec chmod +x {} +
  mkdir -p "$CACHE" && rm -rf "$dir" && mv "$tmp/x" "$dir"
  rm -rf "$tmp"
  echo "$dir"
}

# Puts one cached build where the stock entrypoint expects it, laid out the
# way the upstream image unpacks it at build time.
install_build() {
  local ver="$1" dir="$2"
  cp -af "$dir/." "$DEST/"
  ln -sfn "snappier-server-cli-v$ver-$ARCH" "$DEST/snappier-server-cli"
  {
    echo "version=$ver"
    echo "arch=$ARCH"
    echo "built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "requested=$REQ"
  } > "$DEST/.artifact_info"
  echo "$ver $dir" > "$CACHE/current"
  export SNAPPIER_SERVER_VERSION="$ver"
  log "running Snappier Server $ver (SNAPPIER_VERSION=$REQ)"
}

# [mackid1993] This image needs Snappier Server 2.0.7 or newer (see README).
too_old() {
  case "$1" in
    0.*|1.*|2.0.[0-6]-*|2.0.[0-6]) return 0 ;;
  esac
  return 1
}

use_last() {
  local ver dir
  if [ -s "$CACHE/current" ]; then
    read -r ver dir < "$CACHE/current"
    if [ -x "$dir/snappier-server-cli-v$ver-$ARCH" ]; then
      log "$1, using last verified build"
      install_build "$ver" "$dir"; return 0
    fi
  fi
  log "$1 and no verified build is cached; cannot start (will retry on restart)"
  exit 1
}

mkdir -p "$CACHE"
if RES="$(resolve)" && [ -n "$RES" ]; then
  read -r VER URL <<<"$RES"
  # The version names folders and files, so only a plain release number is accepted.
  if ! [[ "$VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9]+)?$ ]]; then
    use_last "unexpected version string from $SITE"
  elif too_old "$VER"; then
    log "ERROR: Snappier Server $VER is older than 2.0.7, which this image needs; set SNAPPIER_VERSION to stable, beta or 2.0.7 or newer"
    exit 1
  elif DIR="$(fetch "$VER" "$URL")"; then
    install_build "$VER" "$DIR"
  else
    use_last "could not get $VER"
  fi
else
  use_last "could not reach $SITE for SNAPPIER_VERSION=$REQ"
fi

# Keep the three newest cached builds.
ls -1dt "$CACHE"/*-"$ARCH" 2>/dev/null | tail -n +4 | xargs -r rm -rf

exec "$STOCK_ENTRYPOINT" "$@"
