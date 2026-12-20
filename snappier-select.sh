#!/bin/bash
# Installs the Snappier Server CLI chosen by SNAPPIER_VERSION at container
# start, then starts entrypoint.sh.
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

# Start-up output: one block for `docker logs` that entrypoint.sh continues and closes.
# No colors. Everything goes to stderr, since fetch's stdout is captured by the caller.
RULE="━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
log()     { printf '   %s\n' "$*" >&2; }
item()    { printf '   %-16s %s\n' "$1" "$2" >&2; }
section() { printf '\n %s\n' "$1" >&2; }

# [mackid1993] The server runs as PUID:PGID (default 1000:1000, the first user on most Linux systems), not root. As
# root, this part creates that user, gives it the GPU's device groups, fixes ownership of the data folder,
# then runs the rest of this script as that user.
# The banner is printed once, not again after gosu.
if [ -z "${SNAPPIER_BANNER_SHOWN:-}" ]; then
  export SNAPPIER_BANNER_SHOWN=1
  printf '%s\n Snappier Server (community Docker image)\n' "$RULE" >&2
  image="$(head -n1 /usr/share/doc/snappier-server/IMAGE_VERSION 2>/dev/null)"
  [ -n "$image" ] && item "Image:" "$image"
  item "Started:" "$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
  printf '%s\n' "$RULE" >&2
  section "User and permissions"
  if [ "$(id -u)" != 0 ]; then
    # Started directly as a non-root user (compose `user:`): the root part below cannot run.
    item "Running as:" "$(id -u):$(id -g), as the container was started (ownership not checked)"
    item "Groups:" "$(id -Gn | tr ' ' ',')"
  fi
fi
# SNAPPIER_DROPPED marks the second pass after gosu. Without it, PUID=0 (root) would make
# gosu start this script as root again and the root part would repeat forever.
if [ "$(id -u)" = 0 ] && [ -z "${SNAPPIER_DROPPED:-}" ]; then
  PUID="${PUID:-1000}"; PGID="${PGID:-1000}"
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
  item "Running as:" "snappier, $PUID:$PGID (PUID:PGID)"
  item "Groups:" "$(id -Gn snappier | tr ' ' ',')"
  gpus="$(ls -1 /dev/dri/renderD* /dev/nvidia[0-9]* 2>/dev/null | tr '\n' ' ')"
  item "GPU devices:" "${gpus:-none passed in (encodes and Comskip run on the CPU)}"
  # Time zone, which only root can set.
  TZ="${TZ:-UTC}"
  if [ -f "/usr/share/zoneinfo/$TZ" ]; then ln -sf "/usr/share/zoneinfo/$TZ" /etc/localtime; echo "$TZ" > /etc/timezone; fi
  # Permissions check on every start (as in the Channels DVR image): anything in the data folder
  # or the install folder not owned by PUID:PGID is fixed, whatever left it that way (an update from
  # the root image, a PUID/PGID change, a file written with docker exec as root). Only the files
  # that are wrong are touched, so a correct folder costs a quick scan.
  DATA=/root/SnappierServer
  mkdir -p "$DATA" "$DEST"
  fixed=0
  for dir in "$DATA" "$DEST"; do
    n="$(find "$dir" \( ! -user "$PUID" -o ! -group "$PGID" \) -print 2>/dev/null | wc -l)"
    if [ "$n" -gt 0 ]; then
      fixed=$((fixed + n))
      find "$dir" \( ! -user "$PUID" -o ! -group "$PGID" \) -exec chown -h "$PUID:$PGID" {} + 2>/dev/null || true
    fi
  done
  if [ "$fixed" -gt 0 ]; then
    # chown can fail without a message here (an NFS export with root_squash, an SMB mount,
    # a Proxmox LXC without an idmap), so count again rather than claim success.
    left=0
    for dir in "$DATA" "$DEST"; do
      left=$((left + $(find "$dir" \( ! -user "$PUID" -o ! -group "$PGID" \) -print 2>/dev/null | wc -l)))
    done
    if [ "$left" -eq 0 ]; then
      item "Ownership:" "$fixed item(s) fixed, now owned by $PUID:$PGID"
    else
      item "Ownership:" "WARNING: $left of $fixed item(s) could not be given to $PUID:$PGID (NFS or SMB mount? see PUID in .env)"
    fi
  else
    item "Ownership:" "all correct ($PUID:$PGID)"
  fi
  # Write test as the server's user.
  for dir in "$DATA" "$DATA/Recordings" "$DATA/logs"; do
    [ -d "$dir" ] || continue
    if gosu snappier sh -c 'touch "$1/.write_test" && rm -f "$1/.write_test"' _ "$dir" 2>/dev/null; then
      item "Write test:" "OK      $dir"
    else
      item "Write test:" "FAILED  $dir: $PUID:$PGID cannot write here (check PUID/PGID and the host folder's permissions)"
    fi
  done
  export SNAPPIER_DROPPED=1
  exec gosu snappier "$0" "$@"
fi
# Default 0000 so recordings can be deleted over SMB (same as the Channels DVR image).
umask "${UMASK:-0000}"

case "$(uname -m)" in
  aarch64|arm64) ARCH="linux-arm64" ;;
  x86_64|amd64)  ARCH="linux-x64" ;;
  *) log "ERROR: unsupported architecture $(uname -m)"; exit 1 ;;
esac

section "Snappier Server version"
case "$REQ" in
  stable|latest) MODE="stable"; item "Channel:" "stable, released builds (SNAPPIER_VERSION=$REQ)" ;;
  beta)          MODE="beta";   item "Channel:" "beta, test builds that come out first (SNAPPIER_VERSION=beta)" ;;
  [0-9]*)        MODE="pinned"; item "Channel:" "pinned to release $REQ (SNAPPIER_VERSION=$REQ)" ;;
  *) log "ERROR: SNAPPIER_VERSION must be stable, beta or a release like 2.0.8-2 (got '$REQ')"; exit 1 ;;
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
  if ! curl -fsSL -m 600 -o "$tmp/cli.zip" "$url" ||
     ! curl -fsSL -m 60 -o "$tmp/cli.zip.minisig" "$url.minisig"; then
    item "Status:" "Download of $ver ($ARCH) failed"; rm -rf "$tmp"; return 1
  fi
  if ! minisign -Vm "$tmp/cli.zip" -x "$tmp/cli.zip.minisig" -P "$PUBKEY" -q; then
    item "Status:" "SIGNATURE CHECK FAILED for $ver, not using it"; rm -rf "$tmp"; return 1
  fi
  mkdir -p "$tmp/x" && unzip -q -o "$tmp/cli.zip" -d "$tmp/x" &&
    [ -f "$tmp/x/snappier-server-cli-v$ver-$ARCH" ] || { item "Status:" "Unexpected archive layout in $ver, not using it"; rm -rf "$tmp"; return 1; }
  item "Status:" "Downloaded and signature verified"
  # The release zip does not keep the executable bit on its programs.
  find "$tmp/x" -maxdepth 2 -type f \( -name "*.sh" -o -name "snappier*" -o -name "*.bin" -o -name "wireproxy" \) -exec chmod +x {} +
  mkdir -p "$CACHE" && rm -rf "$dir" && mv "$tmp/x" "$dir"
  rm -rf "$tmp"
  echo "$dir"
}

# Puts one cached build in /opt/SnappierServer, where entrypoint.sh starts it.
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
      item "Status:" "$1, starting the last verified build $ver"
      install_build "$ver" "$dir"; return 0
    fi
  fi
  item "Status:" "$1, and no verified build is cached; cannot start (retried at the next start)"
  exit 1
}

mkdir -p "$CACHE"
INSTALLED=""
[ -s "$CACHE/current" ] && read -r INSTALLED _ < "$CACHE/current"
item "Installed:" "${INSTALLED:-none yet (first start)}"
# curl's error text is kept aside and shown as one indented line if the site fails.
SITE_ERR="$(mktemp)"
RES="$(resolve 2>"$SITE_ERR")" || RES=""
SITE_MSG="$(tail -n 1 "$SITE_ERR" 2>/dev/null)"; rm -f "$SITE_ERR"
if [ -n "$RES" ]; then
  read -r VER URL <<<"$RES"
  # The version names folders and files, so only a plain release number is accepted.
  if ! [[ "$VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9]+)?$ ]]; then
    item "Newest:" "unknown (unexpected answer from $SITE)"
    use_last "Unexpected version string from $SITE"
  elif too_old "$VER"; then
    [ "$MODE" = pinned ] || item "Newest:" "$VER"
    item "Status:" "ERROR: Snappier Server $VER is older than 2.0.7, which this image needs; set SNAPPIER_VERSION to stable, beta or 2.0.7 or newer"
    exit 1
  else
    [ "$MODE" = pinned ] || item "Newest:" "$VER"
    if [ -x "$CACHE/$VER-$ARCH/snappier-server-cli-v$VER-$ARCH" ]; then
      if [ "$MODE" = pinned ]; then item "Status:" "Pinned to $VER"
      elif [ "$VER" = "$INSTALLED" ]; then item "Status:" "Up to date"
      else item "Status:" "Switching to $VER (downloaded and verified earlier)"
      fi
    elif [ "$MODE" = pinned ]; then
      item "Status:" "Pinned to $VER, downloading"
    else
      item "Status:" "New version $VER found, downloading"
    fi
    if DIR="$(fetch "$VER" "$URL")"; then
      install_build "$VER" "$DIR"
    else
      use_last "Could not get $VER"
    fi
  fi
else
  item "Newest:" "unknown"
  [ -n "$SITE_MSG" ] && item "Site error:" "$SITE_MSG"
  if [ "$MODE" = pinned ]; then
    use_last "Site unreachable or release $REQ not found"
  else
    use_last "Site unreachable"
  fi
fi
# The release notes of every release, beta ones marked "(beta)".
item "Changelog:" "$SITE/CHANGELOG.md"

# Keep the three newest cached builds.
ls -1dt "$CACHE"/*-"$ARCH" 2>/dev/null | tail -n +4 | xargs -r rm -rf

exec "$STOCK_ENTRYPOINT" "$@"
