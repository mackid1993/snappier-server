# [mackid1993/snappier-server] Which GPU the container was given, for the FFmpeg and
# Comskip wrappers (sourced by both). The split they apply:
#   Intel:  video transcoding on Quick Sync; everything else (Comskip) on VA-API
#   AMD:    VA-API for everything
#   NVIDIA: NVENC for transcoding, NVDEC for everything else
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

# The render node VA-API and Quick Sync use (first one present).
gpu_node() {
  local node
  [[ -n "${SNAPPIER_GPU_NODE:-}" ]] && { echo "$SNAPPIER_GPU_NODE"; return; }
  for node in /dev/dri/renderD*; do
    [[ -e "$node" ]] && { echo "$node"; return; }
  done
  echo /dev/dri/renderD128
}
