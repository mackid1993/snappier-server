# [mackid1993/snappier-server] Which GPU the container was given, for entrypoint.sh and the
# Comskip wrapper (sourced by both). The split they apply:
#   Intel:  video encodes on VA-API; Comskip decodes with Quick Sync
#   AMD:    video encodes on VA-API; Comskip on the CPU
#   NVIDIA: NVENC for video encodes, NVDEC for Comskip
# SNAPPIER_GPU=intel|amd|nvidia|none overrides the detection (and is how the
# build tests exercise each vendor).

gpu_vendor() {
  local node vendor
  case "${SNAPPIER_GPU:-}" in
    intel|amd|nvidia|none) echo "$SNAPPIER_GPU"; return ;;
  esac
  if [[ -e /dev/nvidia0 ]] && grep -q 'libcuda\.so' < <(ldconfig -p 2>/dev/null); then
    echo nvidia; return
  fi
  for node in /dev/dri/renderD*; do
    [[ -e "$node" ]] || continue
    vendor="$(cat "/sys/class/drm/${node##*/}/device/vendor" 2>/dev/null || true)"
    case "$vendor" in
      0x8086) echo intel; return ;;
      0x1002) echo amd; return ;;
    esac
  done
  echo none
}

# The render node VA-API and Quick Sync use: the first one belonging to the
# detected Intel or AMD GPU, so a host that also passes in another GPU's node
# (an NVIDIA card's, say) does not get the wrong one.
gpu_node() {
  local node want="" first=""
  [[ -n "${SNAPPIER_GPU_NODE:-}" ]] && { echo "$SNAPPIER_GPU_NODE"; return; }
  case "$(gpu_vendor)" in
    intel) want=0x8086 ;;
    amd)   want=0x1002 ;;
  esac
  for node in /dev/dri/renderD*; do
    [[ -e "$node" ]] || continue
    [[ -n "$first" ]] || first="$node"
    if [[ -n "$want" && "$(cat "/sys/class/drm/${node##*/}/device/vendor" 2>/dev/null || true)" == "$want" ]]; then
      echo "$node"; return
    fi
  done
  echo "${first:-/dev/dri/renderD128}"
}
