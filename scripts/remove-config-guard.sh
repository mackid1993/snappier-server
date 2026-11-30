#!/usr/bin/env bash
# remove-config-guard.sh: takes the config guard out of this repository.
#
# The guard (scripts/config_guard.py) keeps copies of config.json and puts the settings back when they are
# all emptied at once. It is a stopgap. When it is no longer needed, run this from a clone:
#
#     bash scripts/remove-config-guard.sh
#     git add -A && git commit        # then push, and run the "docker-build" workflow for a new image
#
# What it changes:
#   scripts/config_guard.py   deleted
#   entrypoint.sh             the two marked blocks (the check before start, the background start)
#   Dockerfile                the script's name in the COPY line
#   README.md                 the marked paragraph in "Your files" and the marked line in the file list
#   this script               deleted
#
# Nothing in a user's data folder is touched: the copies in config-backups/ stay where they are and can be
# deleted by hand. The script checks its own work and changes nothing if the repository does not look as
# expected.
set -euo pipefail
cd "$(dirname "$0")/.."

need(){ grep -q -- "$2" "$1" || { echo "expected to find \"$2\" in $1; nothing was changed" >&2; exit 1; }; }
[[ -f scripts/config_guard.py ]] || { echo "scripts/config_guard.py is not here; the guard is already gone" >&2; exit 1; }
need entrypoint.sh '# >>> config guard'
need entrypoint.sh '# <<< config guard'
need Dockerfile ' scripts/config_guard.py'
need README.md '<!-- config-guard:start -->'
need README.md '<!-- config-guard:end -->'
[[ "$(grep -c '>>> config guard' entrypoint.sh)" == "$(grep -c '<<< config guard' entrypoint.sh)" ]] || { echo "unbalanced markers in entrypoint.sh; nothing was changed" >&2; exit 1; }
[[ "$(grep -c 'config-guard:start' README.md)" == "$(grep -c 'config-guard:end' README.md)" ]] || { echo "unbalanced markers in README.md; nothing was changed" >&2; exit 1; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
sed '/# >>> config guard/,/# <<< config guard/d' entrypoint.sh > "$tmp/entrypoint.sh"
sed 's# scripts/config_guard.py##' Dockerfile > "$tmp/Dockerfile"
sed '/<!-- config-guard:start -->/,/<!-- config-guard:end -->/d' README.md > "$tmp/README.md"

bash -n "$tmp/entrypoint.sh"
for f in entrypoint.sh Dockerfile README.md; do
  if grep -q -i 'config.guard' "$tmp/$f"; then echo "the guard is still mentioned in $f after the edit; nothing was changed" >&2; exit 1; fi
done

cat "$tmp/entrypoint.sh" > entrypoint.sh
cat "$tmp/Dockerfile" > Dockerfile
cat "$tmp/README.md" > README.md
rm -f scripts/config_guard.py
rm -f scripts/remove-config-guard.sh

echo "The config guard is removed. Changed: entrypoint.sh, Dockerfile, README.md; deleted: scripts/config_guard.py and this script."
echo "Next: git add -A && git commit, push, then run the docker-build workflow to publish an image without it."
