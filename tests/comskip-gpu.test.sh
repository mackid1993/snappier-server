#!/bin/bash
# [mackid1993/snappier-server] Regression test for Comskip's GPU decoding. Runs the Comskip wrapper against
# stand-ins with each vendor forced through SNAPPIER_GPU, and fails the image build unless Comskip decodes with
# --qsv on Intel and --cuvid on NVIDIA (CPU on AMD), a failed GPU run is repeated on the CPU, and a stop is passed on.
#
# Usage: comskip-gpu.test.sh [comskip wrapper]

set -u
CSW="${1:-/usr/local/bin/comskip}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fail() { echo "comskip-gpu test FAILED: $*" >&2; exit 1; }
has()  { [[ " $1 " == *" $2 "* ]] || fail "$3: expected '$2' in: $1"; }
hasnt(){ [[ " $1 " != *" $2 "* ]] || fail "$3: did not expect '$2' in: $1"; }

printf '#!/bin/bash\necho "$*" > "%s/cs"\nexit 0\n' "$WORK" > "$WORK/fake-cs"
chmod +x "$WORK/fake-cs"
cs() { : > "$WORK/cs"; SNAPPIER_GPU="$1" SNAPPIER_GPU_NODE=/dev/dri/renderD128 COMSKIP_REAL="$WORK/fake-cs" \
       "$CSW" --ini=x a.mkv > /dev/null 2>&1; cat "$WORK/cs"; }
c=$(cs intel);  has "$c" "--qsv --hwassist" "comskip intel (Quick Sync)"
c=$(cs nvidia); has "$c" "--cuvid --hwassist" "comskip nvidia (NVDEC)"
c=$(cs amd);    hasnt "$c" "--hwassist" "comskip amd (CPU)"
c=$(cs none);   hasnt "$c" "--hwassist" "comskip none (CPU)"

# A failed GPU run is repeated on the CPU.
printf '#!/bin/bash\necho "$*" >> "%s/csr"\ncase " $* " in *" --qsv "*) exit 255 ;; esac\nexit 0\n' "$WORK" > "$WORK/fail-cs"
chmod +x "$WORK/fail-cs"; : > "$WORK/csr"
SNAPPIER_GPU=intel COMSKIP_REAL="$WORK/fail-cs" "$CSW" --ini=x r.mkv > /dev/null 2>&1; rc=$?
[[ $rc -eq 0 && $(wc -l < "$WORK/csr") -eq 2 ]] && ! tail -1 "$WORK/csr" | grep -q -- --qsv || fail "a failed GPU run was not repeated on the CPU: $(cat "$WORK/csr")"

# A stopped Comskip wrapper takes its Comskip with it.
printf '#!/bin/bash\nsleep 30\n' > "$WORK/slow-cs"; chmod +x "$WORK/slow-cs"
SNAPPIER_GPU=none COMSKIP_REAL="$WORK/slow-cs" "$CSW" --ini=x stop-test.mkv > /dev/null 2>&1 &
wp=$!; sleep 1
kill -TERM "$wp"; wait "$wp" 2>/dev/null; sleep 1
if pgrep -f "slow-cs.*stop-test.mkv" > /dev/null; then pkill -f "slow-cs.*stop-test.mkv"; fail "comskip kept running after its wrapper was stopped"; fi

echo "comskip-gpu test passed: Quick Sync and NVDEC with CPU retry, CPU on AMD and without a GPU, stop passed on"
