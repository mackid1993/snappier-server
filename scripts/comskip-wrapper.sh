#!/bin/bash
# TEMPORARY. This file is removed once Snappier Server 2.0.8 is the stable release.
#
# Snappier Server 2.0.8 runs at most two Comskip scans at a time, oldest first and at low priority. This gives
# older versions the same behavior. Credit for that design goes to the developer of Snappier Server. This is an
# independent re-implementation, written from the published changelog; it contains none of Snappier Server's code.
#
# It goes by the version of the server that is running. On 2.0.8 and newer, and on a version it does not know,
# Comskip is started directly and nothing here is used.
#
# Snappier Server calls this as its Comskip (COMSKIP_PATH); the program itself is comskip.real.
set -u
real="${COMSKIP_REAL:-/usr/local/bin/comskip.real}"
dir="${COMSKIP_SLOTS:-/tmp/comskip-slots}"

# SNAPPIER_SERVER_VERSION is set by snappier-select.sh to the build it installed.
version="${SNAPPIER_SERVER_VERSION:-}"
release="${version%%-*}"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9]+)?$ || "$release" == 2.0.8 ||
      "$(printf '%s\n' 2.0.8 "$release" | sort -V | head -1)" == 2.0.8 ]]; then
  exec "$real" "$@"
fi

# One caller at a time stands at the front and takes whichever of the two places is free first. Both locks are
# held by open files, so they are given back when a scan ends, however it ends.
if mkdir -p "$dir" && exec 8> "$dir/line" && flock 8; then
  until { exec 9> "$dir/1" && flock -n 9; } || { exec 9> "$dir/2" && flock -n 9; }; do sleep 2; done
  exec 8>&-
fi

# exec: a stop from the server reaches Comskip itself, and its exit code goes straight back.
exec nice -n 10 ionice -t -c 3 "$real" "$@"
