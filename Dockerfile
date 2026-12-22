########################################
# Snappier Server, build chosen at runtime
#
# Debian 13 (trixie) slim with FFmpeg 9 as the image's only FFmpeg. It is built
# from FFmpeg's own source, at the head of its newest 9.x release branch, so every
# image build picks up that branch's fixes. The Snappier Server desktop app
# carries FFmpeg 9 too.
# Comskip is built from upstream Comskip and runs on the same FFmpeg
# libraries. The Snappier Server CLI is not baked in: at container start
# snappier-select.sh installs the build named by SNAPPIER_VERSION
# (stable | beta | an exact release) and verifies its minisign signature.
########################################

########################################
# Stage 1: Build FFmpeg 9, and Comskip against it
########################################
FROM debian:trixie-slim AS comskip-build

ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get upgrade -y \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl git \
      build-essential autoconf automake libtool nasm pkg-config libargtable2-dev \
      libssl-dev zlib1g-dev libbz2-dev liblzma-dev libxml2-dev \
      libx264-dev libx265-dev libvpx-dev libdav1d-dev libsvtav1enc-dev \
      libopus-dev libmp3lame-dev libvorbis-dev libass-dev libfreetype-dev libfontconfig-dev libzvbi-dev \
      libva-dev libdrm-dev $([ "$(dpkg --print-architecture)" = amd64 ] && echo libvpl-dev) \
 && rm -rf /var/lib/apt/lists/*

# FFmpeg: the newest release branch of major version 9 (release/9.0, 9.1, ...). GPL build; nothing in it
# forbids redistribution (no --enable-nonfree). Quick Sync is for Intel, so only the amd64 build has it. NVIDIA's header files come from FFmpeg's nv-codec-headers.
RUN set -eux; \
  mkdir -p /usr/local/share/snappier-server; \
  git clone -q --depth=1 https://github.com/FFmpeg/nv-codec-headers.git /tmp/nv; make -s -C /tmp/nv PREFIX=/usr/local install; \
  BRANCH="$(git ls-remote --heads https://github.com/FFmpeg/FFmpeg.git 'release/9.*' | sed 's#.*refs/heads/##' | sort -V | tail -1)"; \
  [ -n "$BRANCH" ]; \
  git clone -q --depth=1 --branch "$BRANCH" https://github.com/FFmpeg/FFmpeg.git /tmp/ffmpeg; \
  cd /tmp/ffmpeg; \
  QSV=''; QSV_ENCODER=''; if [ "$(dpkg --print-architecture)" = amd64 ]; then QSV=--enable-libvpl; QSV_ENCODER=h264_qsv; fi; \
  ./configure --prefix=/opt/ffmpeg --extra-ldflags='-Wl,-rpath,/opt/ffmpeg/lib' \
    --enable-gpl --enable-version3 --enable-shared --disable-static --disable-doc --disable-debug --disable-ffplay \
    --enable-openssl --enable-libxml2 --enable-libx264 --enable-libx265 --enable-libvpx --enable-libdav1d --enable-libsvtav1 \
    --enable-libopus --enable-libmp3lame --enable-libvorbis --enable-libass --enable-libfreetype --enable-libfontconfig --enable-libzvbi \
    --enable-libdrm --enable-vaapi $QSV --enable-ffnvcodec --enable-nvenc --enable-nvdec --enable-cuvid \
    || { tail -40 ffbuild/config.log; exit 1; }; \
  make -s -j"$(nproc)"; make -s install; \
  /opt/ffmpeg/bin/ffmpeg -hide_banner -version | head -1; \
  for e in libx264 libx265 aac h264_vaapi h264_nvenc $QSV_ENCODER; do /opt/ffmpeg/bin/ffmpeg -hide_banner -encoders 2>/dev/null | grep -q " $e " || { echo "FFmpeg was built without $e"; exit 1; }; done; \
  printf '%-16s %-15s %s %s\n' "FFmpeg" "GPL-3.0+" "https://github.com/FFmpeg/FFmpeg" "$BRANCH commit $(git rev-parse HEAD), unmodified" > /usr/local/share/snappier-server/SOURCES; \
  printf '%-16s %-15s %s %s\n' "nv-codec-headers" "MIT" "https://github.com/FFmpeg/nv-codec-headers" "commit $(git -C /tmp/nv rev-parse HEAD), headers only" >> /usr/local/share/snappier-server/SOURCES; \
  rm -rf /tmp/ffmpeg /tmp/nv

# Upstream Comskip (master), unchanged, linked to that FFmpeg's libraries.
RUN set -eux; \
  git clone -q --depth=1 https://github.com/erikkaashoek/Comskip.git /tmp/comskip; \
  cd /tmp/comskip; ./autogen.sh > /dev/null; \
  PKG_CONFIG_PATH=/opt/ffmpeg/lib/pkgconfig LDFLAGS="-Wl,-rpath,/opt/ffmpeg/lib" ./configure > /dev/null; \
  make -j"$(nproc)" comskip > /dev/null; \
  install -m 0755 comskip /usr/local/bin/comskip; \
  ldd /usr/local/bin/comskip | grep -E 'libav|libsw'; \
  ! ldd /usr/local/bin/comskip | grep -q 'not found'; \
  ! ldd /usr/local/bin/comskip | grep -E 'libav|libsw' | grep -vq /opt/ffmpeg/lib/; \
  printf '%-16s %-15s %s %s\n' "Comskip" "GPL-2.0+" "https://github.com/erikkaashoek/Comskip" "commit $(git rev-parse HEAD), unmodified" >> /usr/local/share/snappier-server/SOURCES

# The Debian packages these programs need at run time, read from the programs themselves, for the final image.
RUN set -eux; \
  { ldd /usr/local/bin/comskip; for f in /opt/ffmpeg/bin/* /opt/ffmpeg/lib/*.so; do ldd "$f"; done; } \
    | awk '$3 ~ /^\// && $3 !~ /^\/opt\/ffmpeg/ {print $3}' | sort -u | while read -r l; do dpkg -S "$(readlink -f "$l")" 2>/dev/null || dpkg -S "$l" 2>/dev/null || dpkg -S "/usr$l"; done \
    | sed 's/:.*//' | sort -u > /usr/local/share/snappier-server/packages; \
  [ "$(wc -l < /usr/local/share/snappier-server/packages)" -gt 10 ]; cat /usr/local/share/snappier-server/packages; \
  rm -rf /opt/ffmpeg/include /opt/ffmpeg/lib/pkgconfig /opt/ffmpeg/share

########################################
# Stage 2: Final image
########################################
FROM debian:trixie-slim AS final

ARG DEBIAN_FRONTEND=noninteractive
ARG BUILD_DATE
ARG VERSION
ARG REVISION=unknown

LABEL org.opencontainers.image.title="Snappier Server (unofficial community image)"
LABEL org.opencontainers.image.description="Unofficial, community-maintained image of Snappier Server; not affiliated with or supported by Snappy Code. The server build is chosen at runtime with SNAPPIER_VERSION"
LABEL org.opencontainers.image.source="https://github.com/mackid1993/snappier-server"
LABEL org.opencontainers.image.version="${VERSION}"
LABEL org.opencontainers.image.created="${BUILD_DATE}"

COPY --from=comskip-build /usr/local/share/snappier-server/packages /tmp/packages
# Intel's video driver is in Debian's non-free section and exists for amd64 only.
RUN sed -i 's/^Components: main$/Components: main contrib non-free non-free-firmware/' /etc/apt/sources.list.d/debian.sources \
 && apt-get update && apt-get upgrade -y \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl jq unzip minisign tini tzdata procps libstdc++6 libargtable2-0 gosu \
      mesa-va-drivers $(cat /tmp/packages) \
      $([ "$(dpkg --print-architecture)" = amd64 ] && echo intel-media-va-driver-non-free i965-va-driver libmfx-gen1.2) \
 && rm -rf /var/lib/apt/lists/* /tmp/packages
# NVIDIA: the NVIDIA Container Toolkit injects the driver when the container
# runs with runtime: nvidia. The Intel and AMD drivers are Debian's packages above.
ENV NVIDIA_VISIBLE_DEVICES=void \
    NVIDIA_DRIVER_CAPABILITIES=compute,video,utility

# FFmpeg 9, behind this image's wrapper.
COPY --from=comskip-build /opt/ffmpeg /opt/ffmpeg
RUN ln -s /opt/ffmpeg/bin/ffmpeg /usr/bin/ffmpeg.real \
 && ln -s /opt/ffmpeg/bin/ffprobe /usr/bin/ffprobe \
 && ! ldd /opt/ffmpeg/bin/ffmpeg | grep -q 'not found' \
 && /usr/bin/ffmpeg.real -hide_banner -version | head -1
COPY ffmpeg-wrapper.sh /usr/local/bin/ffmpeg
COPY scripts/gpu.sh /usr/local/lib/snappier/gpu.sh
RUN chmod +x /usr/local/bin/ffmpeg && ln -sf /usr/local/bin/ffmpeg /usr/bin/ffmpeg

# Comskip, behind its wrapper.
COPY --from=comskip-build /usr/local/bin/comskip /usr/local/bin/comskip.real
COPY scripts/comskip-wrapper.sh /usr/local/bin/comskip
COPY comskip.ini /usr/local/etc/comskip.ini
RUN chmod +x /usr/local/bin/comskip \
 && ! ldd /usr/local/bin/comskip.real | grep -q 'not found' \
 && { /usr/local/bin/comskip.real --help 2>&1 | head -1; true; }

# Helper: re-runs Comskip on recordings a stop cut short.
COPY scripts/comskip_resume.sh /opt/scripts/comskip_resume.sh
RUN chmod +x /opt/scripts/comskip_resume.sh

# EXPERIMENTAL, OFF unless STITCH_RECORDINGS=true: joins a recording that was split into several files.
# Not part of Snappier Server; see the README. Plain bash, awk, jq and FFmpeg; nothing is installed for it.
COPY scripts/stitch.sh /opt/scripts/stitch.sh
RUN chmod +x /opt/scripts/stitch.sh

# Source record: every component built into this image, with its source and version.
COPY --from=comskip-build /usr/local/share/snappier-server/SOURCES /tmp/SOURCES
RUN mkdir -p /usr/share/doc/snappier-server \
 && { \
      echo "Source of the software compiled into or installed in this image"; \
      echo "Image ${VERSION:-local build}, built ${BUILD_DATE:-unknown} from"; \
      echo "https://github.com/mackid1993/snappier-server commit ${REVISION}"; \
      echo; \
      cat /tmp/SOURCES; \
    } > /usr/share/doc/snappier-server/SOURCES \
 && echo "${VERSION:-local build}" > /usr/share/doc/snappier-server/IMAGE_VERSION \
 && rm -f /tmp/SOURCES && cat /usr/share/doc/snappier-server/SOURCES

# The data folder is mounted at /root/SnappierServer; the CLI is installed into
# /opt/SnappierServer by snappier-select.sh at start-up.
# The server runs as PUID:PGID (see snappier-select.sh); its home is /root, so
# /root must be reachable by that user.
RUN mkdir -p /root/SnappierServer /opt/SnappierServer && chmod 755 /root
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
COPY snappier-select.sh /usr/local/bin/snappier-select.sh
RUN chmod +x /usr/local/bin/entrypoint.sh /usr/local/bin/snappier-select.sh

# Build-time tests: the build fails if a wrapper, the helper or the entrypoint misbehaves.
COPY tests/ /tmp/tests/
RUN bash /tmp/tests/comskip-wrapper.test.sh /usr/local/bin/comskip \
 && bash /tmp/tests/gpu-split.test.sh /usr/local/bin/ffmpeg /usr/local/bin/comskip \
 && bash /tmp/tests/comskip-resume.test.sh /opt/scripts/comskip_resume.sh \
 && bash /tmp/tests/remux.test.sh /usr/local/bin/ffmpeg \
 && bash /tmp/tests/stitch.test.sh /opt/scripts/stitch.sh \
 && bash /tmp/tests/entrypoint.test.sh /usr/local/bin/entrypoint.sh \
 && rm -rf /tmp/tests

# COMSKIP_PATH and COMSKIP_INI point Snappier at this image's Comskip.
# COMSKIP_THREADS is the number of threads each Comskip run uses (0 leaves it
# to Comskip); set it in .env to change it.
ENV PUID=1000 \
    PGID=1000 \
    UMASK=0000 \
    SNAPPIER_VERSION=stable \
    COMSKIP_PATH=/usr/local/bin/comskip \
    COMSKIP_INI=/usr/local/etc/comskip.ini \
    COMSKIP_THREADS=4

WORKDIR /opt
EXPOSE 8000

HEALTHCHECK --interval=60s --timeout=5s --retries=3 \
  CMD timeout 2 bash -c 'echo > /dev/tcp/127.0.0.1/8000' || exit 1

ENTRYPOINT ["/usr/bin/tini","--"]
CMD ["/usr/local/bin/snappier-select.sh"]
