########################################
# Snappier Server, build chosen at runtime
#
# Mirrors ghcr.io/rydizz214/snappier-server-docker (Dockerfile, entrypoint,
# helper scripts and wrappers by RyDizz214; see README) with
# two differences:
#
#   1. The Snappier Server CLI is not baked in. At container start
#      snappier-select.sh installs the build named by SNAPPIER_VERSION
#      (stable | beta | an exact release) and verifies its minisign signature.
#   2. FFmpeg is built without --enable-nonfree / libfdk_aac, which make an
#      FFmpeg build unredistributable. FFmpeg's native AAC encoder is used.
#
# [mackid1993] FFmpeg is always the one built here. Upstream's second build
# mode, which took FFmpeg from the host, is not in this image.
########################################

########################################
# Stage 1: Build FFmpeg and codec libraries from source
########################################
FROM ubuntu:26.04 AS ffmpeg-build

ARG DEBIAN_FRONTEND=noninteractive
# [mackid1993] The newest FFmpeg release is built every time (security fixes);
# FFMPEG_VERSION=<x.y.z> builds that release instead.
ARG FFMPEG_VERSION=latest

# Upstream's build packages, plus the static libraries current Ubuntu 26.04
# OpenSSL needs for a --pkg-config-flags=--static link (zlib, zstd,
# jitterentropy); without them configure stops with a misleading
# "OpenSSL <3.0.0 is incompatible with the gpl".
# [mackid1993] Every stage upgrades what the base image shipped, so a rebuild
# carries Ubuntu's newest security fixes, not just the base image's.
RUN apt-get update && apt-get upgrade -y && apt-get install -y --no-install-recommends \
    git curl ca-certificates wget unzip xz-utils grep coreutils gnupg \
    build-essential pkg-config autoconf automake cmake libtool \
    yasm nasm meson ninja-build \
    libfreetype6-dev libass-dev libfontconfig1-dev libunistring-dev libnuma-dev \
    libfribidi-dev libharfbuzz-dev \
    libssl-dev \
    zlib1g-dev libzstd-dev libjitterentropy3-dev \
    libva-dev libdrm-dev \
    libx11-dev libxext-dev libxfixes-dev libxi-dev libxrender-dev libxrandr-dev \
 && rm -rf /var/lib/apt/lists/*

# [mackid1993] Each component appends its exact source (repository and commit
# or release) to /usr/local/share/snappier-server/SOURCES; the final stage
# turns it into /usr/share/doc/snappier-server/SOURCES. Builds track upstream
# for security fixes, so the record is what ties each image to its source.

# x264 (static)
RUN git clone --depth=1 https://code.videolan.org/videolan/x264.git /tmp/x264 \
 && cd /tmp/x264 \
 && ./configure --prefix=/usr/local --enable-static --enable-pic \
 && make -j"$(nproc)" && make install \
 && mkdir -p /usr/local/share/snappier-server \
 && printf '%-16s %-15s %s %s\n' "x264" "GPL-2.0+" "https://code.videolan.org/videolan/x264" "commit $(git -C /tmp/x264 rev-parse HEAD)" >> /usr/local/share/snappier-server/SOURCES

# x265 (static) + pkg-config metadata
# [mackid1993] The newest x265 release tag is built every time;
# X265_VERSION=<tag> builds that release instead.
ARG X265_VERSION=latest
RUN X265_VERSION="${X265_VERSION}"; \
    if [ "${X265_VERSION}" = latest ]; then \
      X265_VERSION="$(git ls-remote --tags https://bitbucket.org/multicoreware/x265_git.git \
        | grep -oE 'refs/tags/[0-9]+\.[0-9]+(\.[0-9]+)?$' | sed 's#refs/tags/##' | sort -V | tail -1)"; \
      [ -n "${X265_VERSION}" ] || { echo "could not find the newest x265 release" >&2; exit 1; }; \
    fi; \
    echo "x265 ${X265_VERSION}"; \
    git clone --depth=1 --branch "${X265_VERSION}" https://bitbucket.org/multicoreware/x265_git.git /tmp/x265 \
 && cd /tmp/x265/build/linux \
 && cmake -G "Unix Makefiles" \
    -DCMAKE_INSTALL_PREFIX=/usr/local \
    -DENABLE_SHARED=OFF \
    ../../source \
 && make -j"$(nproc)" && make install \
 && mkdir -p /usr/local/lib/pkgconfig \
 && { \
    echo 'prefix=/usr/local'; \
    echo 'exec_prefix=${prefix}'; \
    echo 'libdir=${exec_prefix}/lib'; \
    echo 'includedir=${prefix}/include'; \
    echo ''; \
    echo 'Name: x265'; \
    echo 'Description: H.265/HEVC video encoder'; \
    echo "Version: ${X265_VERSION}"; \
    echo 'Libs: -L${libdir} -lx265 -lstdc++ -lm -lpthread -ldl -lnuma'; \
    echo 'Cflags: -I${includedir}'; \
 } > /usr/local/lib/pkgconfig/x265.pc \
 && ldconfig \
 && mkdir -p /usr/local/share/snappier-server \
 && printf '%-16s %-15s %s %s\n' "x265" "GPL-2.0+" "https://bitbucket.org/multicoreware/x265_git" "tag ${X265_VERSION} commit $(git -C /tmp/x265 rev-parse HEAD)" >> /usr/local/share/snappier-server/SOURCES

# (upstream builds fdk-aac here; omitted, it is what makes the build nonfree)

# libvpx (static)
RUN git clone --depth=1 https://chromium.googlesource.com/webm/libvpx /tmp/libvpx \
 && cd /tmp/libvpx \
 && ./configure --prefix=/usr/local --disable-examples --disable-unit-tests --enable-vp9-highbitdepth \
 && make -j"$(nproc)" && make install \
 && mkdir -p /usr/local/share/snappier-server \
 && printf '%-16s %-15s %s %s\n' "libvpx" "BSD-3-Clause" "https://chromium.googlesource.com/webm/libvpx" "commit $(git -C /tmp/libvpx rev-parse HEAD)" >> /usr/local/share/snappier-server/SOURCES

# [mackid1993] GPU support. NVIDIA: the ffnvcodec headers (FFmpeg loads the
# driver's libraries at run time, injected by the NVIDIA Container Toolkit).
# Intel Quick Sync: libvpl, which Intel ships for amd64 only.
RUN git clone --depth=1 https://github.com/FFmpeg/nv-codec-headers.git /tmp/nv-codec-headers \
 && make -C /tmp/nv-codec-headers PREFIX=/usr/local install \
 && mkdir -p /usr/local/share/snappier-server \
 && printf '%-16s %-15s %s %s\n' "nv-codec-headers" "MIT" "https://github.com/FFmpeg/nv-codec-headers" "commit $(git -C /tmp/nv-codec-headers rev-parse HEAD)" >> /usr/local/share/snappier-server/SOURCES \
 && if [ "$(dpkg --print-architecture)" = "amd64" ]; then \
      apt-get update && apt-get install -y --no-install-recommends libvpl-dev \
      && rm -rf /var/lib/apt/lists/*; \
    fi

# opus (static)
RUN git clone --depth=1 https://github.com/xiph/opus.git /tmp/opus \
 && cd /tmp/opus && ./autogen.sh \
 && ./configure --prefix=/usr/local --disable-shared \
 && make -j"$(nproc)" && make install \
 && mkdir -p /usr/local/share/snappier-server \
 && printf '%-16s %-15s %s %s\n' "opus" "BSD-3-Clause" "https://github.com/xiph/opus" "commit $(git -C /tmp/opus rev-parse HEAD)" >> /usr/local/share/snappier-server/SOURCES

# FFmpeg. Upstream's configure line with --enable-nonfree --enable-libfdk_aac
# replaced by --enable-version3 (needed for OpenSSL 3 under the GPL).
# The tarball is checked against FFmpeg's release signing key (fingerprint below).
ARG FFMPEG_KEY_FPR=FCF986EA15E6E293A5644F10B4322F04D67658D8
RUN set -eux; \
  echo "FFMPEG_VERSION=${FFMPEG_VERSION}"; \
  if [ "${FFMPEG_VERSION}" = "latest" ]; then \
    FFMPEG_TARBALL="$(curl -fsSL https://ffmpeg.org/releases/ | grep -Eo 'ffmpeg-[0-9]+\.[0-9]+(\.[0-9]+)?\.tar\.xz' | grep -vE 'rc|git' | sort -V | uniq | tail -1)"; \
  else \
    FFMPEG_TARBALL="ffmpeg-${FFMPEG_VERSION}.tar.xz"; \
  fi; \
  if [ -z "${FFMPEG_TARBALL}" ]; then echo "Failed to resolve FFmpeg tarball" >&2; exit 1; fi; \
  echo "Selected FFmpeg: ${FFMPEG_TARBALL}"; \
  curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 -o "/tmp/${FFMPEG_TARBALL}" "https://ffmpeg.org/releases/${FFMPEG_TARBALL}"; \
  curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 -o "/tmp/${FFMPEG_TARBALL}.asc" "https://ffmpeg.org/releases/${FFMPEG_TARBALL}.asc"; \
  export GNUPGHOME="$(mktemp -d)"; \
  curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 https://ffmpeg.org/ffmpeg-devel.asc | gpg --batch --import; \
  gpg --batch --status-fd 1 --verify "/tmp/${FFMPEG_TARBALL}.asc" "/tmp/${FFMPEG_TARBALL}" | grep -q "^\[GNUPG:\] VALIDSIG ${FFMPEG_KEY_FPR} " \
    || { echo "FFmpeg signature check failed" >&2; exit 1; }; \
  rm -rf "${GNUPGHOME}"; \
  mkdir -p /tmp/ffmpeg && tar -xf "/tmp/${FFMPEG_TARBALL}" -C /tmp/ffmpeg --strip-components=1; \
  cd /tmp/ffmpeg; \
  export PKG_CONFIG_PATH="/usr/local/lib/pkgconfig:${PKG_CONFIG_PATH:-}"; \
  ./configure \
    --prefix=/usr/local \
    --pkg-config-flags="--static" \
    --extra-cflags="-I/usr/local/include" \
    --extra-ldflags="-L/usr/local/lib" \
    --extra-libs="-lpthread -lm -ldl -lnuma" \
    --bindir=/usr/local/bin \
    --enable-gpl --enable-version3 \
    --enable-openssl \
    --enable-libx264 --enable-libx265 \
    --enable-libvpx --enable-libopus --enable-libass --enable-libfreetype \
    --enable-vaapi --enable-ffnvcodec --enable-nvdec --enable-nvenc --enable-cuvid \
    $( [ "$(dpkg --print-architecture)" = "amd64" ] && echo --enable-libvpl ) \
    --disable-debug --disable-doc \
    || { tail -40 ffbuild/config.log; exit 1; }; \
  make -j"$(nproc)" && make install && hash -r; \
  # [mackid1993] Fail the build if GPU encoders are missing.
  enc="$(/usr/local/bin/ffmpeg -hide_banner -encoders)"; \
  for e in h264_vaapi hevc_vaapi h264_nvenc hevc_nvenc; do echo "$enc" | grep -q " $e " || { echo "missing $e" >&2; exit 1; }; done; \
  if [ "$(dpkg --print-architecture)" = "amd64" ]; then \
    for e in h264_qsv hevc_qsv; do echo "$enc" | grep -q " $e " || { echo "missing $e" >&2; exit 1; }; done; \
  fi; \
  mkdir -p /usr/local/share/snappier-server; \
  printf '%-16s %-15s %s %s\n' "FFmpeg" "GPL-3.0+" "https://ffmpeg.org/releases/${FFMPEG_TARBALL}" "release ${FFMPEG_TARBALL%.tar.xz} (signature verified)" >> /usr/local/share/snappier-server/SOURCES; \
  mv /usr/local/bin/ffmpeg /usr/local/bin/ffmpeg.real

########################################
# Stage 1b: Build Comskip from source (upstream plus the VA-API patch)
########################################
FROM ubuntu:26.04 AS comskip-build

ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get upgrade -y \
 && apt-get install -y --no-install-recommends \
      git ca-certificates build-essential autoconf automake libtool pkg-config patch \
      libargtable2-dev libavformat-dev libavcodec-dev libavutil-dev libswscale-dev \
      libsdl2-dev \
 && rm -rf /var/lib/apt/lists/*

# [mackid1993] comskip-vaapi.patch adds --vaapi: decoding through VA-API, the
# Linux video interface Intel and AMD GPUs both provide (see the patch header).
COPY comskip-vaapi.patch /tmp/comskip-vaapi.patch
RUN git clone --depth=1 https://github.com/erikkaashoek/Comskip.git /tmp/comskip \
 && cd /tmp/comskip \
 && patch -p1 --binary < /tmp/comskip-vaapi.patch \
 && grep -q 'cl_use_vaapi' comskip.c \
 && ./autogen.sh \
 && ./configure --bindir=/usr/local/bin \
 && make -j"$(nproc)" comskip \
 && install -m 0755 comskip /usr/local/bin/comskip \
 && test -x /usr/local/bin/comskip \
 && mkdir -p /usr/local/share/snappier-server \
 && printf '%-16s %-15s %s %s\n' "Comskip" "GPL-2.0+" "https://github.com/erikkaashoek/Comskip" "commit $(git -C /tmp/comskip rev-parse HEAD), patched by the Dockerfile (VA-API decoding)" > /usr/local/share/snappier-server/SOURCES.comskip

########################################
# Stage 2: Common runtime base (upstream's package list, plus minisign)
########################################
FROM ubuntu:26.04 AS runtime-base

ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get upgrade -y && apt-get install -y --no-install-recommends \
    python3 \
    curl jq ca-certificates tzdata tini procps inotify-tools iproute2 coreutils \
    unzip minisign \
    libssl3t64 \
    libxcb1 libxcb-shm0 libxcb-shape0 libxcb-xfixes0 \
    libx11-6 libxext6 libxrender1 libxfixes3 libxi6 libxrandr2 \
    libnuma1 libstdc++6 libatomic1 libbz2-1.0 zlib1g \
    libass9 libfreetype6 libfribidi0 libharfbuzz0b libfontconfig1 libpng16-16t64 \
    fonts-dejavu-core \
 && rm -rf /var/lib/apt/lists/*

# [mackid1993] GPU drivers, used by FFmpeg and by Comskip's GPU decoding:
#   Intel: intel-media-va-driver-non-free (iHD, Broadwell and newer),
#          i965-va-driver (older), libvpl2 + libmfx-gen1.2 (Quick Sync).
#          amd64 only, as Intel ships them.
#   AMD:   mesa-va-drivers (VAAPI), every architecture.
#   NVIDIA: nothing to install; the NVIDIA Container Toolkit injects the
#          driver libraries when the container runs with runtime: nvidia.
RUN arch="$(dpkg --print-architecture)"; extra=""; \
    if [ "$arch" = "amd64" ]; then extra="intel-media-va-driver-non-free i965-va-driver libvpl2 libmfx-gen1.2"; fi; \
    apt-get update && apt-get install -y --no-install-recommends \
      libva2 libva-drm2 libva-x11-2 libdrm2 mesa-va-drivers $extra \
 && rm -rf /var/lib/apt/lists/*
ENV NVIDIA_VISIBLE_DEVICES=all \
    NVIDIA_DRIVER_CAPABILITIES=compute,video,utility

########################################
# Stage 3: The FFmpeg built in stage 1
########################################
FROM runtime-base AS runtime-ffmpeg

# Upstream copies all of /usr/local (static libs and headers included); only
# FFmpeg's two programs and its data files are needed at runtime. The build
# fails if FFmpeg cannot start or misses a library here.
COPY --from=ffmpeg-build /usr/local/bin/ffmpeg.real /usr/local/bin/ffprobe /usr/local/bin/
COPY --from=ffmpeg-build /usr/local/share /usr/local/share
RUN ln -sf /usr/local/bin/ffmpeg.real /usr/bin/ffmpeg.real \
 && ln -sf /usr/local/bin/ffprobe /usr/bin/ffprobe \
 && ! ldd /usr/local/bin/ffmpeg.real | grep -q 'not found' \
 && /usr/local/bin/ffmpeg.real -hide_banner -version | head -1

########################################
# Stage 4: Final image
########################################
FROM runtime-ffmpeg AS final

ARG DEBIAN_FRONTEND=noninteractive
ARG BUILD_DATE
ARG VERSION
ARG REVISION=unknown

LABEL org.opencontainers.image.title="Snappier Server"
LABEL org.opencontainers.image.description="Snappier Server; the server build is chosen at runtime with SNAPPIER_VERSION"
LABEL org.opencontainers.image.source="https://github.com/mackid1993/snappier-server"
LABEL org.opencontainers.image.version="${VERSION}"
LABEL org.opencontainers.image.created="${BUILD_DATE}"

WORKDIR /opt
# The data folder is mounted at /root/SnappierServer; the CLI itself is
# installed into /opt/SnappierServer by snappier-select.sh at start-up.
RUN mkdir -p /root/SnappierServer/epg /opt/SnappierServer \
 && echo '{}' > /opt/SnappierServer/config.json

# Helper scripts
COPY scripts/comskip_resume.sh /opt/scripts/
RUN chmod +x /opt/scripts/comskip_resume.sh

# FFmpeg wrapper (becomes /usr/local/bin/ffmpeg, calls ffmpeg.real under the hood)
COPY ffmpeg-wrapper.sh /usr/local/bin/ffmpeg
RUN chmod +x /usr/local/bin/ffmpeg \
 && ln -sf /usr/local/bin/ffmpeg /usr/bin/ffmpeg

# Comskip: real binary from stage 1b, fronted by upstream's wrapper.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      libargtable2-0 libavformat62 libavcodec62 libavutil60 libswscale9 \
 && rm -rf /var/lib/apt/lists/*
COPY --from=comskip-build /usr/local/bin/comskip /usr/local/bin/comskip.real
COPY scripts/comskip-wrapper.sh /usr/local/bin/comskip
COPY scripts/gpu.sh /usr/local/lib/snappier/gpu.sh
COPY comskip.ini /usr/local/etc/comskip.ini
RUN chmod +x /usr/local/bin/comskip /usr/local/bin/comskip.real \
 && ldd /usr/local/bin/comskip.real \
 && ! ldd /usr/local/bin/comskip.real | grep -q 'not found'
# [mackid1993] The build fails if the Comskip wrapper stops passing its thread
# count or GPU options (see tests/comskip-wrapper.test.sh).
COPY tests/comskip-wrapper.test.sh /tmp/comskip-wrapper.test.sh
RUN bash /tmp/comskip-wrapper.test.sh /usr/local/bin/comskip \
 && rm -f /tmp/comskip-wrapper.test.sh
# [mackid1993] The build fails if the GPU split breaks: Quick Sync encoding on
# Intel, VA-API on AMD, NVENC on NVIDIA, VA-API/NVDEC for Comskip
# (see tests/gpu-split.test.sh).
COPY tests/gpu-split.test.sh /tmp/gpu-split.test.sh
RUN bash /tmp/gpu-split.test.sh /usr/local/bin/ffmpeg /usr/local/bin/comskip \
 && rm -f /tmp/gpu-split.test.sh

# [mackid1993] The source record for this image (see NOTICE): every component
# compiled into it, with its license, repository and exact commit or release.
COPY --from=comskip-build /usr/local/share/snappier-server/SOURCES.comskip /tmp/SOURCES.comskip
RUN mkdir -p /usr/share/doc/snappier-server \
 && { \
      echo "Source of the software compiled into this image"; \
      echo "Image ${VERSION:-local build}, built ${BUILD_DATE:-unknown} from"; \
      echo "https://github.com/mackid1993/snappier-server commit ${REVISION}"; \
      echo "(its Dockerfile shows how each component below was configured and patched)"; \
      echo; \
      printf '%-16s %-15s %s %s\n' "Component" "License" "Source" "Version"; \
      cat /usr/local/share/snappier-server/SOURCES; \
      cat /tmp/SOURCES.comskip; \
    } > /usr/share/doc/snappier-server/SOURCES \
 && rm -f /tmp/SOURCES.comskip \
 && cat /usr/share/doc/snappier-server/SOURCES

# Entrypoint (upstream's) and the runtime build selector that runs before it.
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
COPY snappier-select.sh /usr/local/bin/snappier-select.sh
RUN chmod +x /usr/local/bin/entrypoint.sh /usr/local/bin/snappier-select.sh

# Default environment variables (TZ unset: UTC unless set in .env)
# [mackid1993] COMSKIP_PATH and COMSKIP_INI point Snappier at this image's own
# Comskip. They are the same for everyone, so they live here and not in the
# compose files; set COMSKIP_INI in .env only to use a tuning file of your own.
# COMSKIP_THREADS is the number of threads each Comskip scan decodes with;
# set it in .env to change it (0 leaves it to Comskip).
ENV SNAPPIER_VERSION=stable \
    COMSKIP_PATH=/usr/local/bin/comskip \
    COMSKIP_INI=/usr/local/etc/comskip.ini \
    COMSKIP_THREADS=4

EXPOSE 8000

HEALTHCHECK --interval=60s --timeout=5s --retries=3 \
  CMD timeout 2 bash -c 'echo > /dev/tcp/127.0.0.1/8000' || exit 1

ENTRYPOINT ["/usr/bin/tini","--"]
CMD ["/usr/local/bin/snappier-select.sh"]
