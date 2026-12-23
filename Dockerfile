########################################
# Snappier Server, build chosen at runtime
#
# Debian 13 (trixie) slim with one FFmpeg: the newest build that BtbN publishes
# (https://github.com/BtbN/FFmpeg-Builds), downloaded at every image build and
# checked against the checksums of the same release. No version is pinned.
# Comskip is built from upstream Comskip and runs on the same FFmpeg
# libraries. The Snappier Server CLI is not baked in: at container start
# snappier-select.sh installs the build named by SNAPPIER_VERSION
# (stable | beta | an exact release) and verifies its minisign signature.
########################################

########################################
# Stage 1: Download FFmpeg, and build Comskip against it
########################################
FROM debian:trixie-slim AS comskip-build

ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get upgrade -y \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl git xz-utils \
      build-essential autoconf automake libtool pkg-config libargtable2-dev \
 && rm -rf /var/lib/apt/lists/*

# FFmpeg: BtbN's GPL build of FFmpeg's master branch, with shared libraries because Comskip links to them.
# The release is replaced every day, so the archive and the checksum file can disagree for a few minutes:
# both are downloaded again, up to 6 times, and then the build fails.
RUN set -eux; \
  QSV_ENCODER=''; \
  case "$(dpkg --print-architecture)" in \
    amd64) TARGET=linux64; QSV_ENCODER=h264_qsv ;; \
    arm64) TARGET=linuxarm64 ;; \
    *) echo "No FFmpeg build for this architecture"; exit 1 ;; \
  esac; \
  URL=https://github.com/BtbN/FFmpeg-Builds/releases/download/latest; \
  FILE="ffmpeg-master-latest-$TARGET-gpl-shared.tar.xz"; \
  mkdir -p /tmp/ffmpeg /opt/ffmpeg /usr/local/share/snappier-server; cd /tmp/ffmpeg; \
  VERIFIED=''; \
  for TRY in 1 2 3 4 5 6; do \
    rm -f "$FILE" checksums.sha256 expected.sha256; \
    if curl -fsSL --retry 3 --connect-timeout 30 -o checksums.sha256 "$URL/checksums.sha256" \
      && curl -fsSL --retry 3 --connect-timeout 30 -o "$FILE" "$URL/$FILE" \
      && awk -v f="$FILE" '$2 == f || $2 == "*" f' checksums.sha256 > expected.sha256 \
      && [ "$(wc -l < expected.sha256)" -eq 1 ] \
      && sha256sum -c expected.sha256; then VERIFIED=yes; break; fi; \
    echo "FFmpeg download $TRY of 6 failed, or its checksum is missing or wrong"; \
    if [ "$TRY" -lt 6 ]; then sleep 60; fi; \
  done; \
  [ -n "$VERIFIED" ]; \
  tar -xJf "$FILE" -C /opt/ffmpeg --strip-components=1 --no-same-owner; \
  grep -q 'GNU GENERAL PUBLIC LICENSE' /opt/ffmpeg/LICENSE.txt; \
  sed -i 's|^prefix=.*|prefix=/opt/ffmpeg|' /opt/ffmpeg/lib/pkgconfig/*.pc; \
  VERSION="$(/opt/ffmpeg/bin/ffmpeg -version | sed -n '1s/^ffmpeg version \([^ ]*\).*/\1/p')"; \
  [ -n "$VERSION" ]; \
  if /opt/ffmpeg/bin/ffmpeg -hide_banner -buildconf | grep -q -e --enable-nonfree; then echo "This FFmpeg build may not be redistributed"; exit 1; fi; \
  for e in libx264 libx265 aac h264_vaapi h264_nvenc $QSV_ENCODER; do /opt/ffmpeg/bin/ffmpeg -hide_banner -encoders 2>/dev/null | grep -q " $e " || { echo "FFmpeg was built without $e"; exit 1; }; done; \
  printf '%-16s %-15s %s %s\n' "FFmpeg" "GPL-3.0" "https://github.com/BtbN/FFmpeg-Builds" "release latest, $FILE, version $VERSION, unmodified; license text in /opt/ffmpeg/LICENSE.txt" > /usr/local/share/snappier-server/SOURCES; \
  rm -rf /tmp/ffmpeg

# Upstream Comskip (master), unchanged, linked to that FFmpeg's libraries. Those libraries carry no search
# path of their own, so Comskip needs an RPATH, which also covers the libraries they load; the linker's
# default, a RUNPATH, does not (--disable-new-dtags selects the RPATH).
RUN set -eux; \
  git clone -q --depth=1 https://github.com/erikkaashoek/Comskip.git /tmp/comskip; \
  cd /tmp/comskip; ./autogen.sh > /dev/null; \
  PKG_CONFIG_PATH=/opt/ffmpeg/lib/pkgconfig LDFLAGS="-Wl,--disable-new-dtags,-rpath,/opt/ffmpeg/lib" ./configure > /dev/null; \
  make -j"$(nproc)" comskip > /dev/null; \
  install -m 0755 comskip /usr/local/bin/comskip; \
  ldd /usr/local/bin/comskip > /tmp/comskip.ldd; cat /tmp/comskip.ldd; \
  grep -qE 'libav|libsw' /tmp/comskip.ldd; \
  if grep -q 'not found' /tmp/comskip.ldd; then echo "Comskip has unresolved libraries"; exit 1; fi; \
  if grep -E 'libav|libsw' /tmp/comskip.ldd | grep -vq /opt/ffmpeg/lib/; then echo "Comskip uses another FFmpeg"; exit 1; fi; \
  printf '%-16s %-15s %s %s\n' "Comskip" "GPL-2.0+" "https://github.com/erikkaashoek/Comskip" "commit $(git rev-parse HEAD), unmodified" >> /usr/local/share/snappier-server/SOURCES; \
  rm -rf /opt/ffmpeg/include /opt/ffmpeg/lib/pkgconfig /opt/ffmpeg/doc /opt/ffmpeg/man /opt/ffmpeg/bin/ffplay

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

# FFmpeg contains its codec libraries, but opens Debian's libva, libdrm and libX11 when it uses a GPU, so ldd
# does not list them. Debian's libva and FFmpeg's Quick Sync loader both search Debian's own driver folders.
# fontconfig-config supplies the font settings and a font for FFmpeg's text filters.
# Intel's video driver is in Debian's non-free section and exists for amd64 only.
RUN sed -i 's/^Components: main$/Components: main contrib non-free non-free-firmware/' /etc/apt/sources.list.d/debian.sources \
 && apt-get update && apt-get upgrade -y \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl jq unzip minisign tini tzdata procps libstdc++6 libargtable2-0 gosu \
      libva2 libva-drm2 libva-x11-2 libdrm2 libx11-6 fontconfig-config mesa-va-drivers \
      $([ "$(dpkg --print-architecture)" = amd64 ] && echo intel-media-va-driver-non-free i965-va-driver libmfx-gen1.2) \
 && rm -rf /var/lib/apt/lists/*
# NVIDIA: the NVIDIA Container Toolkit injects the driver when the container
# runs with runtime: nvidia. The Intel and AMD drivers are Debian's packages above.
ENV NVIDIA_VISIBLE_DEVICES=void \
    NVIDIA_DRIVER_CAPABILITIES=compute,video,utility

# FFmpeg, behind this image's wrapper. The loop checks that Debian has the libraries FFmpeg opens for a GPU.
COPY --from=comskip-build /opt/ffmpeg /opt/ffmpeg
RUN ln -s /opt/ffmpeg/bin/ffmpeg /usr/bin/ffmpeg.real \
 && ln -s /opt/ffmpeg/bin/ffprobe /usr/bin/ffprobe \
 && ! ldd /opt/ffmpeg/bin/ffmpeg | grep -q 'not found' \
 && LIBS="$(grep -aohE 'lib(va|va-drm|va-x11|drm|X11)\.so\.[0-9]+' /opt/ffmpeg/lib/libavutil.so | sort -u)" \
 && [ -n "$LIBS" ] \
 && for l in $LIBS; do ldconfig -p | grep -qF "$l " || { echo "FFmpeg needs $l"; exit 1; }; done \
 && /usr/bin/ffprobe -hide_banner -version > /dev/null \
 && /usr/bin/ffmpeg.real -hide_banner -version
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

# TEMPORARY: how long a live TV channel may pause (see the script).
COPY scripts/live_patience.js /opt/scripts/live_patience.js
RUN chmod 644 /opt/scripts/live_patience.js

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
# SNAPPIER_RECORDING_SILENCE_SECONDS is Snappier Server's own setting: how long a
# recording may receive nothing before the server continues it in a new part. IPTV
# providers differ, and many normally pause for 10 to 20 seconds; 30 covers them.
# SSL_CERT_FILE names Debian's certificate bundle, so FFmpeg's built-in OpenSSL finds
# it even if a build looks for certificates in a folder this image does not have.
ENV PUID=1000 \
    PGID=1000 \
    UMASK=0000 \
    SNAPPIER_VERSION=stable \
    COMSKIP_PATH=/usr/local/bin/comskip \
    COMSKIP_INI=/usr/local/etc/comskip.ini \
    COMSKIP_THREADS=4 \
    SNAPPIER_RECORDING_SILENCE_SECONDS=30 \
    SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt

WORKDIR /opt
EXPOSE 8000

HEALTHCHECK --interval=60s --timeout=5s --retries=3 \
  CMD timeout 2 bash -c 'echo > /dev/tcp/127.0.0.1/8000' || exit 1

ENTRYPOINT ["/usr/bin/tini","--"]
CMD ["/usr/local/bin/snappier-select.sh"]
