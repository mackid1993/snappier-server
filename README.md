# Snappier Server for Docker

**Snappier is not affiliated with this package and will *not* provide support.**

[Snappier Server](https://snappierserver.app) is the companion server for the
**Snappier IPTV** app on Apple TV, iPhone and iPad. It records, gathers your
channels, films and shows into one playlist, and supplies the TV guide. You
watch in the app; the server's web dashboard is for setup and management.

This image runs Snappier Server in Docker on Intel/AMD (`amd64`) and ARM
(`arm64`). It is built on
[RyDizz214/snappier-server-docker](https://github.com/RyDizz214/snappier-server-docker)
(see [Credits](#credits-and-thanks)).

## What this image adds

- **Always the latest Snappier release, no image update needed.** The image
  doesn't contain Snappier Server. On every start it installs the release you
  choose (`stable`, `beta` or an exact version) from snappierserver.app. A
  build is downloaded once; later starts reuse it until there is a newer
  release. A restart is all it takes to update.
- **Every download is verified** with the publisher's minisign signature
  before it runs. If the site is down, the last verified build starts.
- **GPU acceleration for Intel, AMD and NVIDIA.** Commercial detection
  (Comskip) decodes on the GPU through VA-API (Intel, AMD) or NVDEC
  (NVIDIA), and any video encode goes to Quick Sync, VA-API or NVENC. See
  [GPU acceleration](#gpu-acceleration).
- **Works on your network out of the box:** port `8000`, reachable from the
  app, and `PUBLIC_BASE_URL` for setups behind a VPN.
- **A fresh install just works, and keeps everything.** The whole data folder
  is mounted, so nothing Snappier writes is lost on a re-create (guide
  catalog, metadata database, settings). Mounting `config.json` on its own
  makes Docker create a directory on a fresh install, and the server
  restart-loops.
- **Recordings ride out an outage.** When a channel drops in the middle of
  a recording (a router restart, a provider hiccup), the recording waits and
  carries on in the same file when the channel is back, until the show ends.
  See [Recordings and outages](#recordings-and-outages).
- **Commercial scans are finished after a restart.** A Comskip scan that a
  container stop cut short is run again at the next start.
- **Comskip on a set number of threads.** Each commercial scan decodes on
  `COMSKIP_THREADS` threads (4 unless you change it), so a scan finishes
  quickly without taking over the host. See
  [Commercial detection](#commercial-detection).
- **A redistributable FFmpeg** (no non-free components) and a smaller image.
- **Monthly rebuilds** on the 1st with a fresh Ubuntu base, every package
  upgraded and the newest FFmpeg, codec libraries and Comskip, built without a
  cache, so security fixes arrive on their own. Pull `latest` to get them.

The original's push notifications, metadata fixer and catch-up extension are
not included; see
[what changed](#what-changed-from-the-original-file-by-file).

---

## Install

You need Docker with Docker Compose v2
([install Docker](https://docs.docker.com/engine/install/)).

There are two setups. Each is complete on its own: one compose file and its
own `.env`. Pick one:

- **Without a VPN** (below).
- **[With a VPN](#vpn-optional)**, where all of Snappier's traffic goes
  through gluetun.

1. Make a folder named `snappier-server` and save these two files in it.
   Every setting has a default, so neither needs editing to start. Keep
   `.env` private (`chmod 600 .env`).

<details>
<summary><code>docker-compose.yml</code></summary>

```yaml
########################################
# Snappier Server, without a VPN
#
# Save this file and .env in one folder, then run: docker compose up -d
# For the VPN setup use docker-compose.vpn.yml with its own .env instead.
#
# Pulls the pre-built multi-arch image from GHCR.
########################################

services:
  snappier-server:
    image: ghcr.io/mackid1993/snappier-server:${SNAPPIER_IMAGE_TAG:-latest}
    container_name: snappier-server
    restart: unless-stopped

    # [mackid1993] GPU acceleration (see "GPU acceleration" in the README).
    runtime: ${DOCKER_RUNTIME:-runc} # NVIDIA only. Set DOCKER_RUNTIME=nvidia. Requires the NVIDIA driver and NVIDIA Container Toolkit on the host
    devices:
      - ${GPU_DEVICE:-/dev/null} # Intel or AMD only. Set GPU_DEVICE=/dev/dri. The default /dev/null always exists and does nothing

    ports:
      # [mackid1993] On your network, so the Snappier IPTV app can reach it
      - "${HOST_PORT:-8000}:8000"

    env_file:
      - .env

    environment:
      # [mackid1993] Snappier Server build, installed at container start:
      #   stable (default), beta, or an exact release such as 2.0.8-2 (2.0.7 or newer)
      SNAPPIER_VERSION: "${SNAPPIER_VERSION:-stable}"
      TZ: "${TZ:-UTC}"
      # [mackid1993] Snappier's own settings (TV guide, remux, commercial
      # detection, download limits) are set in its dashboard and kept in
      # config.json. They are not passed in here.

    volumes:
      # [mackid1993] The whole data folder (config.json, PVR, epg, logs,
      # Recordings, Movies, TVSeries, the Xtream catalog and the downloaded
      # Snappier builds in .snappier-cli). Defaults to ./data beside this
      # file; override DATA_DIR in .env. Mounting config.json on its own, as
      # the original does, makes Docker create a directory on a fresh install
      # and the server restart-loops.
      - ${DATA_DIR:-./data}:/root/SnappierServer
      - ${DATA_DIR:-./data}/certs:/opt/SnappierServer/certs:ro

networks:
  default:
    enable_ipv6: false
```

</details>

<details>
<summary><code>.env</code></summary>

```sh
# ============================================================
# Snappier Server — .env for docker-compose.yml (no VPN)
#
# Save as .env next to docker-compose.yml. Nothing here is required for
# first boot; Snappier comes up with safe defaults.
# ============================================================

# ---------- Image ----------
# Which pre-built image tag to pull from GHCR ("latest" for always-current).
SNAPPIER_IMAGE_TAG=latest

# [mackid1993] Snappier Server build, downloaded and signature-checked at
# container start. A build is downloaded once and cached in
# $DATA_DIR/.snappier-cli; later starts only download when a newer release
# exists.
#   stable    latest stable release (default)
#   beta      latest beta
#   2.0.8-2   that exact release (2.0.7 or newer; older releases
#             do not work with this image)
SNAPPIER_VERSION=stable

# [mackid1993] GPU acceleration (Comskip decoding, FFmpeg). Leave both unset
# for CPU only.
#   Intel or AMD: GPU_DEVICE=/dev/dri
#   NVIDIA:       DOCKER_RUNTIME=nvidia  (needs the NVIDIA Container Toolkit)
GPU_DEVICE=
DOCKER_RUNTIME=

# [mackid1993] Threads each Comskip scan decodes with (default 4; 0 leaves it
# to Comskip). Raise it for faster scans on a large CPU.
#COMSKIP_THREADS=4

# ---------- Core ----------
# [mackid1993] Port for the web UI and the Snappier IPTV app, on your network
# (the container always listens on 8000).
HOST_PORT=8000

# IANA timezone. See: https://en.wikipedia.org/wiki/List_of_tz_database_time_zones
# Leave as UTC if unsure.
TZ=UTC

# API token. LEAVE BLANK — Snappier auto-generates one on first launch and
# stores it in data/config.json. Find it in the Dashboard Settings or in
# config.json after the container starts.
#
# Only set this if you want to PIN a specific token across rebuilds.
# Setting it here will overwrite whatever Snappier generates.
SNAPPIER_API_TOKEN=

# Host directory holding all persistent data (recordings, movies, series, epg,
# logs, config). Will be created on first boot. Relative paths are resolved
# against the directory containing docker-compose.yml.
DATA_DIR=./data
```

</details>

2. In that folder, start it:

   ```bash
   docker compose up -d
   ```

3. Open **`http://<docker-host-ip>:8000`** in a browser. The dashboard walks
   you through adding your IPTV provider and connecting the Snappier IPTV
   app, which uses the same address.

4. In the dashboard's **Settings**, switch on what you want: **Enable EPG**
   for the TV guide, **Enable Remux** to save recordings as `.mkv`, and
   **Enable Commercial Skipping**. These are Snappier's own settings. They
   are saved in `config.json` in the data folder and survive updates; they
   are not set in `.env`.

The settings most people change in `.env`:

| Variable | Default | What it does |
|---|---|---|
| `SNAPPIER_VERSION` | `stable` | Which Snappier Server to run: `stable`, `beta`, or an exact release (2.0.7 or newer) such as `2.0.8-2`. See [Versions and updates](#versions-and-updates). |
| `HOST_PORT` | `8000` | Port for the dashboard and the app. |
| `TZ` | `UTC` | Your timezone (for example `America/New_York`), used for recording times. |
| `DATA_DIR` | `./data` | Where settings, the guide, logs and recordings are kept. See [Your files](#your-files). |
| `GPU_DEVICE` / `DOCKER_RUNTIME` | empty | GPU acceleration. See [GPU acceleration](#gpu-acceleration). |

After changing `.env`, apply it with `docker compose up -d`.

---

## Versions and updates

There are two separate things to keep current:

| What | How it updates |
|---|---|
| **Snappier Server** (the app) | Restart the container: `docker compose restart`. It installs the newest release for your `SNAPPIER_VERSION`, or keeps the current one if nothing is newer. |
| **The image** (Ubuntu, FFmpeg, Comskip, scripts) | Rebuilt on the 1st of each month. Update with `docker compose pull && docker compose up -d`. |

`SNAPPIER_VERSION` values:

- `stable`: the latest stable release (recommended).
- `beta`: the latest beta, for new features and fixes before they reach
  stable.
- An exact release such as `2.0.8-2`: stays on that build. Use it to roll
  back or to hold a version.

> **This image needs Snappier Server 2.0.7 or newer.** Older releases rely on
> helpers this image no longer carries (the metadata fixer, the catch-up
> extension, the Comskip and catch-up stopgaps), so an exact release below
> 2.0.7 is not supported. `stable` and `beta` are both newer.

To see what is running and whether a start downloaded anything:

```bash
docker logs snappier-server 2>&1 | grep snappier-select
```

`running Snappier Server 2.0.8-2 (SNAPPIER_VERSION=beta)` alone means the
cached build started. `downloading` and `signature verified` before it mean a
new release was installed. Downloaded builds are kept in
`DATA_DIR/.snappier-cli` (the newest three).

---

## Your files

Everything is kept under `DATA_DIR` (`./data` beside the compose file by
default):

```
data/
├── Recordings/     # Recordings
├── Movies/         # Downloaded movies
├── TVSeries/       # Downloaded series
├── PVR/            # Recording rules and schedules
├── epg/            # Cached TV guide
├── logs/           # Server and FFmpeg logs
├── Xtream/         # Provider channel catalog
├── .snappier-cli/  # Downloaded Snappier Server builds (newest three)
└── config.json     # Snappier's settings, including the API token
```

Back up `config.json` and `PVR/` to keep your setup and recording rules.


**API token.** Snappier creates one on first start and logs where to find it
(`docker logs snappier-server | grep -i token`): in the dashboard's
preferences, or as `api_token` in `config.json`. Only set `SNAPPIER_API_TOKEN`
in `.env` if you want to pin your own.

---

## VPN (optional)

This setup runs [gluetun](https://github.com/qdm12/gluetun) next to Snappier
and sends all of Snappier's traffic (provider logins, guides, streams,
recordings) through your VPN. If the tunnel drops, gluetun blocks traffic
instead of leaking it. It works with 40+ VPN providers. It replaces the setup
above; it is not added on top of it.

1. Make a folder named `snappier-server` and save these two files in it.
   Keep `.env` private (`chmod 600 .env`).

<details>
<summary><code>docker-compose.vpn.yml</code></summary>

```yaml
########################################
# Snappier Server, through a VPN (gluetun)
#
# A complete setup on its own (not an overlay): save this file and its .env
# in one folder, then run:
#   docker compose -f docker-compose.vpn.yml up -d
#
# All of Snappier's traffic (provider logins, guides, streams, recordings)
# goes through gluetun. If the tunnel drops, gluetun blocks traffic rather
# than leaking it. gluetun supports 40+ VPN providers; set yours in .env
# (VPN_SERVICE_PROVIDER, VPN_TYPE and its auth variables). Every variable in
# .env is passed to gluetun, so any gluetun setting works without editing
# this file. Provider reference: https://github.com/qdm12/gluetun-wiki
########################################

services:
  gluetun:
    image: qmcgaw/gluetun:latest
    container_name: snappier-gluetun
    init: true
    restart: unless-stopped
    cap_add:
      - NET_ADMIN
    devices:
      - /dev/net/tun:/dev/net/tun
    # Snappier's ports are published here because snappier-server shares
    # gluetun's network.
    ports:
      # [mackid1993] On your network, so the Snappier IPTV app can reach it
      - "${HOST_PORT:-8000}:8000"
    env_file:
      - .env
    environment:
      # Let connections to Snappier's port through gluetun's firewall
      FIREWALL_INPUT_PORTS: "${FIREWALL_INPUT_PORTS:-8000}"
    volumes:
      - ${GLUETUN_DIR:-./gluetun}:/gluetun
    # [mackid1993] gluetun's own health check decides when the tunnel is up; a
    # ping to a public address failed on VPNs that drop ICMP and kept Snappier
    # from starting.

  snappier-server:
    image: ghcr.io/mackid1993/snappier-server:${SNAPPIER_IMAGE_TAG:-latest}
    container_name: snappier-server
    restart: unless-stopped

    # [mackid1993] GPU acceleration (see "GPU acceleration" in the README).
    runtime: ${DOCKER_RUNTIME:-runc} # NVIDIA only. Set DOCKER_RUNTIME=nvidia. Requires the NVIDIA driver and NVIDIA Container Toolkit on the host
    devices:
      - ${GPU_DEVICE:-/dev/null} # Intel or AMD only. Set GPU_DEVICE=/dev/dri. The default /dev/null always exists and does nothing

    # Route all traffic through gluetun
    network_mode: service:gluetun
    depends_on:
      gluetun:
        condition: service_healthy
    labels:
      - com.centurylinklabs.watchtower.depends-on=snappier-gluetun

    env_file:
      - .env

    environment:
      # [mackid1993] Snappier Server build, installed at container start:
      #   stable (default), beta, or an exact release such as 2.0.8-2 (2.0.7 or newer)
      SNAPPIER_VERSION: "${SNAPPIER_VERSION:-stable}"
      TZ: "${TZ:-UTC}"
      # [mackid1993] Snappier's own settings (TV guide, remux, commercial
      # detection, download limits) are set in its dashboard and kept in
      # config.json. They are not passed in here.

    volumes:
      # [mackid1993] The whole data folder (config.json, PVR, epg, logs,
      # Recordings, Movies, TVSeries, the Xtream catalog and the downloaded
      # Snappier builds in .snappier-cli). Defaults to ./data beside this
      # file; override DATA_DIR in .env. Mounting config.json on its own, as
      # the original does, makes Docker create a directory on a fresh install
      # and the server restart-loops.
      - ${DATA_DIR:-./data}:/root/SnappierServer
      - ${DATA_DIR:-./data}/certs:/opt/SnappierServer/certs:ro

networks:
  default:
    enable_ipv6: false
```

</details>

<details>
<summary><code>.env</code></summary>

```sh
# ============================================================
# Snappier Server — .env for docker-compose.vpn.yml (with a VPN)
#
# Save as .env next to docker-compose.vpn.yml. Fill in PUBLIC_BASE_URL and
# the VPN section at the end (marked [REQUIRED]); everything else has safe
# defaults.
# ============================================================

# ---------- Image ----------
# Which pre-built image tag to pull from GHCR ("latest" for always-current).
SNAPPIER_IMAGE_TAG=latest

# [mackid1993] Snappier Server build, downloaded and signature-checked at
# container start. A build is downloaded once and cached in
# $DATA_DIR/.snappier-cli; later starts only download when a newer release
# exists.
#   stable    latest stable release (default)
#   beta      latest beta
#   2.0.8-2   that exact release (2.0.7 or newer; older releases
#             do not work with this image)
SNAPPIER_VERSION=stable

# [mackid1993] GPU acceleration (Comskip decoding, FFmpeg). Leave both unset
# for CPU only.
#   Intel or AMD: GPU_DEVICE=/dev/dri
#   NVIDIA:       DOCKER_RUNTIME=nvidia  (needs the NVIDIA Container Toolkit)
GPU_DEVICE=
DOCKER_RUNTIME=

# [mackid1993] Threads each Comskip scan decodes with (default 4; 0 leaves it
# to Comskip). Raise it for faster scans on a large CPU.
#COMSKIP_THREADS=4

# ---------- Core ----------
# [mackid1993] Port for the web UI and the Snappier IPTV app, on your network
# (the container always listens on 8000).
HOST_PORT=8000

# [REQUIRED]
# [mackid1993] Address the Snappier IPTV app uses to reach this server, e.g.
# http://192.168.1.50:8000. Required with the VPN: inside gluetun the
# server would otherwise give the app its internal Docker address and
# playback fails.
PUBLIC_BASE_URL=

# IANA timezone. See: https://en.wikipedia.org/wiki/List_of_tz_database_time_zones
# Leave as UTC if unsure.
TZ=UTC

# API token. LEAVE BLANK — Snappier auto-generates one on first launch and
# stores it in data/config.json. Find it in the Dashboard Settings or in
# config.json after the container starts.
#
# Only set this if you want to PIN a specific token across rebuilds.
# Setting it here will overwrite whatever Snappier generates.
SNAPPIER_API_TOKEN=

# Host directory holding all persistent data (recordings, movies, series, epg,
# logs, config). Will be created on first boot. Relative paths are resolved
# against the directory containing docker-compose.yml.
DATA_DIR=./data

# ============================================================
# VPN (gluetun)
#
# gluetun supports 40+ providers (NordVPN, Mullvad, ProtonVPN, PIA,
# Surfshark, AirVPN, ...). Pick yours and set the required vars.
# Full reference: https://github.com/qdm12/gluetun-wiki/tree/main/setup/providers
# ============================================================

# [REQUIRED]
# Provider name in lowercase. Examples: nordvpn | mullvad | protonvpn |
# private internet access | surfshark | airvpn | custom
VPN_SERVICE_PROVIDER=

# wireguard | openvpn (provider-dependent — check gluetun docs)
VPN_TYPE=wireguard

# --- WireGuard auth (when VPN_TYPE=wireguard) ---
# Most providers: just the private key. Mullvad/AirVPN also need addresses.
WIREGUARD_PRIVATE_KEY=
#WIREGUARD_PRESHARED_KEY=
#WIREGUARD_ADDRESSES=

# --- OpenVPN auth (when VPN_TYPE=openvpn) ---
#OPENVPN_USER=
#OPENVPN_PASSWORD=

# --- Server selection (all optional, all provider-dependent) ---
# Country / region / city / hostname filters. Leave blank for "any server".
SERVER_COUNTRIES=
SERVER_CITIES=
#SERVER_REGIONS=
#SERVER_HOSTNAMES=

# gluetun's own folder (its settings and, for a custom provider,
# wireguard/wg0.conf). Relative paths are resolved against this folder.
GLUETUN_DIR=./gluetun

# --- gluetun runtime knobs ---
# Ports allowed through gluetun's firewall (must include 8000 for Snappier).
FIREWALL_INPUT_PORTS=8000
# gluetun HTTP control server (off 8000 to avoid colliding with snappier-server).
HTTP_CONTROL_SERVER_ADDRESS=:8001
# Networks that stay outside the tunnel, if devices on them can't reach the
# server (for example your LAN and Tailscale: 192.168.1.0/24,100.64.0.0/10).
FIREWALL_OUTBOUND_SUBNETS=
DNS_PLAINTEXT_ADDRESS=9.9.9.9
BLOCK_MALICIOUS=off
HTTPPROXY=off
```

</details>

2. Fill in the `[REQUIRED]` lines in `.env`:

   - `PUBLIC_BASE_URL`: the address the app uses, such as
     `http://192.168.1.50:8000`. Behind the VPN the server can't see your
     network address and would hand the app its internal Docker address, so
     playback would fail.
   - Your VPN provider at the end of the file. For example, Mullvad over
     WireGuard:

     ```sh
     VPN_SERVICE_PROVIDER=mullvad
     VPN_TYPE=wireguard
     WIREGUARD_PRIVATE_KEY=<your key>
     SERVER_COUNTRIES=Sweden
     ```

     Your provider's variable names are in the
     [gluetun wiki](https://github.com/qdm12/gluetun-wiki/tree/main/setup/providers).

3. In that folder, start it:

   ```bash
   docker compose -f docker-compose.vpn.yml up -d
   ```

   The everyday commands below work the same with
   `-f docker-compose.vpn.yml` added after `docker compose`.

The VPN settings beyond the main table:

| Variable | Default | What it does |
|---|---|---|
| `PUBLIC_BASE_URL` | empty | Required. The address the app uses, such as `http://192.168.1.50:8000`. |
| `VPN_SERVICE_PROVIDER`, `VPN_TYPE`, `WIREGUARD_PRIVATE_KEY`, ... | empty, `wireguard` | Your VPN provider and its login. Any [gluetun setting](https://github.com/qdm12/gluetun-wiki) works here. |
| `FIREWALL_OUTBOUND_SUBNETS` | empty | Networks that stay outside the tunnel, if devices on them can't reach the server. For example `192.168.1.0/24,100.64.0.0/10` for your LAN and Tailscale. |
| `GLUETUN_DIR` | `./gluetun` | gluetun's own folder. |

Snappier Server also has its own VPN/proxy setting (dashboard: **Settings →
IPTV Provider → Send provider traffic through a VPN or proxy**). Use that or
gluetun, not both.

---

## GPU acceleration

Commercial detection is the heaviest job in this container: Comskip decodes
every finished recording in full. With a GPU passed in, it decodes on the GPU.
The container detects the GPU itself and uses it like this:

| GPU | Set in `.env` | Comskip decodes with | A video encode uses |
|---|---|---|---|
| Intel (Broadwell and newer) | `GPU_DEVICE=/dev/dri` | VA-API | Quick Sync |
| AMD | `GPU_DEVICE=/dev/dri` | VA-API | VA-API |
| NVIDIA | `DOCKER_RUNTIME=nvidia` | NVDEC | NVENC |

- Comskip's VA-API decoding is added by this image's build
  (`comskip-vaapi.patch`). If a GPU run ever fails, the scan is repeated on
  the CPU, so you never lose the markers. On a 12th-gen Intel iGPU a scan
  used about 40% less CPU and found the same breaks to the hundredth of a
  second.
- Snappier Server does not re-encode video today: recording, remuxing,
  catch-up downloads and live playback copy the stream. If an FFmpeg call
  does encode video with x264 or x265, it is moved to the GPU above, with
  x264-only options translated. There is no setting to turn that off.
- `SNAPPIER_GPU=intel`, `amd`, `nvidia` or `none` in `.env` overrides the
  detection, for hosts where it guesses wrong.
- NVIDIA needs the NVIDIA driver and the
  [NVIDIA Container Toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html)
  on the host.
- Quick Sync exists for `amd64` only; on `arm64` the image has VAAPI and
  NVIDIA.
- Recording and remuxing copy the stream without re-encoding, so they barely
  use the CPU with or without a GPU.

Check that the GPU works (Intel or AMD); it prints `GPU-OK`:

```bash
docker exec snappier-server ffmpeg.real -hide_banner -loglevel error -init_hw_device vaapi=va:/dev/dri/renderD128 -f lavfi -i testsrc2=size=1920x1080:rate=30 -t 3 -vf format=nv12,hwupload -c:v h264_vaapi -f null - && echo GPU-OK
```

After a recording finishes, confirm Comskip used it (look for
`decoding on the GPU`):

```bash
grep -a "comskip-wrapper" data/logs/server.log | tail -3
```

---

## Commercial detection

With **Enable Commercial Skipping** switched on in the dashboard's Settings,
Comskip runs on each finished recording and writes a `.edl` file next to it
marking the commercial breaks, which players use to skip them. It takes a few
minutes per recording; use a GPU to take most of the load off the CPU. The
image has its own Comskip and tuning file. To use a tuning file of your own,
put it in the data folder and set `COMSKIP_INI` in `.env` to its path inside
the container (the data folder is `/root/SnappierServer` there).

Each scan decodes on 4 threads. To change that, set `COMSKIP_THREADS` in
`.env` (for example `COMSKIP_THREADS=8` for a faster scan on a large CPU, or
`2` on a small one; `0` leaves it to Comskip) and recreate the container. It
applies on the GPU as well: with a GPU passed in, the threads feed the GPU
decoder.

Snappier Server starts the scan when a recording ends and does not start it
again after a restart. If the container is stopped in the middle of a scan,
this image runs that scan again about a minute after the next start
(`logs/comskip_resume.log` in the data folder says what it picked up).

---

## Recordings and outages

Snappier Server records a live channel with FFmpeg and tells it to give up
after a few seconds without the channel. A recording that lost its channel
for a minute used to end there, and the rest of the show was not recorded.

In this image a recording of a live channel keeps going:

- A drop of up to about 50 seconds is ridden out inside the same FFmpeg run.
- For anything longer, FFmpeg is started again and what it records is added
  to the end of the same file. It tries after 1, 2, 4, 8 and 16 seconds and
  then every 30 seconds, until Snappier ends the recording: at the show's
  end, or after its padding if you have set any.

The recording is one file with a jump where the outage was: nothing can be
recorded while the channel is away. It converts to `.mkv` as usual.

This covers the channel going away while the container keeps running. A
restart of the container itself in the middle of a recording is handled by
Snappier Server, which takes the recording up again when it is back.

Three settings tune it. None is in `.env` to begin with; to change one, add
its line to `.env`. Most people should leave them alone.

**`LIVE_RESTART_WAIT_MAX`** (default `30`): how often, in seconds, to check
for the channel once it has been gone a while. It is a pace, not a time
limit. The recording never gives up by itself; it ends when the show ends.

- With `30`, a recording is back at most 30 seconds after its channel
  returns, and an hour-long outage costs about 120 small requests.
- Lower it (for example `10`) to be back sooner, at the price of more
  requests to your provider during an outage.
- Raise it (for example `60`) if your provider limits how often you may ask.

**`LIVE_RECONNECT_DELAY_MAX`** (default `30`): how long FFmpeg itself keeps
trying before it is started again. `30` means about 50 seconds. A drop
shorter than that is ridden out with no join in the recording at all.

- Leave it at `30` unless you have a reason.
- Set it to `0` to switch the whole feature off. Recordings then end when
  their channel drops, as Snappier records by default.

**`LIVE_READ_TIMEOUT`** (default `30`): how many seconds a recording waits
for video before it hangs up and connects again. Snappier's own value is 10.
Some channels arrive in bursts, one piece every few seconds, and at 10 a
single late piece made the recorder reconnect, which leaves a join in the
recording (a few seconds repeated or missing, and a broken picture for a
moment). At `30` a late piece is simply recorded late.

- Leave it at `30` unless recordings of one channel show such joins; then
  try `45` or `60`.
- The price of a higher number is that a channel that is really gone is
  noticed that many seconds later.

Catch-up, film and series downloads are not changed.

---

## Everyday commands

Run these in the folder with the compose file. For the VPN setup, add
`-f docker-compose.vpn.yml` after `docker compose`:

```bash
docker compose up -d                                 # start, or apply .env changes
docker compose restart                               # restart (picks up a new Snappier release)
docker compose pull && docker compose up -d          # update the image
docker compose logs -f snappier-server               # follow the server's log
docker compose down                                  # stop and remove the containers (your data stays)
```

---

## Troubleshooting

<details>
<summary>The dashboard or the app can't reach the server</summary>

- Use the Docker host's IP and `HOST_PORT` (default `8000`):
  `http://<docker-host-ip>:8000`.
- Make sure the host's firewall allows that port from your network.
- With the VPN, see the `FIREWALL_OUTBOUND_SUBNETS` note under [VPN](#vpn-optional).

</details>

<details>
<summary>The dashboard works but playback in the app fails (VPN)</summary>

Set `PUBLIC_BASE_URL` in `.env` to the address the app uses, such as
`http://192.168.1.50:8000`, then `docker compose up -d`. Restart the app so it
fetches fresh stream addresses.

</details>

<details>
<summary>The server doesn't start after a restart</summary>

Check the selector's lines in the log:

```bash
docker logs snappier-server 2>&1 | grep snappier-select
```

- `could not reach https://snappierserver.app ... and no verified build is
  cached`: the first start needs internet access to download Snappier
  Server. Check the host's (or the VPN's) connection; the container retries
  on every restart.
- `SNAPPIER_VERSION must be stable, beta or a release`: fix the value in
  `.env`.
- `SIGNATURE CHECK FAILED`: the download didn't match the publisher's
  signature and was not used. Try again later.

</details>

<details>
<summary>Commercial detection uses a lot of CPU</summary>

Pass in a GPU (see [GPU acceleration](#gpu-acceleration)), or switch
**Enable Commercial Skipping** off in the dashboard's Settings if you don't
skip commercials.

</details>

<details>
<summary>Start over</summary>

```bash
docker compose down
docker compose pull
docker compose up -d
```

To also reset Snappier's settings, delete `data/config.json` before starting.
Deleting the whole `data/` folder **also deletes your recordings**.

</details>

---

## Advanced

<details>
<summary>Build the image yourself</summary>

The compose files only pull the published image; they do not build. To use
an image you built yourself, build it from a clone of the repository under
the same name, then start as usual:

```bash
docker build -t ghcr.io/mackid1993/snappier-server:latest .
docker compose up -d
```

Compose uses the image you built as long as you don't run
`docker compose pull`.

The FFmpeg stage compiles the newest FFmpeg release and checks its signature;
pass `--build-arg FFMPEG_VERSION=9.1` (or another release) to build that one.

</details>

<details>
<summary>Every variable</summary>

Each setup's `.env` (under [Install](#install) and [VPN](#vpn-optional)) has
the settings a setup needs. These are also read if you add them to `.env`:

| Variable | Default | What it does |
|---|---|---|
| `COMSKIP_THREADS` | `4` | Threads each commercial scan decodes with, on the GPU or the CPU. `0` leaves it to Comskip. See [Commercial detection](#commercial-detection). |
| `COMSKIP_INI` | the image's own file | A Comskip tuning file of your own. See [Commercial detection](#commercial-detection). |
| `SNAPPIER_GPU` | detected | `intel`, `amd`, `nvidia` or `none`, for a host where the GPU detection guesses wrong. `none` keeps everything on the CPU. See [GPU acceleration](#gpu-acceleration). |
| `SNAPPIER_GPU_NODE` | first render node | The `/dev/dri/renderD*` node to use when the host passes in more than one. |
| `LIVE_RESTART_WAIT_MAX`, `LIVE_RECONNECT_DELAY_MAX`, `LIVE_READ_TIMEOUT` | `30` each | See [Recordings and outages](#recordings-and-outages). |
| `CATCHUP_AUDIO_BITRATE` | `384k` | Audio bitrate when converting a recording to `.mkv` has to re-encode its audio (the name is kept from the original image). |

Snappier Server itself also reads these (only when it starts, so recreate the
container after changing them):

| Variable | Default | What it does |
|---|---|---|
| `SNAPPIER_COMSKIP_AT_ONCE` | `2` | How many Comskip scans run at the same time. |
| `SNAPPIER_RECORDING_SILENCE_SECONDS` | `10` | Seconds without data from the provider before a recording closes the connection and carries on in a new part. |

The compose files read `SNAPPIER_IMAGE_TAG`, `SNAPPIER_VERSION`, `GPU_DEVICE`,
`DOCKER_RUNTIME`, `HOST_PORT`, `TZ`, `DATA_DIR` and, for the VPN setup,
`GLUETUN_DIR` and `FIREWALL_INPUT_PORTS`; each setup's `.env` describes them.
The VPN's own settings are gluetun's, described in its `.env` and the
[gluetun wiki](https://github.com/qdm12/gluetun-wiki).

Everything else is set in Snappier's dashboard.

</details>

---

## Credits and thanks

This image is built on
**[RyDizz214/snappier-server-docker](https://github.com/RyDizz214/snappier-server-docker)**.
The entrypoint, helper scripts, FFmpeg and Comskip
wrappers and the compose files are his work, used here with credit (the
source commit is recorded in [`UPSTREAM`](UPSTREAM)). A big thank you to
RyDizz214 for all the hard work that went into his container; it is the
foundation of everything here. If you prefer the original, please use his
image.

Snappier IPTV and Snappier Server are made by the Snappier developer
([snappierserver.app](https://snappierserver.app),
[snappieriptv.app](https://snappieriptv.app)). This repository only packages
the server for Docker. Snappier Server is downloaded from its official site
and remains under its own license.

### Switching from the original image

Your existing `data` folder works as is: it has the same folders this image
uses. The simplest switch is to use the compose file above with your `.env`
and add `SNAPPIER_VERSION`. To keep your own compose file instead, change the
image, add the variable, and mount the whole data folder:

```yaml
services:
  snappier-server:
    image: ghcr.io/mackid1993/snappier-server:latest
    environment:
      SNAPPIER_VERSION: "stable"   # or "beta", or e.g. "2.0.8-2"
    volumes:
      - ./data:/root/SnappierServer   # replaces the per-folder mounts
      - ./data/certs:/opt/SnappierServer/certs:ro
```

Your settings stay as they are. The original's guide, remux and commercial
detection variables are not read by this image: those are Snappier's own
settings, so check them once in the dashboard's Settings. For a GPU, add
the lines from [GPU acceleration](#gpu-acceleration).

### What changed from the original, file by file

- **Dockerfile:** no Snappier Server built in; the newest FFmpeg release
  (signature-checked) built with the
  same options minus `--enable-nonfree` and `libfdk_aac` (an FFmpeg build with
  those may not be redistributed), plus VAAPI, Quick Sync and NVENC/NVDEC;
  Intel and AMD GPU drivers; only FFmpeg's programs copied into the image;
  the static libraries current Ubuntu needs to build it.
- **`snappier-select.sh`** (new): installs the build chosen by
  `SNAPPIER_VERSION`, verifies it, caches it, then starts the original
  entrypoint.
- **Push notifications removed:** the notification webhook, the log monitor
  that fed it, the health watcher and the TMDB lookup for notifications are
  not in this image, with their variables and port `9080`. The log monitor
  read `server.log` in the data folder, which current Snappier releases no
  longer write, so no recording alert could fire. Snappier Server's own TMDB
  metadata is not affected.
- **Metadata fixer and catch-up extension removed:** `metadata_fixer.py`,
  `xtream_cache.py`, the comskip wrapper's sidecar renaming, and the FFmpeg
  wrapper's catch-up extension (`CATCHUP_EXTENSION_ENABLED`,
  `CATCHUP_BUFFER_MINUTES`) with its `-readrate 0`. Both read the provider's
  catch-up address from FFmpeg's command line, which Snappier Server 2.0.7 and
  newer no longer pass (FFmpeg reads from the server's own relay), and the
  server now names catch-up downloads and pads catch-up recovery itself.
- **`entrypoint.sh`:** a `config.json` that cannot be read is left untouched
  instead of being replaced by a file holding only the API token, and the
  token is written through a temporary file.
- **`entrypoint.sh`:** the port inside the container, the folders and the
  shutdown wait are fixed values; the helpers' logs are written to `logs/` in
  the data folder; the searches for the server program under other names are
  removed, since `snappier-select.sh` always installs it in one place.
- **`entrypoint.sh`:** the TV guide, guide interval, guide sources and remux
  switches are no longer passed to the server at start. They are Snappier's
  own settings, set in its dashboard; passed in at every start, they
  overwrote what the dashboard had saved.
- **`ffmpeg-wrapper.sh`:** uses FFmpeg's built-in AAC encoder where
  `libfdk_aac` is requested, at the same bitrate and channel count.
- **`ffmpeg-wrapper.sh`:** a recording of a live channel keeps going when its
  channel drops, until the show ends
  ([Recordings and outages](#recordings-and-outages)).
- **`ffmpeg-wrapper.sh`:** the rewrite of the server's FFmpeg arguments for
  live playback in the dashboard (`HLS_OPTIMIZE_ENABLED`) is removed; the
  server's own arguments are used as they are.
- **Host FFmpeg mode removed:** `docker-compose.host-ffmpeg.yml`,
  `ffmpeg-host-shim.sh`, `ffprobe-wrapper.sh` and the `USE_HOST_FFMPEG` build
  argument. The image always uses the FFmpeg it builds.
- **`scripts/comskip-wrapper.sh`:** decodes on an Intel or NVIDIA GPU when one
  is present, with a CPU retry.
- **`scripts/comskip_resume.sh`** (new): runs again the commercial scans a
  container stop cut short.
- **`docker-compose.yml`, `docker-compose.vpn.yml`, `example.env`,
  `example.vpn.env`:** the VPN setup is a complete compose file with its own
  `.env` instead of an overlay on the base file; the image
  name, `SNAPPIER_VERSION`, one mount for the whole data folder instead of
  per-folder mounts, the GPU lines, port `8000` on your network and
  `PUBLIC_BASE_URL`; the notification,
  Pushover, health watcher and `ALLOW_HTTP_HOSTS` settings and the unused
  `SNAPPIER_SERVER_VERSION` build argument are removed. Settings that
  Snappier's dashboard has are no longer variables: `ENABLE_EPG`,
  `EPG_INTERVAL_HOURS`, `EPG_URLS_JSON`, `ENABLE_REMUX`, `ENABLE_COMSKIP`,
  `DOWNLOAD_SPEED_LIMIT_MBS` and `USE_CURL_TO_DOWNLOAD`. `SNAPPIER_DOMAIN`,
  which nothing read, is removed, and `COMSKIP_PATH`, `COMSKIP_INI` and the
  Node.js memory options are set inside the image.
- **Workflows** (new): the monthly and manual multi-arch build, and a weekly
  keepalive commit so the schedule stays enabled.

Changed and added lines in his files are marked `[mackid1993]`. Apart from
those, and the parts taken out (notifications, the settings switches in
`entrypoint.sh`, the dashboard playback rewrite in `ffmpeg-wrapper.sh` and
the host FFmpeg mode in the Dockerfile), what remains of his files is as he
wrote it.

## License

mackid1993's work in this repository is under the [0BSD license](LICENSE):
use it for anything, with no conditions, provided as is with no warranty and
no liability. The files from RyDizz214's repository (see [`UPSTREAM`](UPSTREAM)),
Snappier Server itself (see <https://snappierserver.app>) and the third-party
software in the image (FFmpeg, x264, x265, Comskip and others) remain under
their own licenses; [NOTICE](NOTICE) lists what the license covers. Each
image records the exact source of everything compiled into it in
`/usr/share/doc/snappier-server/SOURCES` (see NOTICE).
