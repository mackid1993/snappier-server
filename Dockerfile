########################################
# Snappier Server, build chosen at runtime
#
# Debian 13 (trixie) slim with Jellyfin's FFmpeg 8 as the image's only FFmpeg.
# Comskip is built from upstream Comskip and runs on Jellyfin's FFmpeg
# libraries. The Snappier Server CLI is not baked in: at container start
# snappier-select.sh installs the build named by SNAPPIER_VERSION
# (stable | beta | an exact release) and verifies its minisign signature.
########################################

########################################
# Stage 1: Build Comskip against Jellyfin's FFmpeg
########################################
FROM debian:trixie-slim AS comskip-build

ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get upgrade -y \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl gnupg git patch \
      build-essential autoconf automake libtool pkg-config libargtable2-dev \
 && rm -rf /var/lib/apt/lists/*

# Jellyfin's apt repository, signed with Jellyfin's key. The key file is copied
# into the final image so it can install the same package.
RUN mkdir -p /etc/apt/keyrings \
 && curl -fsSL https://repo.jellyfin.org/jellyfin_team.gpg.key | gpg --dearmor -o /etc/apt/keyrings/jellyfin.gpg \
 && echo "deb [signed-by=/etc/apt/keyrings/jellyfin.gpg] https://repo.jellyfin.org/debian trixie main" > /etc/apt/sources.list.d/jellyfin.list \
 && apt-get update && apt-get install -y --no-install-recommends jellyfin-ffmpeg8 \
 && rm -rf /var/lib/apt/lists/*

# Jellyfin ships FFmpeg's libraries but not the header files a program needs to
# be compiled against them. They come from Jellyfin's own source at the tag of
# the installed package, with Jellyfin's patches applied, so they match the
# libraries exactly. Only the headers are installed; FFmpeg is not compiled.
# pkg-config files point Comskip's build at Jellyfin's library folder.
RUN set -eux; \
  JF="$(dpkg-query -W -f='${Version}' jellyfin-ffmpeg8)"; TAG="v${JF%-*}"; \
  echo "jellyfin-ffmpeg8 ${JF}, source tag ${TAG}"; \
  git clone -q --depth=1 --branch "${TAG}" https://github.com/jellyfin/jellyfin-ffmpeg.git /tmp/jf; \
  cd /tmp/jf; \
  while read -r p; do case "$p" in ''|'#'*) continue ;; esac; patch -s -p1 < "debian/patches/$p"; done < debian/patches/series; \
  ./configure --prefix=/opt/jf --disable-everything --disable-programs --disable-doc --disable-x86asm --enable-gpl --enable-version3 > /dev/null; \
  make install-headers > /dev/null; \
  mkdir -p /opt/jf/lib/pkgconfig; \
  for l in avutil avcodec avformat swscale; do \
    v="$(/usr/lib/jellyfin-ffmpeg/ffmpeg -hide_banner -version | awk -v l="lib$l" '$1==l {gsub(/ /,""); split($0,a,"/"); sub("lib[a-z]+","",a[1]); print a[1]}')"; \
    [ -n "$v" ]; \
    printf 'Name: lib%s\nDescription: Jellyfin FFmpeg lib%s\nVersion: %s\nLibs: -L/usr/lib/jellyfin-ffmpeg/lib -l%s\nCflags: -I/opt/jf/include\n' "$l" "$l" "$v" "$l" > "/opt/jf/lib/pkgconfig/lib$l.pc"; \
  done; \
  mkdir -p /usr/local/share/snappier-server; \
  printf '%-16s %-15s %s %s\n' "FFmpeg" "GPL-3.0+" "https://github.com/jellyfin/jellyfin-ffmpeg" "jellyfin-ffmpeg8 ${JF} (Debian package, tag ${TAG})" > /usr/local/share/snappier-server/SOURCES

# Upstream Comskip (master), unchanged, linked to Jellyfin's libraries.
RUN set -eux; \
  git clone -q --depth=1 https://github.com/erikkaashoek/Comskip.git /tmp/comskip; \
  cd /tmp/comskip; ./autogen.sh > /dev/null; \
  PKG_CONFIG_PATH=/opt/jf/lib/pkgconfig LDFLAGS="-Wl,-rpath,/usr/lib/jellyfin-ffmpeg/lib" ./configure > /dev/null; \
  make -j"$(nproc)" comskip > /dev/null; \
  install -m 0755 comskip /usr/local/bin/comskip; \
  ldd /usr/local/bin/comskip | grep -E 'libav|libsw'; \
  ! ldd /usr/local/bin/comskip | grep -q 'not found'; \
  ! ldd /usr/local/bin/comskip | grep -E 'libav|libsw' | grep -vq /usr/lib/jellyfin-ffmpeg/lib/; \
  printf '%-16s %-15s %s %s\n' "Comskip" "GPL-2.0+" "https://github.com/erikkaashoek/Comskip" "commit $(git rev-parse HEAD), unmodified" >> /usr/local/share/snappier-server/SOURCES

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

COPY --from=comskip-build /etc/apt/keyrings/jellyfin.gpg /etc/apt/keyrings/jellyfin.gpg
RUN apt-get update && apt-get upgrade -y \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl jq unzip minisign tini tzdata procps libstdc++6 libargtable2-0 gosu \
 && echo "deb [signed-by=/etc/apt/keyrings/jellyfin.gpg] https://repo.jellyfin.org/debian trixie main" > /etc/apt/sources.list.d/jellyfin.list \
 && apt-get update && apt-get install -y --no-install-recommends jellyfin-ffmpeg8 \
 && rm -rf /var/lib/apt/lists/*
# NVIDIA: the NVIDIA Container Toolkit injects the driver when the container
# runs with runtime: nvidia. Intel and AMD drivers come with Jellyfin's FFmpeg.
ENV NVIDIA_VISIBLE_DEVICES=void \
    NVIDIA_DRIVER_CAPABILITIES=compute,video,utility

# FFmpeg: Jellyfin's, behind this image's wrapper.
RUN ln -s /usr/lib/jellyfin-ffmpeg/ffmpeg /usr/bin/ffmpeg.real \
 && ln -s /usr/lib/jellyfin-ffmpeg/ffprobe /usr/bin/ffprobe \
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
