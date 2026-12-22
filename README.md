# Snappier Server for Docker

> **This is an unofficial, community-maintained image. It is not affiliated with, endorsed by, or supported by
> Snappy Code, the developer of Snappier IPTV and Snappier Server. Please do not contact Snappy Code about this
> image. The image downloads and runs the official Snappier Server release and changes nothing in it.**
>
> **It is a personal project, shared as is, with no support. Issues, questions, feature requests and pull requests
> are not accepted (see [CONTRIBUTING.md](CONTRIBUTING.md)). Everything needed to run it is in this README.**

[Snappier Server](https://snappierserver.app) is the companion server for the **Snappier IPTV** app on Apple TV,
iPhone and iPad. It handles recordings, combines your channels, films and series into one playlist, and supplies the
TV guide. This image runs it in Docker on `amd64` and `arm64`.

> [!IMPORTANT]
> **Before you start: set `HOST_IP`.**
> Until `HOST_IP` in `.env` is set to this machine's LAN IP, the server is reachable **only from the machine itself**,
> and the Snappier IPTV app on your Apple TV, iPhone or iPad cannot connect.
> To find the LAN IP, run `hostname -I` on Linux, or look it up in your router's client list or your NAS's network
> settings. Then set it, for example `HOST_IP=192.168.1.50`.
> At every start, the top of `docker logs snappier-server` prints the address to use
> (`Dashboard and app address: ...`), with a note when only this machine can connect.
> See [Who can reach the server](#who-can-reach-the-server) for the other choices.

## Contents

- [Features](#features)
- [Install](#install)
- [Choosing PUID and PGID](#choosing-puid-and-pgid)
- [Who can reach the server](#who-can-reach-the-server)
- [VPN (optional)](#vpn-optional)
- [Versions and updates](#versions-and-updates)
- [Your files](#your-files)
- [GPU acceleration](#gpu-acceleration)
- [Commercial detection](#commercial-detection)
- [Recording stitcher (experimental, unsupported)](#recording-stitcher-experimental-unsupported)
- [On a VPS](#on-a-vps)
- [Everyday commands](#everyday-commands)
- [Troubleshooting](#troubleshooting)
- [Advanced](#advanced)
- [License](#license)
- [Thanks](#thanks)

---

## Features

- **You choose the Snappier Server build at runtime.** `SNAPPIER_VERSION` takes `stable`, `beta` or an exact release
  (2.0.7 or newer). The build is downloaded at start, checked against the publisher's minisign signature, and cached.
  If the download site is down, the last verified build starts. Releases older than 2.0.7 are refused.
- **Debian 13 (trixie) slim base.**
- **The newest FFmpeg in every image build.** Each build downloads the newest FFmpeg published by
  [BtbN](https://github.com/BtbN/FFmpeg-Builds), the project that FFmpeg's own
  [download page](https://ffmpeg.org/download.html) links to, and verifies its checksum. It is the `gpl-shared` package
  of FFmpeg's current development version, for both `amd64` and `arm64`, and the only FFmpeg in the image. Comskip is
  built from upstream source against it.
- **GPU support for Intel, AMD and NVIDIA.** Video encodes go to Quick Sync (Intel), VA-API (AMD) or NVENC (NVIDIA).
  Each encoder is tested once with a single frame, and an encode the GPU cannot do stays on the CPU. Comskip decodes
  with Quick Sync on Intel and NVDEC on NVIDIA; a GPU scan that fails is run again on the CPU. On AMD, Comskip runs on
  the CPU. Stream copies never touch the GPU, and that covers everything Snappier Server does today: recording,
  remuxing and catch-up.
- **Comskip thread count** set with `COMSKIP_THREADS` (default 4).
- **Interrupted commercial scans are finished.** Snappier Server only starts a scan when a recording finishes, so a
  scan cut short by a container stop would never complete. This image runs it again at the next start. Each
  recording is retried once.
- **Safer conversion to `.mkv`.** A recording is first converted in one stream-copy run that keeps the original audio.
  If that fails, it runs once more with the audio re-encoded to AAC and every other stream copied, keeping audio and
  video in sync. Free disk space is checked against the recording's size before starting, and half-written files are
  removed. Provider logins in the command lines are masked in `logs/ffmpeg_wrapper.log`.
  The new file replaces nothing until it is checked: it must hold the video and the sound of the whole recording and be
  written to the disk. If anything cannot be checked, the conversion counts as failed and the original `.ts` stays.
  Details are in `logs/ffmpeg_wrapper.log`.
- **Not root.** The server runs as `PUID`:`PGID` (default `1000`:`1000`). At every start, ownership in the data folder
  is checked and fixed, then a write test runs. The user joins the group that owns `/dev/dri`.
- **Closed by default.** The port is published only on `127.0.0.1` until you set `HOST_IP`. This matters because
  Docker's published ports bypass `ufw`.
- **Optional memory limit** with `MEM_LIMIT`, off by default.
- **Optional VPN setup** with gluetun: all of Snappier's traffic goes through the tunnel.
- **Clean `docker logs`.** Each start prints one short summary (user and permissions, Snappier Server version and
  update status, the address to connect to), and health check lines and per-provider guide fetch lines are filtered
  out of the server's output.
- **Fewer split recordings.** Many IPTV providers send live TV in lumps, with normal pauses of 10 to 20 seconds. This
  image lets a recording wait 30 seconds, instead of 10, before Snappier Server (2.0.8 and newer) reconnects and starts
  a new file. See [Troubleshooting](#troubleshooting).
- **Monthly rebuilds** on the 1st of each month, without a build cache, with the newest FFmpeg, packages and sources.
  Build-time tests fail the build if the wrappers, the helpers or the start-up script misbehave.
- **Every image is tested before it is published.** The finished image must start Snappier Server, its web page must
  answer, and a test recording must work, on both `amd64` and `arm64`. If anything fails, nothing is published and
  `latest` stays as it was.

---

## Install

This is the setup without a VPN. For the VPN setup, see [VPN (optional)](#vpn-optional); it replaces this one.

You need Docker with Docker Compose v2 ([install Docker](https://docs.docker.com/engine/install/)).

1. Make a folder, for example `snappier-server`.
2. Save `docker-compose.yml` in it, and save `example.env` in it as `.env`. Both files are below.
3. Edit `.env`:
   - Set `HOST_IP` to this machine's LAN IP (see the note at the top, and
     [Who can reach the server](#who-can-reach-the-server)).
   - Set `PUID` and `PGID` for your platform (see [Choosing PUID and PGID](#choosing-puid-and-pgid)). Unraid users
     need `99` and `100`.
   - Everything else has a working default.
   - Keep the file private: `chmod 600 .env`.
4. In that folder, start it:

   ```bash
   docker compose up -d
   ```

5. Open `http://<HOST_IP>:8000` in a browser and follow the first-run wizard. The Snappier IPTV app connects to the
   same address. `docker logs snappier-server` shows it too, on the `Dashboard and app address:` line.
6. In the dashboard's **Settings**, switch on what you want: **Enable EPG** for the TV guide, **Enable Remux** to save
   recordings as `.mkv`, and **Enable Commercial Skipping**. These are Snappier Server's own settings. They are kept in
   `config.json` in the data folder, not in `.env`.

<details>
<summary><code>docker-compose.yml</code></summary>

```yaml
# Snappier Server in Docker, without a VPN.
#
# You do not need to edit this file. Every setting lives in .env next to it:
#   1. Save this file and example.env in one folder, and rename example.env to .env (with the dot).
#   2. Set HOST_IP in .env (the one setting everyone must set), then anything else you want to change.
#   3. Start it from that folder:  docker compose up -d
# Want Snappier's traffic to go through a VPN? Use docker-compose.vpn.yml with example.vpn.env instead.

services:
  snappier-server: # The compose file stays as is; your values go in .env (or the Environment variables section of Portainer).
    image: ghcr.io/mackid1993/snappier-server:${SNAPPIER_IMAGE_TAG:-latest} # latest follows every new build. Set SNAPPIER_IMAGE_TAG to a dated tag (YYYY.MM.DD-N) to stay on one build
    container_name: snappier-server
    restart: unless-stopped # Comes back by itself after a crash or a reboot, unless you stopped it on purpose

    # ── Graphics card (optional) ────────────────────────────────────────────
    runtime: ${DOCKER_RUNTIME:-runc} # NVIDIA only: set DOCKER_RUNTIME=nvidia. Needs the NVIDIA driver and the NVIDIA Container Toolkit on the host. Left alone it is Docker's normal runtime, runc
    devices:
      - ${GPU_DEVICE:-/dev/null} # Intel or AMD only: set GPU_DEVICE=/dev/dri. Left alone it hands over /dev/null, which every system has and which does nothing

    # ── Network ─────────────────────────────────────────────────────────────
    ports:
      - "${HOST_IP:-127.0.0.1}:${HOST_PORT:-8000}:8000" # HOST_IP is the address this machine opens the port on. Left alone it is 127.0.0.1, so ONLY this machine can connect and the Snappier IPTV app cannot. Set it to this machine's LAN IP in .env. Snappier always listens on 8000 inside

    # ── Memory (optional) ───────────────────────────────────────────────────
    mem_limit: ${MEM_LIMIT:-0} # Set MEM_LIMIT (for example 8g) to cap the container's memory. 0 or empty means no limit. Hitting the cap stops the container, recordings included

    # ── Settings ────────────────────────────────────────────────────────────
    env_file:
      - .env # Every line of .env reaches the container, so any setting described there works without touching this file
    environment:
      SNAPPIER_VERSION: "${SNAPPIER_VERSION:-stable}" # Which Snappier Server is downloaded and run at each start: stable (the default), beta, or an exact release such as 2.0.8-2 (2.0.7 or newer)
      TZ: "${TZ:-UTC}" # Your time zone, for example America/New_York. Recording times follow it. Left alone it is UTC
      PUID: "${PUID:-1000}" # The user Snappier Server runs as and that owns its files. Left alone it is 1000, the first user on most Linux systems. Unraid is 99
      PGID: "${PGID:-1000}" # The group that goes with PUID. Left alone it is 1000. Unraid is 100
      SNAPPIER_RECORDING_SILENCE_SECONDS: "${SNAPPIER_RECORDING_SILENCE_SECONDS:-30}" # Seconds a live recording's file may stop growing before Snappier Server reconnects and carries on in a new file (.part2, .part3 ...). Left alone it is 30, because many providers normally pause for 10 to 20 seconds. Leave it unless you really need to change it. Needs Snappier Server 2.0.8 or newer
      # ── NVIDIA GPU ──────────────────────────────────────────────────────────
      # Only with DOCKER_RUNTIME=nvidia and the NVIDIA Container Toolkit on the host.
      NVIDIA_VISIBLE_DEVICES: "${NVIDIA_VISIBLE_DEVICES:-void}" # Which NVIDIA GPU the container gets: all, or one GPU's UUID from nvidia-smi -L. Left alone it is void (no GPU)
      NVIDIA_DRIVER_CAPABILITIES: "${NVIDIA_DRIVER_CAPABILITIES:-compute,video,utility}" # Driver parts passed in. video is what NVENC and NVDEC need. Left alone it is compute,video,utility
      # ── EXPERIMENTAL: RECORDING STITCHER (OFF) ──────────────────────────────
      # Not part of Snappier Server; NOT SUPPORTED by Snappy Code, its development team.
      # Deletes source pieces after checking the merged recording. Missing footage leaves gaps or jumps.
      # DANGER: CAN CORRUPT FILES OR DESTROY RECORDINGS even when checks pass. Keep backups.
      # No support or warranty. Use entirely at your own risk.
      # Opt in only after reading the experimental section at the bottom of example.env or example.vpn.env.
      STITCH_RECORDINGS: "${STITCH_RECORDINGS:-false}" # false: never runs or touches files. true: CAN CORRUPT FILES OR DESTROY RECORDINGS and deletes the original pieces after checks. Read the README warning first
      # Snappier's own settings (guide, recordings, commercial detection and so on) are made in its dashboard and saved in config.json, not here.

    # ── Storage ─────────────────────────────────────────────────────────────
    volumes:
      - ${DATA_DIR:-./data}:/root/SnappierServer # Everything Snappier keeps: config.json, guide, logs, Recordings, Movies, TVSeries and the downloaded server builds. Left alone it is a data folder next to this file. Created on first start
      - ${DATA_DIR:-./data}/certs:/opt/SnappierServer/certs:ro # A certs folder inside DATA_DIR, read-only to the container. An empty folder is fine

networks:
  default:
    enable_ipv6: false # IPv4 only on this stack's network. Leave as is
```

</details>

<details>
<summary><code>.env</code> (saved from <code>example.env</code>)</summary>

```sh
# =====================================================================================================
# Snappier Server settings for docker-compose.yml (Snappier Server without a VPN)
# =====================================================================================================
# How to use this file:
#   1. Save it in the same folder as docker-compose.yml and name it exactly .env (with the dot).
#   2. Set HOST_IP below. The app cannot connect until you do.
#   3. Set PUID and PGID for your system, and TZ. Every other line works as it is.
#   4. Start the server from that folder with:  docker compose up -d
#   5. In the Snappier IPTV app, add the server as http://<HOST_IP>:<HOST_PORT>, for example
#      http://192.168.1.50:8000 . The top of  docker logs snappier-server  prints this address.
#
# This is the only file you edit; docker-compose.yml stays as it is.
# Lines marked [REQUIRED] need a value from you. Any other line left empty uses its Default.
# Put each value right after the = sign, with no quotes and nothing after it: a # after a value
# becomes part of the value. After changing this file, run  docker compose up -d  again.
# =====================================================================================================


# #####################################################################################################
# PART 1: network (start here)
# #####################################################################################################

# ----- HOST_IP  [REQUIRED] ---------------------------------------------------------------------------
# !!! THE SNAPPIER IPTV APP WILL NOT CONNECT UNTIL YOU SET THIS TO THIS MACHINE'S IP ADDRESS. !!!
# Left empty, the port opens on 127.0.0.1 only, so the Apple TV, iPhone and iPad apps cannot reach the
# server; only programs running on this machine can.
# Pick one:
#   your LAN IP     the usual choice, for example 192.168.1.50: every device on your home network can
#                   connect. Find it with  hostname -I  on Linux, in your router's device list, or in
#                   your NAS's network settings.
#   a Tailscale IP  only devices on your tailnet can connect, for example 100.64.0.7.
#   0.0.0.0         every address this machine has, a public one included. Ports published by Docker
#                   are not blocked by ufw or firewalld, so this can expose the server to the internet.
#   empty           this machine only. Right for a VPS, or for a reverse proxy on this same machine.
# Example: HOST_IP=192.168.1.50
# Default: empty (127.0.0.1, this machine only)
HOST_IP=


# ----- HOST_PORT -------------------------------------------------------------------------------------
# The port on this machine that the app connects to. Inside the container Snappier Server always
# listens on 8000; this changes only the outside number.
# Change it only if something else on this machine already uses 8000, for example HOST_PORT=8080.
# Default: 8000
HOST_PORT=8000


# #####################################################################################################
# PART 2: image and server version
# #####################################################################################################

# ----- SNAPPIER_IMAGE_TAG ----------------------------------------------------------------------------
# Which build of this Docker image to pull.
#   latest        the newest build; docker compose pull fetches new ones.
#   YYYY.MM.DD-N  one dated build, for example 2026.12.19-1, kept until you change this line.
# Default: latest
SNAPPIER_IMAGE_TAG=latest


# ----- SNAPPIER_VERSION ------------------------------------------------------------------------------
# Which Snappier Server the container downloads and runs each time it starts (the update channel).
#   stable   released builds. The default.
#   beta     test builds, which come out before the stable release.
#   2.0.8-2  one exact release, kept until you change this line. 2.0.7 or newer; older is refused.
# To update the server, restart the container; nothing else is needed. The start of  docker logs
# shows the channel, the installed and newest versions, and whether it updated.
# Each download is checked against the publisher's signature before it runs. The last good build is
# kept in DATA_DIR/.snappier-cli and is started when snappierserver.app cannot be reached.
# Release notes of every release (beta entries are marked "(beta)"):
#   https://snappierserver.app/CHANGELOG.md
# Default: stable
SNAPPIER_VERSION=stable


# #####################################################################################################
# PART 3: user and permissions
# #####################################################################################################

# ----- PUID ------------------------------------------------------------------------------------------
# The user ID Snappier Server runs as (not root, unless you set 0) and that owns every file it writes.
# At each start, as root, the container hands anything in DATA_DIR not owned by PUID:PGID to them,
# then checks that this user can write there. The result is in the first lines of the log:
#   docker logs snappier-server        look for "Ownership:" and "Write test:"
# So changing PUID later is safe: the next start fixes the files.
#
# How to find the right numbers: on the machine that holds DATA_DIR, run  id <your user name>
# and copy the numbers, e.g.  uid=1000(alex) gid=1000(alex)  gives PUID=1000 and PGID=1000.
# Pick the user you use to open, move and delete recordings (over SMB, a file manager, ssh).
#
# Platform by platform ("usually" means it depends on the order users were created; check with id):
#
#   Plain Linux (Debian, Ubuntu, Fedora, Mint, Raspberry Pi OS, a Linux VM)
#     The first user you created is 1000, with its own group 1000.  PUID=1000  PGID=1000
#
#   Unraid
#     99 / 100 (nobody / users). Unraid's shares and its "New Permissions" tool expect files owned
#     by nobody:users, and SMB users reach them through that. Use these on Unraid.  PUID=99  PGID=100
#
#   Synology DSM 7 (Container Manager)
#     The first user created during setup is 1026 and is an administrator; its main group is
#     users, 100. Users added later get 1027, 1028 and so on. Check over SSH (Control Panel >
#     Terminal & SNMP > enable SSH) with  id <user> . The DSM shared folder holding DATA_DIR must
#     also give that user Read/Write in Control Panel > Shared Folder > Edit > Permissions, or the
#     write test fails even with the right numbers.  Usually PUID=1026  PGID=100
#
#   QNAP QTS / QuTS hero (Container Station)
#     admin is 0 (root): do not use it. Users you create usually start at 500, group everyone
#     (100). Check over SSH with  id <user> . The shared folder must grant that user Read/Write.
#     Usually PUID=500  PGID=100
#
#   TrueNAS SCALE / Community Edition (24.10 Electric Eel and later)
#     Apps run as the built-in apps user, 568, group apps, 568. A dataset made with the "Apps"
#     preset gives that user modify rights through its ACL. With your own user instead, give it
#     modify rights on the dataset (Datasets > Permissions > Edit ACL).  PUID=568  PGID=568
#
#   OpenMediaVault
#     Users made in the OMV web interface start at 1000 and belong to the group users (100), which
#     OMV's shared folders are set up for.  Usually PUID=1000  PGID=100
#
#   Proxmox VE
#     In a VM: plain Linux, see above.
#     In an unprivileged LXC container (the default) IDs are shifted by 100000 on the Proxmox host:
#     user 1000 inside the container is 101000 on the host. Inside the LXC, use the container's own
#     numbers (usually 1000/1000). A folder bind-mounted from the host (mp0: ...) must then be owned
#     on the host by 101000:101000, or the LXC needs an lxc.idmap entry that maps 1000 straight
#     through. Without one of the two, chown fails and the write test fails.
#
#   CasaOS / ZimaOS
#     The first user is usually 1000 / 1000, the values CasaOS hands its own apps.
#     Usually PUID=1000  PGID=1000
#
#   Docker Desktop (macOS, Windows)
#     Ownership mostly does not apply on the host side: files in a shared folder show up as owned
#     by you whatever PUID is. Keep 1000/1000.
#
#   Rootless Docker, Podman
#     User IDs are remapped: root in the container is your own user on the host, and container
#     user N becomes a high number from /etc/subuid (your subuid start + N - 1). With PUID=1000
#     the files on the host belong to that high number. To have them owned by your own user, use
#     PUID=0 PGID=0 here (in rootless mode that is your user, not the host's root), or Podman's
#     --userns=keep-id.
#
#   DATA_DIR on an NFS share
#     With root_squash (the usual default) the container's root is "nobody" on the server, so the
#     ownership fix cannot chown anything. Use the numbers that own the export on the NFS server
#     (with all_squash: its anonuid / anongid).
#
#   DATA_DIR on an SMB/CIFS mount
#     Owner and group come from the mount's uid= and gid= options and chown has no effect. Set
#     PUID/PGID to those uid= / gid= values, and make sure file_mode/dir_mode allow writing.
#
#   root, 0 / 0
#     Works, but runs the server as root and defeats the point of PUID/PGID (rootless Docker and
#     Podman excepted, see above).
#
# Moving from an image that ran as root: the first start hands the whole data folder to PUID:PGID,
# so set them first (Unraid: 99/100), or the files end up owned by 1000:1000.
# Default: 1000
PUID=1000


# ----- PGID ------------------------------------------------------------------------------------------
# The group ID that goes with PUID; every file the server writes belongs to this group.
# Use the gid= number from  id <your user name> ; the list under PUID gives it per platform
# (Unraid 100, Synology 100, QNAP 100, TrueNAS 568, OpenMediaVault 100, most Linux 1000).
# Default: 1000
PGID=1000


# ----- UMASK -----------------------------------------------------------------------------------------
# Permissions of new files and folders.
#   0000  anyone can change or delete them. Handy when you manage recordings over an SMB share.
#   0022  the usual Linux setting: only the owner can change them, everyone can read them.
# Default: 0000
UMASK=0000


# #####################################################################################################
# PART 4: storage and time
# #####################################################################################################

# ----- DATA_DIR --------------------------------------------------------------------------------------
# The folder on this machine that holds everything the server keeps: settings (config.json), the
# guide, logs, recordings (Recordings), films (Movies), series (TVSeries) and the downloaded server
# builds. Back it up.
# A relative path counts from the folder the compose file is in. The folder is created on first start.
# Examples:
#   Linux:     DATA_DIR=/opt/snappier
#   Unraid:    DATA_DIR=/mnt/user/appdata/snappier
#   Synology:  DATA_DIR=/volume1/docker/snappier
# Default: ./data (a data folder next to the compose file)
DATA_DIR=./data


# ----- TZ --------------------------------------------------------------------------------------------
# Your time zone as an IANA name. Recording times use it.
# Examples: America/New_York, America/Chicago, America/Denver, America/Los_Angeles, Europe/London
# Full list: https://en.wikipedia.org/wiki/List_of_tz_database_time_zones
# Default: UTC
TZ=UTC


# #####################################################################################################
# PART 5: hardware (optional)
# #####################################################################################################

# ----- GPU_DEVICE (Intel or AMD graphics) ------------------------------------------------------------
# Gives the container the host's Intel or AMD GPU.
#   /dev/dri  Intel: Quick Sync for video encodes and for Comskip.
#             AMD: VA-API for video encodes; Comskip runs on the CPU.
#   empty     no GPU, or an NVIDIA GPU (that one uses DOCKER_RUNTIME below).
# Empty passes /dev/null, which exists on every system and does nothing.
# Default: empty (/dev/null)
GPU_DEVICE=


# ----- DOCKER_RUNTIME (NVIDIA graphics) --------------------------------------------------------------
# Gives the container the host's NVIDIA GPU.
#   nvidia  NVENC for video encodes and NVDEC for Comskip. The host needs the NVIDIA driver and the
#           NVIDIA Container Toolkit (on Unraid, the Nvidia Driver plugin).
#   empty   Docker's normal runtime, runc. Use it for Intel, AMD or no GPU.
# Default: empty (runc)
DOCKER_RUNTIME=

# ----- NVIDIA_VISIBLE_DEVICES (NVIDIA graphics) ------------------------------------------------------
# Which NVIDIA GPU the container gets. Used only together with DOCKER_RUNTIME=nvidia.
#   all     every NVIDIA GPU in the host (usual for one card).
#   GPU-... one card, by the UUID that  nvidia-smi -L  prints on the host.
#   empty   no NVIDIA GPU. Leave it empty if you have no NVIDIA card.
# To turn NVIDIA on: set DOCKER_RUNTIME=nvidia above and NVIDIA_VISIBLE_DEVICES=all here.
# Default: empty (void, no GPU)
NVIDIA_VISIBLE_DEVICES=


# ----- NVIDIA_DRIVER_CAPABILITIES (NVIDIA graphics) --------------------------------------------------
# Which parts of the NVIDIA driver are passed into the container. video is what NVENC (video encodes)
# and NVDEC (Comskip) need. Leave it empty unless you know you need something else.
# Default: empty (compute,video,utility)
NVIDIA_DRIVER_CAPABILITIES=


# ----- MEM_LIMIT -------------------------------------------------------------------------------------
# An optional cap on the container's memory, for example 8g or 4096m.
# A container that reaches the cap is stopped, recordings in progress included, so make it generous.
# Default: empty (no limit)
MEM_LIMIT=


# #####################################################################################################
# PART 6: server login
# #####################################################################################################

# ----- SNAPPIER_API_TOKEN ----------------------------------------------------------------------------
# The token the app and the dashboard log in with.
#   empty       Snappier Server creates its own token on first start. It appears in the dashboard's
#               preferences and is kept in config.json. This is the usual choice.
#   your token  a token of your choice. It is written into config.json at every start, so this line
#               always wins over a change made elsewhere.
# If you set one, keep this file private:  chmod 600 .env
# Default: empty
SNAPPIER_API_TOKEN=


# #####################################################################################################
# PART 7: commercial detection (optional)
# #####################################################################################################

# Comskip finds the commercials in recordings. The defaults suit most machines.
# To change a value, delete the # at the start of its last line and edit the number or path.


# ----- COMSKIP_THREADS -------------------------------------------------------------------------------
# Threads each Comskip scan uses. 0 lets Comskip choose.
# Default: 4
#COMSKIP_THREADS=4


# ----- SNAPPIER_COMSKIP_AT_ONCE ----------------------------------------------------------------------
# How many Comskip scans run at the same time. Read by Snappier Server itself.
# Lower it on a small machine; raise it if you record many shows at once and have cores to spare.
# Default: 2
#SNAPPIER_COMSKIP_AT_ONCE=2


# ----- COMSKIP_INI -----------------------------------------------------------------------------------
# A Comskip tuning file of your own, used instead of the image's file. Give the path INSIDE the
# container: DATA_DIR appears there as /root/SnappierServer, so a comskip.ini placed in DATA_DIR is
# /root/SnappierServer/comskip.ini.
# Default: the image's own file
#COMSKIP_INI=/root/SnappierServer/comskip.ini


# #####################################################################################################
# PART 8: advanced (optional)
# #####################################################################################################

# Only for setups where the automatic choices are wrong.
# To change a value, delete the # at the start of its last line and edit it.


# ----- SNAPPIER_GPU ----------------------------------------------------------------------------------
# The kind of GPU to use when detection guesses wrong: intel, amd, nvidia or none.
# Default: detected at each start
#SNAPPIER_GPU=intel


# ----- SNAPPIER_GPU_NODE -----------------------------------------------------------------------------
# The render node to use when the host has more than one under /dev/dri (for example two GPUs).
# Default: the first matching render node
#SNAPPIER_GPU_NODE=/dev/dri/renderD128


# ----- REMUX_AUDIO_BITRATE ---------------------------------------------------------------------------
# AAC bitrate for the second conversion run. A finished recording is converted to .mkv by copying
# its streams; only if that copy fails is it run again with the audio re-encoded, at this bitrate.
# If this line is not set, the older name CATCHUP_AUDIO_BITRATE is read. A value that is not a
# bitrate (such as 192k, 384k or 256000) falls back to 384k, noted in logs/ffmpeg_wrapper.log.
# Default: 384k
#REMUX_AUDIO_BITRATE=384k


# ----- SNAPPIER_RECORDING_SILENCE_SECONDS ------------------------------------------------------------
# How many seconds a live recording's file may stop growing before Snappier Server reconnects.
# The server looks at the file every 2 seconds. When it has not grown for this many seconds, the
# server closes the connection, opens a new one and carries on in a new file
# (name.part2, name.part3 ...).
# Why 30: IPTV providers differ. Some send live TV in a steady stream, others in lumps with normal
# pauses of 10 to 20 seconds. This image uses 30 so that a recording from either kind stays in one
# file. Snappier Server's standard value is 10, which suits a steady stream and notices a lost
# channel sooner.
#   lower   a channel that is really gone is noticed sooner, but normal pauses can split a recording.
#   higher  longer pauses stay in one file, but a channel that is really gone is noticed later, so
#           more of the show can be missing. At 30 it is noticed about 20 seconds later than at 10.
# Leave this at 30 unless you really need to change it.
# Read by Snappier Server itself, 2.0.8 and newer. 2.0.7 ignores it.
# Default: 30
#SNAPPIER_RECORDING_SILENCE_SECONDS=30


# #####################################################################################################
# PART 9: EXPERIMENTAL AND UNSUPPORTED: recording stitcher (optional, off)
# #####################################################################################################

# !!! EXPERIMENTAL AND UNSUPPORTED. CAN CORRUPT OR DESTROY RECORDINGS. USE AT YOUR OWN RISK. !!!
# This Docker-image helper is not part of Snappier Server and is not supported by Snappy Code,
# the development team behind Snappier IPTV and Snappier Server. Do not contact them for stitcher support.
# After checking a merged recording, it DELETES the source pieces and their associated files.
# Missing footage from a server restart or connection loss cannot be restored: expect gaps and jumps.
# !!! WARNING: THIS CAN CORRUPT FILES OR DESTROY RECORDINGS. CHECKS DO NOT PREVENT EVERY FAILURE. !!!
# A successful check does not guarantee a playable or valid result. Keep independent backups of
# anything you cannot afford to lose before enabling it.
# No support or warranty is provided. Leave false below unless you accept these risks; change to true
# only to opt in.


# ----- STITCH_RECORDINGS -----------------------------------------------------------------------------
# When Snappier Server restarts in the middle of a recording (an update, a reboot, a nightly backup that
# stops containers), or loses its connection to your provider, it carries on in a new file
# (name.part2.mkv, name.part3.mkv ...). Snappier Server's own catch-up recovery is the primary way to
# get a whole recording back; this is the fallback for what that does not recover.
#   false  nothing runs; no file is touched. The default.
#   true   at start and then every 30 minutes, recordings split into several files are found by their
#          names, the pieces are compared packet by packet, and they are joined into ONE file named
#          like the first piece. The result is checked, and only then are the pieces DELETED and
#          Comskip is run on the new file (if commercial detection is on in the dashboard).
# Time the server was down is NOT recoverable: where pieces do not overlap they are joined end to end,
# so the file has a JUMP CUT there. Anything that does not fit is left exactly as it is.
# Read the README section "Recording stitcher" before turning this on. Progress is logged to
#   docker logs snappier-server        and        DATA_DIR/logs/stitch.log
# Default: false
# false is safe: the stitcher does not run or touch files. To opt in, change false to true.
# true accepts the risk of file corruption, recording loss, gaps, jumps, and deletion of the
# original pieces after checks.
STITCH_RECORDINGS=false
```

</details>

After changing `.env`, apply it with `docker compose up -d`.

---

## Choosing PUID and PGID

`PUID` and `PGID` are the user and group the server runs as. They own everything it writes. Use the IDs of the user
you manage your recordings with (over SMB, a file manager or SSH). On the machine that holds `DATA_DIR`, run
`id <user>` and copy the numbers: `uid=1000(alex) gid=1000(alex)` means `PUID=1000` and `PGID=1000`.

At every start, as root, the container gives anything in the data folder that `PUID`:`PGID` does not own to them, then
checks that the server's user can write there. The result is at the top of `docker logs snappier-server`:

```
 User and permissions
   Running as:      snappier, 99:100 (PUID:PGID)
   Groups:          users,video
   GPU devices:     /dev/dri/renderD128
   Ownership:       all correct (99:100)
   Write test:      OK      /root/SnappierServer
```

| Platform | `PUID` | `PGID` | Notes |
|---|---|---|---|
| Plain Linux (Debian, Ubuntu, Fedora, a Linux VM) | `1000` | `1000` | The first user you created and its own group. |
| Unraid | `99` | `100` | `nobody` / `users`. Unraid's shares and its New Permissions tool expect files owned by `nobody:users`. |
| Synology DSM 7 (Container Manager) | usually `1026` | `100` | `1026` is the first user created during setup (an administrator); later users get `1027` and up. The group is `users`. The DSM shared folder must give that user Read/Write. |
| QNAP QTS / QuTS hero (Container Station) | usually `500` | `100` | Users you create usually start at `500`, group `everyone`. `admin` is `0`; do not use it. The shared folder must give that user Read/Write. |
| TrueNAS SCALE / Community Edition 24.10 and later | `568` | `568` | The built-in `apps` user and group. A dataset made with the Apps preset grants it modify rights through its ACL; any other user needs those rights added. |
| OpenMediaVault | usually `1000` | `100` | Users made in the OMV web interface, group `users`. |
| Proxmox VE, VM | `1000` | `1000` | Plain Linux. |
| Proxmox VE, unprivileged LXC | usually `1000` | `1000` | IDs inside the LXC. On the Proxmox host they are shifted by 100000, so a bind-mounted folder must be owned by `101000:101000` on the host, or the LXC needs an `lxc.idmap` entry that maps `1000` through. |
| CasaOS / ZimaOS | usually `1000` | `1000` | The values CasaOS hands its own apps. |
| Docker Desktop (macOS, Windows) | `1000` | `1000` | Ownership mostly does not apply on the host side: files in a shared folder show up as yours whatever `PUID` is. |
| Rootless Docker, Podman | see notes | | Container user `N` becomes a high number from `/etc/subuid` on the host. `PUID=0` `PGID=0` there means your own user, not the host's root; Podman's `--userns=keep-id` is the other way. |
| root | `0` | `0` | Works, but runs the server as root, which defeats the point (rootless Docker and Podman excepted). |

**Data folder on a network share.** The ownership fix runs `chown`, which a network mount may refuse:

- **NFS** with `root_squash` (the usual default) turns the container's root into `nobody`, so `chown` fails. Use the
  IDs that own the export on the NFS server (with `all_squash`, its `anonuid` and `anongid`).
- **SMB/CIFS** mounts take their owner from the `uid=` and `gid=` mount options, and `chown` has no effect. Set `PUID`
  and `PGID` to those values, and make sure `file_mode` and `dir_mode` allow writing.

When files could not be given to `PUID`:`PGID`, the log says `Ownership: WARNING: N of M item(s) could not be given to
...`; a `Write test: FAILED` line means the server cannot write to that folder.

> [!WARNING]
> **Upgrading from an image that ran as root:** on the first start, the data folder is handed to `PUID`:`PGID`. Set
> both in `.env` before you start the new image (Unraid: `99` and `100`). Otherwise your files become owned by
> `1000`:`1000`.

---

## Who can reach the server

The port is published only on the address in `HOST_IP`:

| `HOST_IP` | Who can connect | Use it for |
|---|---|---|
| empty (default) | Only this machine (`127.0.0.1`) | A VPS, or a reverse proxy on the same machine |
| The machine's LAN IP, e.g. `192.168.1.50` | Devices on your home network | A home server used with the Snappier IPTV app |
| A Tailscale IP, e.g. `100.64.0.5` | Devices on your tailnet | Reaching it away from home without opening a port |
| `0.0.0.0` | Every address the machine has, a public one included | Only when you know you need it |

Docker adds its own firewall rules for published ports, and they bypass `ufw` and `firewalld`. On a machine with a
public IP, a firewall rule will not close a port published on `0.0.0.0`; only `HOST_IP` does that. The dashboard and
the app need Snappier Server's API token, but that is no substitute for keeping the port closed: with Snappier Server's
default `stream_auth: "off"`, anyone holding a recording or download URL can play it.

`HOST_PORT` (default `8000`) changes the port on the machine. The container always listens on `8000` inside.

---

## VPN (optional)

This setup runs [gluetun](https://github.com/qdm12/gluetun) next to Snappier Server and sends all of Snappier's
traffic (provider logins, guide downloads, streams and recordings) through your VPN. It replaces the setup under
[Install](#install); it is not added on top of it. The server shares gluetun's network, so the published port is on
the gluetun service.

1. Make a folder, and save `docker-compose.vpn.yml` in it and `example.vpn.env` in it as `.env`. Both files are below.
   Keep `.env` private: `chmod 600 .env`.
2. Fill in the `[REQUIRED]` lines in `.env`:
   - `HOST_IP`, as in the setup without a VPN.
   - `PUBLIC_BASE_URL`: the address the app uses to reach the server, for example `http://192.168.1.50:8000`. Behind
     the VPN the server cannot see your LAN address and would give the app an internal Docker address, so playback
     fails without this.
   - Your VPN provider. For example, Mullvad over WireGuard:

     ```ini
     VPN_SERVICE_PROVIDER=mullvad
     VPN_TYPE=wireguard
     WIREGUARD_PRIVATE_KEY=<your private key>
     WIREGUARD_ADDRESSES=<the address from your Mullvad WireGuard config>
     SERVER_CITIES=<optional, a city name>
     ```

     Every provider's variables are in the
     [gluetun wiki](https://github.com/qdm12/gluetun-wiki/tree/main/setup/providers).
3. If the IPTV provider, a local guide source or your devices are on your LAN, set `FIREWALL_OUTBOUND_SUBNETS` to your
   LAN subnet, for example `192.168.1.0/24`. Traffic to those subnets stays outside the tunnel.
4. Start it:

   ```bash
   docker compose -f docker-compose.vpn.yml up -d
   ```

   The [everyday commands](#everyday-commands) work the same with `-f docker-compose.vpn.yml` added after
   `docker compose`.

<details>
<summary><code>docker-compose.vpn.yml</code></summary>

```yaml
# Snappier Server in Docker, with all of its traffic going through a VPN (gluetun).
# gluetun is the VPN container and its firewall: https://github.com/qdm12/gluetun. Its setup guide: https://github.com/qdm12/gluetun-wiki
#
# This is a complete setup of its own, not an add-on to docker-compose.yml. You do not need to edit it:
#   1. Save this file and example.vpn.env in one folder, and rename example.vpn.env to .env (with the dot).
#   2. Fill in .env: HOST_IP, PUBLIC_BASE_URL, your VPN provider and its login, then anything else you want.
#   3. Start it from that folder:  docker compose -f docker-compose.vpn.yml up -d
# Provider logins, guide downloads, streams and recordings all leave through the tunnel. If the tunnel drops,
# gluetun blocks the traffic instead of letting it out over your normal connection.

services:
  gluetun: # The compose file stays as is; your values go in .env (or the Environment variables section of Portainer).
    image: qmcgaw/gluetun:v3 # Follows gluetun's v3 releases, so its fixes arrive with a pull
    container_name: snappier-gluetun
    init: true # A tiny init process inside the container that passes on stop signals and cleans up child processes
    restart: unless-stopped # Comes back by itself after a crash or a reboot, unless you stopped it on purpose
    cap_add:
      - NET_ADMIN # gluetun needs this to build the tunnel and its firewall
    devices:
      - /dev/net/tun:/dev/net/tun # The host's tunnel device, which the VPN connection runs on

    # ── Network ─────────────────────────────────────────────────────────────
    ports:
      - "${HOST_IP:-127.0.0.1}:${HOST_PORT:-8000}:8000" # Snappier's port. It sits here because snappier-server shares gluetun's network. Left alone HOST_IP is 127.0.0.1, so ONLY this machine can connect and the Snappier IPTV app cannot. Set it to this machine's LAN IP in .env

    # ── Settings ────────────────────────────────────────────────────────────
    env_file:
      - .env # Every line of .env reaches gluetun, so any gluetun setting from its wiki works without touching this file
    environment:
      FIREWALL_INPUT_PORTS: "${FIREWALL_INPUT_PORTS:-8000}" # Ports gluetun's firewall lets in from your network. Must include 8000, Snappier's port inside. Left alone it is 8000

    # ── Storage ─────────────────────────────────────────────────────────────
    volumes:
      - ${GLUETUN_DIR:-./gluetun}:/gluetun # gluetun's own files (server lists and the like). Left alone it is a gluetun folder next to this file

    # Health: gluetun's built-in check reports when the tunnel works, and snappier-server below waits for it.
    # No override on purpose: a ping-based check fails on VPNs that drop ping and would keep Snappier from starting.

  snappier-server:
    image: ghcr.io/mackid1993/snappier-server:${SNAPPIER_IMAGE_TAG:-latest} # latest follows every new build. Set SNAPPIER_IMAGE_TAG to a dated tag (YYYY.MM.DD-N) to stay on one build
    container_name: snappier-server
    restart: unless-stopped # Comes back by itself after a crash or a reboot, unless you stopped it on purpose

    # ── Graphics card (optional) ────────────────────────────────────────────
    runtime: ${DOCKER_RUNTIME:-runc} # NVIDIA only: set DOCKER_RUNTIME=nvidia. Needs the NVIDIA driver and the NVIDIA Container Toolkit on the host. Left alone it is Docker's normal runtime, runc
    devices:
      - ${GPU_DEVICE:-/dev/null} # Intel or AMD only: set GPU_DEVICE=/dev/dri. Left alone it hands over /dev/null, which every system has and which does nothing

    # ── Network (through gluetun) ───────────────────────────────────────────
    network_mode: service:gluetun # All of Snappier's traffic goes through gluetun. No ports here; they are on the gluetun service above
    depends_on:
      gluetun:
        condition: service_healthy # Snappier starts only once gluetun reports the tunnel as working
    labels:
      - com.centurylinklabs.watchtower.depends-on=snappier-gluetun # Tells Watchtower to restart Snappier whenever it updates gluetun, so the shared network is rebuilt

    # ── Memory (optional) ───────────────────────────────────────────────────
    mem_limit: ${MEM_LIMIT:-0} # Set MEM_LIMIT (for example 8g) to cap the container's memory. 0 or empty means no limit. Hitting the cap stops the container, recordings included

    # ── Settings ────────────────────────────────────────────────────────────
    env_file:
      - .env # Every line of .env reaches the container, so any setting described there works without touching this file
    environment:
      SNAPPIER_VERSION: "${SNAPPIER_VERSION:-stable}" # Which Snappier Server is downloaded and run at each start: stable (the default), beta, or an exact release such as 2.0.8-2 (2.0.7 or newer)
      TZ: "${TZ:-UTC}" # Your time zone, for example America/New_York. Recording times follow it. Left alone it is UTC
      PUID: "${PUID:-1000}" # The user Snappier Server runs as and that owns its files. Left alone it is 1000, the first user on most Linux systems. Unraid is 99
      PGID: "${PGID:-1000}" # The group that goes with PUID. Left alone it is 1000. Unraid is 100
      SNAPPIER_RECORDING_SILENCE_SECONDS: "${SNAPPIER_RECORDING_SILENCE_SECONDS:-30}" # Seconds a live recording's file may stop growing before Snappier Server reconnects and carries on in a new file (.part2, .part3 ...). Left alone it is 30, because many providers normally pause for 10 to 20 seconds. Leave it unless you really need to change it. Needs Snappier Server 2.0.8 or newer
      # ── NVIDIA GPU ──────────────────────────────────────────────────────────
      # Only with DOCKER_RUNTIME=nvidia and the NVIDIA Container Toolkit on the host.
      NVIDIA_VISIBLE_DEVICES: "${NVIDIA_VISIBLE_DEVICES:-void}" # Which NVIDIA GPU the container gets: all, or one GPU's UUID from nvidia-smi -L. Left alone it is void (no GPU)
      NVIDIA_DRIVER_CAPABILITIES: "${NVIDIA_DRIVER_CAPABILITIES:-compute,video,utility}" # Driver parts passed in. video is what NVENC and NVDEC need. Left alone it is compute,video,utility
      # ── EXPERIMENTAL: RECORDING STITCHER (OFF) ──────────────────────────────
      # Not part of Snappier Server; NOT SUPPORTED by Snappy Code, its development team.
      # Deletes source pieces after checking the merged recording. Missing footage leaves gaps or jumps.
      # DANGER: CAN CORRUPT FILES OR DESTROY RECORDINGS even when checks pass. Keep backups.
      # No support or warranty. Use entirely at your own risk.
      # Opt in only after reading the experimental section at the bottom of example.env or example.vpn.env.
      STITCH_RECORDINGS: "${STITCH_RECORDINGS:-false}" # false: never runs or touches files. true: CAN CORRUPT FILES OR DESTROY RECORDINGS and deletes the original pieces after checks. Read the README warning first
      # Snappier's own settings (guide, recordings, commercial detection and so on) are made in its dashboard and saved in config.json, not here.

    # ── Storage ─────────────────────────────────────────────────────────────
    volumes:
      - ${DATA_DIR:-./data}:/root/SnappierServer # Everything Snappier keeps: config.json, guide, logs, Recordings, Movies, TVSeries and the downloaded server builds. Left alone it is a data folder next to this file. Created on first start
      - ${DATA_DIR:-./data}/certs:/opt/SnappierServer/certs:ro # A certs folder inside DATA_DIR, read-only to the container. An empty folder is fine

networks:
  default:
    enable_ipv6: false # IPv4 only on this stack's network. Leave as is
```

</details>

<details>
<summary><code>.env</code> (saved from <code>example.vpn.env</code>)</summary>

```sh
# =====================================================================================================
# Snappier Server + gluetun settings for docker-compose.vpn.yml (Snappier Server through a VPN)
# =====================================================================================================
# How to use this file:
#   1. Save it in the same folder as docker-compose.vpn.yml and name it exactly .env (with the dot).
#   2. Set HOST_IP and PUBLIC_BASE_URL in Part 1. The app cannot connect or play until you do.
#   3. Set VPN_SERVICE_PROVIDER and your VPN login in Parts 2 and 3.
#   4. Set PUID and PGID for your system, and TZ. Every other line works as it is.
#   5. Keep it private, it holds your VPN key or password:  chmod 600 .env
#   6. Start from that folder with:  docker compose -f docker-compose.vpn.yml up -d
#   7. In the Snappier IPTV app, add the server with the PUBLIC_BASE_URL address.
#
# gluetun (https://github.com/qdm12/gluetun) is the VPN container. All of Snappier Server's traffic
# goes through it, and if the VPN drops, gluetun blocks the traffic instead of leaking it.
# Both containers read this whole file; each uses the names it knows. TZ, PUID and PGID apply to both.
# If the stack will not start, run  docker logs snappier-gluetun  ; gluetun names the value it rejects.
#
# This is the only file you edit; docker-compose.vpn.yml stays as it is.
# Lines marked [REQUIRED] need a value from you. Any other line left empty uses its Default.
# Put each value right after the = sign, with no quotes and nothing after it: a # after a value
# becomes part of the value. After changing this file, run the up -d command above again.
# =====================================================================================================


# #####################################################################################################
# PART 1: network (start here)
# #####################################################################################################

# ----- HOST_IP  [REQUIRED] ---------------------------------------------------------------------------
# !!! THE SNAPPIER IPTV APP WILL NOT CONNECT UNTIL YOU SET THIS TO THIS MACHINE'S IP ADDRESS. !!!
# Left empty, the port opens on 127.0.0.1 only, so the Apple TV, iPhone and iPad apps cannot reach the
# server; only programs running on this machine can.
# In this VPN setup the port is published on the gluetun container; that is expected.
# Pick one:
#   your LAN IP     the usual choice, for example 192.168.1.50: every device on your home network can
#                   connect. Find it with  hostname -I  on Linux, in your router's device list, or in
#                   your NAS's network settings.
#   a Tailscale IP  only devices on your tailnet can connect, for example 100.64.0.7.
#   0.0.0.0         every address this machine has, a public one included. Ports published by Docker
#                   are not blocked by ufw or firewalld, so this can expose the server to the internet.
#   empty           this machine only. Right for a VPS, or for a reverse proxy on this same machine.
# Example: HOST_IP=192.168.1.50
# Default: empty (127.0.0.1, this machine only)
HOST_IP=


# ----- HOST_PORT -------------------------------------------------------------------------------------
# The port on this machine that the app connects to. Inside the container Snappier Server always
# listens on 8000; this changes only the outside number.
# Change it only if something else on this machine already uses 8000, for example HOST_PORT=8080.
# If you change it, use the new port in PUBLIC_BASE_URL too. FIREWALL_INPUT_PORTS stays 8000.
# Default: 8000
HOST_PORT=8000


# ----- PUBLIC_BASE_URL  [REQUIRED] -------------------------------------------------------------------
# The address the app uses to reach the server: http://, HOST_IP, a colon, HOST_PORT.
# Example: http://192.168.1.50:8000
# Behind the VPN the server cannot see this machine's LAN address. Without this line it gives the app
# an internal Docker address, and playback fails.
# Default: none, you must set it
PUBLIC_BASE_URL=


# #####################################################################################################
# PART 2: your VPN provider (REQUIRED)
# #####################################################################################################

# These are gluetun's own settings. Open your provider's page in the gluetun wiki; it lists exactly
# which values below your provider needs:
#   https://github.com/qdm12/gluetun-wiki/tree/main/setup/providers
# gluetun ignores values left empty, so fill in only what that page asks for.


# ----- VPN_SERVICE_PROVIDER  [REQUIRED] --------------------------------------------------------------
# Your VPN provider, in lowercase, spelled as on its gluetun wiki page. Examples:
#   mullvad, nordvpn, protonvpn, private internet access, surfshark, airvpn
# custom is for a provider gluetun has no page for; the wiki explains the extra values it needs.
# Default: none, you must set it
VPN_SERVICE_PROVIDER=


# ----- VPN_TYPE --------------------------------------------------------------------------------------
# The VPN protocol. Not every provider offers both.
#   wireguard  fill in the WireGuard values below. Usually the faster of the two.
#   openvpn    fill in the OpenVPN values below.
# An empty line means openvpn, gluetun's own default; this file ships with wireguard.
# Default: wireguard (as shipped)
VPN_TYPE=wireguard


# #####################################################################################################
# PART 3: your VPN login (fill in the half that matches VPN_TYPE)
# #####################################################################################################

# WireGuard: create a WireGuard configuration on your provider's website (often under "manual setup")
# and copy the values from it. OpenVPN: use the OpenVPN login from your provider.


# ----- WIREGUARD_PRIVATE_KEY -------------------------------------------------------------------------
# WireGuard only. The PrivateKey line of your WireGuard configuration. Needed by most providers.
# Keep it secret.
# Default: empty
WIREGUARD_PRIVATE_KEY=


# ----- WIREGUARD_PRESHARED_KEY -----------------------------------------------------------------------
# WireGuard only. The PresharedKey line, for the few providers whose configuration has one.
# Leave it empty if yours has none.
# Default: empty
WIREGUARD_PRESHARED_KEY=


# ----- WIREGUARD_ADDRESSES ---------------------------------------------------------------------------
# WireGuard only. The Address line, with its /32, for example 10.64.12.34/32.
# Some providers need it, Mullvad and AirVPN among them.
# Default: empty
WIREGUARD_ADDRESSES=


# ----- OPENVPN_USER ----------------------------------------------------------------------------------
# OpenVPN only. Your provider's OpenVPN user name. Many providers issue a separate "service" or
# "manual setup" login for this, not the one for their website; the provider's gluetun page says where.
# Default: empty
OPENVPN_USER=


# ----- OPENVPN_PASSWORD ------------------------------------------------------------------------------
# OpenVPN only. The password that goes with OPENVPN_USER.
# Default: empty
OPENVPN_PASSWORD=


# #####################################################################################################
# PART 4: server choice (optional)
# #####################################################################################################

# Where the VPN connects. Leave all four empty and gluetun picks a server. Use the names from your
# provider's gluetun page and separate several with commas. Not every provider supports every option.
# For IPTV, a server near your IPTV provider usually streams best.


# ----- SERVER_COUNTRIES ------------------------------------------------------------------------------
# Countries to connect in, for example Netherlands or United States.
# Default: empty (any)
SERVER_COUNTRIES=


# ----- SERVER_CITIES ---------------------------------------------------------------------------------
# Cities to connect in, for example Amsterdam or New York.
# Default: empty (any)
SERVER_CITIES=


# ----- SERVER_REGIONS --------------------------------------------------------------------------------
# Regions to connect in, for example Europe. What a region means depends on the provider.
# Default: empty (any)
SERVER_REGIONS=


# ----- SERVER_HOSTNAMES ------------------------------------------------------------------------------
# One or more exact servers by name, to use the same server every time.
# Default: empty (any)
SERVER_HOSTNAMES=


# #####################################################################################################
# PART 5: image and server version
# #####################################################################################################

# ----- SNAPPIER_IMAGE_TAG ----------------------------------------------------------------------------
# Which build of this Docker image to pull.
#   latest        the newest build; docker compose pull fetches new ones.
#   YYYY.MM.DD-N  one dated build, for example 2026.12.19-1, kept until you change this line.
# Default: latest
SNAPPIER_IMAGE_TAG=latest


# ----- SNAPPIER_VERSION ------------------------------------------------------------------------------
# Which Snappier Server the container downloads and runs each time it starts (the update channel).
#   stable   released builds. The default.
#   beta     test builds, which come out before the stable release.
#   2.0.8-2  one exact release, kept until you change this line. 2.0.7 or newer; older is refused.
# To update the server, restart the container; nothing else is needed. The start of  docker logs
# shows the channel, the installed and newest versions, and whether it updated.
# Each download is checked against the publisher's signature before it runs. The last good build is
# kept in DATA_DIR/.snappier-cli and is started when snappierserver.app cannot be reached.
# Release notes of every release (beta entries are marked "(beta)"):
#   https://snappierserver.app/CHANGELOG.md
# Default: stable
SNAPPIER_VERSION=stable


# #####################################################################################################
# PART 6: user and permissions
# #####################################################################################################

# ----- PUID ------------------------------------------------------------------------------------------
# The user ID Snappier Server runs as (not root, unless you set 0) and that owns every file it writes.
# At each start, as root, the container hands anything in DATA_DIR not owned by PUID:PGID to them,
# then checks that this user can write there. The result is in the first lines of the log:
#   docker logs snappier-server        look for "Ownership:" and "Write test:"
# So changing PUID later is safe: the next start fixes the files.
#
# How to find the right numbers: on the machine that holds DATA_DIR, run  id <your user name>
# and copy the numbers, e.g.  uid=1000(alex) gid=1000(alex)  gives PUID=1000 and PGID=1000.
# Pick the user you use to open, move and delete recordings (over SMB, a file manager, ssh).
#
# Platform by platform ("usually" means it depends on the order users were created; check with id):
#
#   Plain Linux (Debian, Ubuntu, Fedora, Mint, Raspberry Pi OS, a Linux VM)
#     The first user you created is 1000, with its own group 1000.  PUID=1000  PGID=1000
#
#   Unraid
#     99 / 100 (nobody / users). Unraid's shares and its "New Permissions" tool expect files owned
#     by nobody:users, and SMB users reach them through that. Use these on Unraid.  PUID=99  PGID=100
#
#   Synology DSM 7 (Container Manager)
#     The first user created during setup is 1026 and is an administrator; its main group is
#     users, 100. Users added later get 1027, 1028 and so on. Check over SSH (Control Panel >
#     Terminal & SNMP > enable SSH) with  id <user> . The DSM shared folder holding DATA_DIR must
#     also give that user Read/Write in Control Panel > Shared Folder > Edit > Permissions, or the
#     write test fails even with the right numbers.  Usually PUID=1026  PGID=100
#
#   QNAP QTS / QuTS hero (Container Station)
#     admin is 0 (root): do not use it. Users you create usually start at 500, group everyone
#     (100). Check over SSH with  id <user> . The shared folder must grant that user Read/Write.
#     Usually PUID=500  PGID=100
#
#   TrueNAS SCALE / Community Edition (24.10 Electric Eel and later)
#     Apps run as the built-in apps user, 568, group apps, 568. A dataset made with the "Apps"
#     preset gives that user modify rights through its ACL. With your own user instead, give it
#     modify rights on the dataset (Datasets > Permissions > Edit ACL).  PUID=568  PGID=568
#
#   OpenMediaVault
#     Users made in the OMV web interface start at 1000 and belong to the group users (100), which
#     OMV's shared folders are set up for.  Usually PUID=1000  PGID=100
#
#   Proxmox VE
#     In a VM: plain Linux, see above.
#     In an unprivileged LXC container (the default) IDs are shifted by 100000 on the Proxmox host:
#     user 1000 inside the container is 101000 on the host. Inside the LXC, use the container's own
#     numbers (usually 1000/1000). A folder bind-mounted from the host (mp0: ...) must then be owned
#     on the host by 101000:101000, or the LXC needs an lxc.idmap entry that maps 1000 straight
#     through. Without one of the two, chown fails and the write test fails.
#
#   CasaOS / ZimaOS
#     The first user is usually 1000 / 1000, the values CasaOS hands its own apps.
#     Usually PUID=1000  PGID=1000
#
#   Docker Desktop (macOS, Windows)
#     Ownership mostly does not apply on the host side: files in a shared folder show up as owned
#     by you whatever PUID is. Keep 1000/1000.
#
#   Rootless Docker, Podman
#     User IDs are remapped: root in the container is your own user on the host, and container
#     user N becomes a high number from /etc/subuid (your subuid start + N - 1). With PUID=1000
#     the files on the host belong to that high number. To have them owned by your own user, use
#     PUID=0 PGID=0 here (in rootless mode that is your user, not the host's root), or Podman's
#     --userns=keep-id.
#
#   DATA_DIR on an NFS share
#     With root_squash (the usual default) the container's root is "nobody" on the server, so the
#     ownership fix cannot chown anything. Use the numbers that own the export on the NFS server
#     (with all_squash: its anonuid / anongid).
#
#   DATA_DIR on an SMB/CIFS mount
#     Owner and group come from the mount's uid= and gid= options and chown has no effect. Set
#     PUID/PGID to those uid= / gid= values, and make sure file_mode/dir_mode allow writing.
#
#   root, 0 / 0
#     Works, but runs the server as root and defeats the point of PUID/PGID (rootless Docker and
#     Podman excepted, see above).
#
# Moving from an image that ran as root: the first start hands the whole data folder to PUID:PGID,
# so set them first (Unraid: 99/100), or the files end up owned by 1000:1000.
# Default: 1000
PUID=1000


# ----- PGID ------------------------------------------------------------------------------------------
# The group ID that goes with PUID; every file the server writes belongs to this group.
# Use the gid= number from  id <your user name> ; the list under PUID gives it per platform
# (Unraid 100, Synology 100, QNAP 100, TrueNAS 568, OpenMediaVault 100, most Linux 1000).
# Default: 1000
PGID=1000


# ----- UMASK -----------------------------------------------------------------------------------------
# Permissions of new files and folders.
#   0000  anyone can change or delete them. Handy when you manage recordings over an SMB share.
#   0022  the usual Linux setting: only the owner can change them, everyone can read them.
# Default: 0000
UMASK=0000


# #####################################################################################################
# PART 7: storage and time
# #####################################################################################################

# ----- DATA_DIR --------------------------------------------------------------------------------------
# The folder on this machine that holds everything the server keeps: settings (config.json), the
# guide, logs, recordings (Recordings), films (Movies), series (TVSeries) and the downloaded server
# builds. Back it up.
# A relative path counts from the folder the compose file is in. The folder is created on first start.
# Examples:
#   Linux:     DATA_DIR=/opt/snappier
#   Unraid:    DATA_DIR=/mnt/user/appdata/snappier
#   Synology:  DATA_DIR=/volume1/docker/snappier
# Default: ./data (a data folder next to the compose file)
DATA_DIR=./data


# ----- TZ --------------------------------------------------------------------------------------------
# Your time zone as an IANA name. Recording times use it.
# Examples: America/New_York, America/Chicago, America/Denver, America/Los_Angeles, Europe/London
# Full list: https://en.wikipedia.org/wiki/List_of_tz_database_time_zones
# Default: UTC
TZ=UTC


# #####################################################################################################
# PART 8: hardware (optional)
# #####################################################################################################

# ----- GPU_DEVICE (Intel or AMD graphics) ------------------------------------------------------------
# Gives the container the host's Intel or AMD GPU.
#   /dev/dri  Intel: Quick Sync for video encodes and for Comskip.
#             AMD: VA-API for video encodes; Comskip runs on the CPU.
#   empty     no GPU, or an NVIDIA GPU (that one uses DOCKER_RUNTIME below).
# Empty passes /dev/null, which exists on every system and does nothing.
# Default: empty (/dev/null)
GPU_DEVICE=


# ----- DOCKER_RUNTIME (NVIDIA graphics) --------------------------------------------------------------
# Gives the container the host's NVIDIA GPU.
#   nvidia  NVENC for video encodes and NVDEC for Comskip. The host needs the NVIDIA driver and the
#           NVIDIA Container Toolkit (on Unraid, the Nvidia Driver plugin).
#   empty   Docker's normal runtime, runc. Use it for Intel, AMD or no GPU.
# Default: empty (runc)
DOCKER_RUNTIME=

# ----- NVIDIA_VISIBLE_DEVICES (NVIDIA graphics) ------------------------------------------------------
# Which NVIDIA GPU the container gets. Used only together with DOCKER_RUNTIME=nvidia.
#   all     every NVIDIA GPU in the host (usual for one card).
#   GPU-... one card, by the UUID that  nvidia-smi -L  prints on the host.
#   empty   no NVIDIA GPU. Leave it empty if you have no NVIDIA card.
# To turn NVIDIA on: set DOCKER_RUNTIME=nvidia above and NVIDIA_VISIBLE_DEVICES=all here.
# Default: empty (void, no GPU)
NVIDIA_VISIBLE_DEVICES=


# ----- NVIDIA_DRIVER_CAPABILITIES (NVIDIA graphics) --------------------------------------------------
# Which parts of the NVIDIA driver are passed into the container. video is what NVENC (video encodes)
# and NVDEC (Comskip) need. Leave it empty unless you know you need something else.
# Default: empty (compute,video,utility)
NVIDIA_DRIVER_CAPABILITIES=


# ----- MEM_LIMIT -------------------------------------------------------------------------------------
# An optional cap on the container's memory, for example 8g or 4096m.
# A container that reaches the cap is stopped, recordings in progress included, so make it generous.
# Default: empty (no limit)
MEM_LIMIT=


# #####################################################################################################
# PART 9: server login
# #####################################################################################################

# ----- SNAPPIER_API_TOKEN ----------------------------------------------------------------------------
# The token the app and the dashboard log in with.
#   empty       Snappier Server creates its own token on first start. It appears in the dashboard's
#               preferences and is kept in config.json. This is the usual choice.
#   your token  a token of your choice. It is written into config.json at every start, so this line
#               always wins over a change made elsewhere.
# If you set one, keep this file private:  chmod 600 .env
# Default: empty
SNAPPIER_API_TOKEN=


# #####################################################################################################
# PART 10: commercial detection (optional)
# #####################################################################################################

# Comskip finds the commercials in recordings. The defaults suit most machines.
# To change a value, delete the # at the start of its last line and edit the number or path.


# ----- COMSKIP_THREADS -------------------------------------------------------------------------------
# Threads each Comskip scan uses. 0 lets Comskip choose.
# Default: 4
#COMSKIP_THREADS=4


# ----- SNAPPIER_COMSKIP_AT_ONCE ----------------------------------------------------------------------
# How many Comskip scans run at the same time. Read by Snappier Server itself.
# Lower it on a small machine; raise it if you record many shows at once and have cores to spare.
# Default: 2
#SNAPPIER_COMSKIP_AT_ONCE=2


# ----- COMSKIP_INI -----------------------------------------------------------------------------------
# A Comskip tuning file of your own, used instead of the image's file. Give the path INSIDE the
# container: DATA_DIR appears there as /root/SnappierServer, so a comskip.ini placed in DATA_DIR is
# /root/SnappierServer/comskip.ini.
# Default: the image's own file
#COMSKIP_INI=/root/SnappierServer/comskip.ini


# #####################################################################################################
# PART 11: advanced (optional)
# #####################################################################################################

# Only for setups where the automatic choices are wrong.
# To change a value, delete the # at the start of its last line and edit it.


# ----- SNAPPIER_GPU ----------------------------------------------------------------------------------
# The kind of GPU to use when detection guesses wrong: intel, amd, nvidia or none.
# Default: detected at each start
#SNAPPIER_GPU=intel


# ----- SNAPPIER_GPU_NODE -----------------------------------------------------------------------------
# The render node to use when the host has more than one under /dev/dri (for example two GPUs).
# Default: the first matching render node
#SNAPPIER_GPU_NODE=/dev/dri/renderD128


# ----- REMUX_AUDIO_BITRATE ---------------------------------------------------------------------------
# AAC bitrate for the second conversion run. A finished recording is converted to .mkv by copying
# its streams; only if that copy fails is it run again with the audio re-encoded, at this bitrate.
# If this line is not set, the older name CATCHUP_AUDIO_BITRATE is read. A value that is not a
# bitrate (such as 192k, 384k or 256000) falls back to 384k, noted in logs/ffmpeg_wrapper.log.
# Default: 384k
#REMUX_AUDIO_BITRATE=384k


# ----- SNAPPIER_RECORDING_SILENCE_SECONDS ------------------------------------------------------------
# How many seconds a live recording's file may stop growing before Snappier Server reconnects.
# The server looks at the file every 2 seconds. When it has not grown for this many seconds, the
# server closes the connection, opens a new one and carries on in a new file
# (name.part2, name.part3 ...).
# Why 30: IPTV providers differ. Some send live TV in a steady stream, others in lumps with normal
# pauses of 10 to 20 seconds. This image uses 30 so that a recording from either kind stays in one
# file. Snappier Server's standard value is 10, which suits a steady stream and notices a lost
# channel sooner.
#   lower   a channel that is really gone is noticed sooner, but normal pauses can split a recording.
#   higher  longer pauses stay in one file, but a channel that is really gone is noticed later, so
#           more of the show can be missing. At 30 it is noticed about 20 seconds later than at 10.
# Leave this at 30 unless you really need to change it.
# Read by Snappier Server itself, 2.0.8 and newer. 2.0.7 ignores it.
# Default: 30
#SNAPPIER_RECORDING_SILENCE_SECONDS=30


# #####################################################################################################
# PART 12: gluetun extras (keep these values unless you have a reason)
# #####################################################################################################

# ----- GLUETUN_DIR -----------------------------------------------------------------------------------
# The folder on this machine for gluetun's own files. A relative path counts from the folder the
# compose file is in. gluetun reads PUID and PGID from this file too and writes these files as them.
# Default: ./gluetun (a gluetun folder next to the compose file)
GLUETUN_DIR=./gluetun


# ----- FIREWALL_INPUT_PORTS --------------------------------------------------------------------------
# Ports gluetun's firewall lets in from your network. It must include 8000, the port Snappier Server
# listens on inside the container, whatever HOST_PORT is. Separate extra ports with commas.
# Default: 8000
FIREWALL_INPUT_PORTS=8000


# ----- FIREWALL_OUTBOUND_SUBNETS ---------------------------------------------------------------------
# Networks the server may reach directly instead of through the tunnel. Set it when your IPTV
# provider, a guide source or your own devices are on your home network.
# Write a range, not one address: for devices at 192.168.1.x use 192.168.1.0/24.
# Separate several with commas, for example 192.168.1.0/24,10.0.10.0/24
# It must not overlap the VPN's own addresses, such as WIREGUARD_ADDRESSES.
# Default: empty (everything goes through the tunnel)
FIREWALL_OUTBOUND_SUBNETS=


# ----- HTTP_CONTROL_SERVER_ADDRESS -------------------------------------------------------------------
# Where gluetun's built-in control server listens. gluetun's own default is :8000, which is Snappier
# Server's port, so this file moves it to :8001.
# Default: :8001 (gluetun's own default is :8000)
HTTP_CONTROL_SERVER_ADDRESS=:8001


# ----- DNS_UPSTREAM_RESOLVER_TYPE and DNS_UPSTREAM_RESOLVERS ----------------------------------------
# How gluetun's built-in DNS server asks for addresses, inside the tunnel. gluetun's own default is
# DNS over TLS to Cloudflare. This file keeps this image's earlier choice, plain DNS to Quad9
# (9.9.9.9 and 149.112.112.112); the queries still travel inside the tunnel.
#   DNS_UPSTREAM_RESOLVER_TYPE  plain, dot (DNS over TLS) or doh (DNS over HTTPS)
#   DNS_UPSTREAM_RESOLVERS      quad9, cloudflare, google, ... (names from the gluetun wiki's DNS page)
# These replace the older DNS_PLAINTEXT_ADDRESS, which current gluetun reads differently.
# Default: plain and quad9 (as shipped; gluetun's own defaults are dot and cloudflare)
DNS_UPSTREAM_RESOLVER_TYPE=plain
DNS_UPSTREAM_RESOLVERS=quad9


# ----- BLOCK_MALICIOUS -------------------------------------------------------------------------------
# gluetun's block list of malicious sites. gluetun turns it on unless told otherwise; it is off here
# because a block list can catch IPTV, guide or logo addresses and break playback.
# Default: off (gluetun's own default is on)
BLOCK_MALICIOUS=off


# ----- HTTPPROXY -------------------------------------------------------------------------------------
# gluetun's built-in HTTP proxy, which other programs could use to send traffic through the VPN.
# Snappier Server does not need it.
# Default: off
HTTPPROXY=off


# #####################################################################################################
# PART 13: EXPERIMENTAL AND UNSUPPORTED: recording stitcher (optional, off)
# #####################################################################################################

# !!! EXPERIMENTAL AND UNSUPPORTED. CAN CORRUPT OR DESTROY RECORDINGS. USE AT YOUR OWN RISK. !!!
# This Docker-image helper is not part of Snappier Server and is not supported by Snappy Code,
# the development team behind Snappier IPTV and Snappier Server. Do not contact them for stitcher support.
# After checking a merged recording, it DELETES the source pieces and their associated files.
# Missing footage from a server restart or connection loss cannot be restored: expect gaps and jumps.
# !!! WARNING: THIS CAN CORRUPT FILES OR DESTROY RECORDINGS. CHECKS DO NOT PREVENT EVERY FAILURE. !!!
# A successful check does not guarantee a playable or valid result. Keep independent backups of
# anything you cannot afford to lose before enabling it.
# No support or warranty is provided. Leave false below unless you accept these risks; change to true
# only to opt in.


# ----- STITCH_RECORDINGS -----------------------------------------------------------------------------
# When Snappier Server restarts in the middle of a recording (an update, a reboot, a nightly backup that
# stops containers), or loses its connection to your provider, it carries on in a new file
# (name.part2.mkv, name.part3.mkv ...). Snappier Server's own catch-up recovery is the primary way to
# get a whole recording back; this is the fallback for what that does not recover.
#   false  nothing runs; no file is touched. The default.
#   true   at start and then every 30 minutes, recordings split into several files are found by their
#          names, the pieces are compared packet by packet, and they are joined into ONE file named
#          like the first piece. The result is checked, and only then are the pieces DELETED and
#          Comskip is run on the new file (if commercial detection is on in the dashboard).
# Time the server was down is NOT recoverable: where pieces do not overlap they are joined end to end,
# so the file has a JUMP CUT there. Anything that does not fit is left exactly as it is.
# Read the README section "Recording stitcher" before turning this on. Progress is logged to
#   docker logs snappier-server        and        DATA_DIR/logs/stitch.log
# Default: false
# false is safe: the stitcher does not run or touch files. To opt in, change false to true.
# true accepts the risk of file corruption, recording loss, gaps, jumps, and deletion of the
# original pieces after checks.
STITCH_RECORDINGS=false
```

</details>

Snappier Server also has its own VPN or proxy setting for provider traffic (dashboard: **Settings → IPTV Provider →
Send provider traffic through a VPN or proxy**). Use that or gluetun, not both.

---

## Versions and updates

There are two separate things to keep current:

| What | How to update |
|---|---|
| **Snappier Server** | Restart the container: `docker compose restart`. It downloads the newest release on your `SNAPPIER_VERSION` channel, or keeps the cached one if nothing is newer. |
| **The image** (Debian, FFmpeg, Comskip, scripts) | `docker compose pull && docker compose up -d`. A new image is built on the 1st of each month with the newest FFmpeg, packages and sources. It is published only if it passes its tests on both `amd64` and `arm64`; otherwise `latest` stays as it was. |

### Update channels and changelogs

| `SNAPPIER_VERSION` | What runs |
|---|---|
| `stable` (default) | Released builds. |
| `beta` | Test builds, which come out before the stable release. |
| An exact release such as `2.0.8-2` | That build, until you change the line. Use it to hold a version or roll back. Releases older than 2.0.7 are refused. |

Release notes for every release, beta entries marked `(beta)`: [snappierserver.app/CHANGELOG.md](https://snappierserver.app/CHANGELOG.md)

Image tags:

- `latest` (default): the newest build.
- Dated tags in the form `YYYY.MM.DD-N` pin one build. Set one with `SNAPPIER_IMAGE_TAG` in `.env`.

Each start shows what happened in the `Snappier Server version` part of `docker logs snappier-server`:

```
 Snappier Server version
   Channel:         stable, released builds (SNAPPIER_VERSION=stable)
   Installed:       2.0.7-15
   Newest:          2.0.7-15
   Status:          Up to date
   Changelog:       https://snappierserver.app/CHANGELOG.md
```

`Status:` is one of `Up to date`, `New version X found, downloading` followed by `Downloaded and signature verified`,
`Pinned to X`, or `Site unreachable, starting the last verified build X`. Downloaded builds are kept in
`DATA_DIR/.snappier-cli` (the newest three).

---

## Your files

Everything is kept under `DATA_DIR` (`./data` next to the compose file by default). The folder is created on the first
start.

```
data/
├── config.json     # Snappier Server's settings, including the API token
├── Recordings/     # Recordings
├── Movies/         # Downloaded films
├── TVSeries/       # Downloaded series
├── PVR/            # Recording rules and schedules
├── epg/            # Cached TV guide
├── logs/           # Server, FFmpeg and Comskip resume logs
├── Xtream/         # Provider channel catalog
├── certs/          # Mounted read-only into the server at /opt/SnappierServer/certs
└── .snappier-cli/  # Downloaded Snappier Server builds (the newest three)
```

To keep your setup and recording rules, back up `config.json` and `PVR/`.

**API token.** Leave `SNAPPIER_API_TOKEN` empty and Snappier Server creates its own token on the first start. It is
shown in the dashboard's preferences and stored as `api_token` in `config.json`. Set `SNAPPIER_API_TOKEN` only to use a
token of your choice; it is then written into `config.json` at every start.

---

## GPU acceleration

| GPU | Set in `.env` | Comskip decoding | Video encodes |
|---|---|---|---|
| Intel (Broadwell and newer) | `GPU_DEVICE=/dev/dri` | Quick Sync | Quick Sync |
| AMD | `GPU_DEVICE=/dev/dri` | CPU | VA-API |
| NVIDIA | `DOCKER_RUNTIME=nvidia` and `NVIDIA_VISIBLE_DEVICES=all` | NVDEC | NVENC |
| None | nothing | CPU | CPU |

- Each GPU encoder is tested once with a single frame. An encode the GPU cannot do stays on the CPU.
- A Comskip scan that fails on the GPU is run again on the CPU. Comskip's analysis itself always runs on the CPU; only
  decoding moves to the GPU.
- Recording, remuxing and catch-up copy the stream without re-encoding, so they never use the GPU and barely use the
  CPU.
- NVIDIA needs the NVIDIA driver and the
  [NVIDIA Container Toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html)
  on the host. The Intel and AMD drivers are Debian's packages and are already in the image.
- If detection guesses wrong, set `SNAPPIER_GPU` to `intel`, `amd`, `nvidia` or `none` in `.env`. `none` keeps
  everything on the CPU.
- If the host has more than one render node, set `SNAPPIER_GPU_NODE` to the one to use, for example
  `/dev/dri/renderD129`.

To check that an Intel or AMD GPU works, run this. It prints `GPU-OK` on success:

```bash
docker exec snappier-server ffmpeg.real -hide_banner -loglevel error -init_hw_device vaapi=va:/dev/dri/renderD128 -f lavfi -i testsrc2=size=1920x1080:rate=30 -t 3 -vf format=nv12,hwupload -c:v h264_vaapi -f null - && echo GPU-OK
```

---

## Commercial detection

With **Enable Commercial Skipping** switched on in the dashboard's Settings, Comskip scans each finished recording and
writes a `.edl` file next to it that marks the commercial breaks. Players use it to skip them.

| Variable | Default | What it does |
|---|---|---|
| `COMSKIP_THREADS` | `4` | Threads per scan. Raise it on a large CPU, lower it on a small one. `0` lets Comskip choose. |
| `SNAPPIER_COMSKIP_AT_ONCE` | `2` | How many scans run at the same time. Read by Snappier Server itself. |
| `COMSKIP_INI` | the image's own file | Path **inside the container** to a tuning file of your own. Put the file in the data folder and set, for example, `COMSKIP_INI=/root/SnappierServer/comskip.ini`. |

Recreate the container after changing them: `docker compose up -d`.

**Scans cut short by a stop.** Snappier Server starts a scan only when a recording finishes. If the container stops
during a scan, this image runs that scan again shortly after the next start. `logs/comskip_resume.log` in the data
folder records what it picked up. Each recording is retried once (tracked in `Recordings/.comskip-resume-done`),
because a scan that finds no commercials leaves the same traces as one that was cut short.

**Why markers can appear some minutes after a long recording ends.** A long recording is made in parts, and the parts
are scanned two at a time (`SNAPPIER_COMSKIP_AT_ONCE`), so the last markers arrive after the last parts are scanned.

---

## On a VPS

- **The port.** Leave `HOST_IP` empty and put a reverse proxy (Caddy, nginx, Cloudflare Tunnel, Tailscale Serve) in
  front on the same machine, or set `HOST_IP` to the machine's Tailscale IP. See
  [Who can reach the server](#who-can-reach-the-server).
- **Memory.** There is no limit by default. Set `MEM_LIMIT` (for example `8g`) to add one. A container that reaches
  the limit is stopped, recordings in progress included, so make it generous.
- **Not root.** The server runs as `PUID`:`PGID`. See [Choosing PUID and PGID](#choosing-puid-and-pgid).

---

## Everyday commands

Run these in the folder with the compose file. For the VPN setup, add `-f docker-compose.vpn.yml` after
`docker compose`.

```bash
docker compose up -d                          # start, or apply .env changes
docker compose restart                        # restart (picks up a new Snappier Server release)
docker compose pull && docker compose up -d   # update the image
docker compose logs -f snappier-server        # follow the server's log
docker compose down                           # stop and remove the containers (your data stays)
```

---

## Troubleshooting

<details>
<summary>The app or the dashboard cannot connect</summary>

- Look for the address line at the top of `docker logs snappier-server`: `Dashboard and app address: ...`. If it is
  `http://127.0.0.1:8000` with a `NOTE`, `HOST_IP` is empty and only the Docker host itself can connect. Set it to
  the host's LAN IP and run `docker compose up -d`. See [Who can reach the server](#who-can-reach-the-server).
- Connect to `http://<HOST_IP>:<HOST_PORT>` (default port `8000`).
- With the VPN setup, set `FIREWALL_OUTBOUND_SUBNETS` to your LAN subnet. See [VPN (optional)](#vpn-optional).

</details>

<details>
<summary>The dashboard works but playback in the app fails (VPN setup)</summary>

Set `PUBLIC_BASE_URL` in `.env` to the address the app uses, such as `http://192.168.1.50:8000`, and run
`docker compose -f docker-compose.vpn.yml up -d`. Then restart the app so it fetches fresh stream addresses.

</details>

<details>
<summary>Permission errors, or files owned by the wrong user</summary>

- Check `PUID` and `PGID` in `.env` against `id <user>` on the host. See
  [Choosing PUID and PGID](#choosing-puid-and-pgid).
- At every start the container fixes ownership in the data folder and then runs a write test. Read the
  `User and permissions` lines at the start of the log:

  ```bash
  docker logs snappier-server 2>&1 | head -n 40
  ```

  `Ownership: all correct` or `Ownership: N item(s) fixed` is fine. `Ownership: WARNING: N of M item(s) could not be
  given to ...` and `Write test: FAILED  <folder>: ... cannot write here` mean the data folder is on a share or file
  system that refuses ownership changes (NFS, SMB, a Proxmox LXC bind mount). Fix the permissions on the host, or set
  `PUID` and `PGID` to the IDs that already own the folder; see [Choosing PUID and PGID](#choosing-puid-and-pgid).

</details>

<details>
<summary>The server does not start</summary>

```bash
docker logs snappier-server 2>&1 | head -n 60
```

Look at the `Snappier Server version` part:

- `Status: Site unreachable, and no verified build is cached; cannot start`: the first start needs internet access to
  download Snappier Server. The `Site error:` line above it gives the reason. Check the host's (or the VPN's)
  connection; the container tries again at every restart.
- `ERROR: SNAPPIER_VERSION must be stable, beta or a release like 2.0.8-2`: fix the value in `.env`.
- `Status: SIGNATURE CHECK FAILED for X, not using it`: the download did not match the publisher's signature and was
  not used. Try again later.
- `ERROR: ... is missing or not executable` under `Data and settings`: the server program was not installed; the lines
  above it say why.

</details>

<details>
<summary>A recording is split into many parts</summary>

Snappier Server looks at a live recording's file every 2 seconds. When the file has not grown for
`SNAPPIER_RECORDING_SILENCE_SECONDS`, it closes the connection, opens a new one and carries on in a new file
(`name.part2`, `name.part3` and so on).

This image sets the value to `30`. IPTV providers differ: some send live TV in a steady stream, others in lumps with
normal pauses of 10 to 20 seconds. With `30`, a recording from either kind stays in one file. Snappier Server's standard
value is `10`, which suits a steady stream and notices a lost channel about 20 seconds sooner.

- **Check the value in effect:**

  ```bash
  docker exec snappier-server printenv SNAPPIER_RECORDING_SILENCE_SECONDS
  ```

  It should print `30`. If it prints nothing, the image is older than this setting: run
  `docker compose pull && docker compose up -d`. If it prints another number, that number is set in your `.env`.
- **Check the Snappier Server version.** 2.0.8 and newer use the setting; 2.0.7 ignores it. The version is on the
  `Installed:` line at the top of `docker logs snappier-server`.
- **Some parts are expected.** A recording always carries on in a new file after a restart of the server or the
  container, and after an outage longer than this setting.
- **If a recording is still split often** with `30` in effect and no restarts or outages, your provider may pause for
  longer. Set a higher number in `.env`, for example `SNAPPIER_RECORDING_SILENCE_SECONDS=45`, and run
  `docker compose up -d`. Otherwise leave it at the default.

</details>

<details>
<summary>The GPU is not used</summary>

- Intel or AMD: check that `GPU_DEVICE=/dev/dri` is set and run the test command under
  [GPU acceleration](#gpu-acceleration).
- NVIDIA: check that `DOCKER_RUNTIME=nvidia` is set and that the NVIDIA Container Toolkit is installed on the host.
- If detection picks the wrong GPU, set `SNAPPIER_GPU`. With several render nodes, set `SNAPPIER_GPU_NODE`.
- Recording, remuxing and catch-up never use the GPU; that is expected.

</details>

<details>
<summary>Commercial detection uses a lot of CPU</summary>

Lower `COMSKIP_THREADS` or `SNAPPIER_COMSKIP_AT_ONCE`. On Intel or NVIDIA, passing in the GPU moves Comskip's decoding
off the CPU. If you do not skip commercials, switch **Enable Commercial Skipping** off in the dashboard's Settings.

</details>

<details>
<summary>Where the logs are</summary>

| Log | Where |
|---|---|
| Container output (start-up summary, then the server's own output) | `docker logs snappier-server` |
| Snappier Server and FFmpeg logs (`ffmpeg_wrapper.log`, provider logins masked) | `logs/` in the data folder |
| Resumed Comskip scans | `logs/comskip_resume.log` in the data folder |

</details>

<details>
<summary>Start over</summary>

```bash
docker compose down
docker compose pull
docker compose up -d
```

To also reset Snappier Server's settings, delete `data/config.json` before starting. Deleting the whole `data/` folder
**also deletes your recordings**.

</details>

---

## Recording stitcher (experimental, unsupported)

> [!CAUTION]
> **UNSUPPORTED EXPERIMENT. IT CAN CORRUPT FILES OR DESTROY RECORDINGS, EVEN WHEN ITS CHECKS PASS.**
> This is not part of Snappier Server, and it is not supported by Snappy Code.
>
> - This helper exists in this Docker image only. It is **not supported by Snappy Code**, the development team
>   behind Snappier IPTV and Snappier Server. Do not contact them for stitcher support.
> - Missing footage from a server restart or connection loss **cannot be restored**. Joined recordings can have
>   gaps and jumps where that footage is missing.
> - **There is a real risk of file corruption or complete recording loss.** Verification cannot detect every
>   problem or guarantee a valid, playable result. Keep independent backups of anything you cannot afford to lose
>   **before enabling it**. The original pieces are deleted after checks, so they are not a backup afterward.
> - It comes with **no support and no warranty**. Issues, questions and requests about it are not accepted.
> - It is **off by default**. Turning it on is entirely **at your own risk**.
> - It **deletes files** in your Recordings folder (the pieces, once the joined file has passed its checks). Keep a backup
>   of anything you cannot lose.

**What it is for.** When Snappier Server restarts in the middle of a recording (an update, a reboot, a nightly backup that
stops containers), or loses its connection to your provider, the recording carries on in a new file: `Show.mkv`,
`Show.part2.mkv`, `Show.part3.mkv`, and so on. Snappier Server's own catch-up recovery is the primary way to get a whole
recording back, and it is the one to rely on. The stitcher is a fallback for the recordings that recovery does not make whole:
it joins the pieces into **one file**, so you do not end up with a show spread over four, five or thirty files.

**There will be jump cuts.** While the server is down nobody is recording, so that time does not exist in any file and cannot
be recovered. Where two pieces do not overlap, the stitcher joins them end to end, and the picture jumps forward at that point.
That is expected, not a fault. A recording that was cut by a restart is never going to be seamless.

**Turning it on.** In `.env`, set:

```ini
STITCH_RECORDINGS=true
```

then run `docker compose up -d`. Left at `false` (the default), nothing runs and no file is ever touched. The start-up log of the
container then prints a clearly marked block saying the stitcher is on.

**What it does.**

1. Shortly after the container starts, and then every 30 minutes, it scans the Recordings folder. The log says how many recording
   files it saw and how many recordings are split into several files.
2. The files of one recording are found by their names: everything before `.partN` (or ` (catch-up)`) is the recording's own id,
   so the pieces of a recording are exactly the files that share it. No guessing from titles or times.
3. Every piece is a copy of the same provider stream, so where two pieces overlap their video packets are identical. The stitcher
   compares the packets (size and CRC) to place every piece on one timeline, uses overlapping time once, and joins pieces that
   do not overlap end to end. A catch-up copy of the whole window, if the server made one, is used as the main piece, and the
   live pieces inside it are redundant. Leftover `.ts` files are converted to `.mkv` first, the way the server does.
4. The joined file is built beside the originals and **checked before anything is deleted**: its video packets must equal the
   plan packet for packet, it must have the same streams, its audio must span its video without a hole or a repeat at the joins,
   and the joins and both ends must decode.
   Then FFmpeg plays 10 seconds on each side of **every join** and samples of the rest. If playback
   stops, pictures are missing, or a join has clearly more decoding errors than the pieces had there, nothing is deleted.
5. Only then does it take the recording's own name, and the other pieces, their commercial marks and their metadata are deleted.
   Comskip then runs on the new file, if commercial detection is on in the dashboard.

**What it leaves alone, with the reason in the log.** A recording that is still scheduled or running, and one with any file
written in the last 15 minutes. Pieces whose video or audio format differs from the others. Pieces it cannot put in order with
certainty. Overlaps that do not match exactly, and any piece that holds something the joined file would not have, or would have
twice. Anything that fails the check. If the free space is too small, it does nothing. When it cannot join a recording reliably,
it leaves every file of that recording as it is. Pieces with a gap between them are joined only 6 hours after the last one was
written, because Snappier Server may still fetch a complete copy. The stitcher never changes a recording
unless the checked result exists.

**Where to look.** `docker logs snappier-server` and `DATA_DIR/logs/stitch.log` show every scan, each recording with its plan,
and the result of each check.

**Limits.** It needs free space in the Recordings folder of about twice the size of the joined file while it works. Reading
every piece takes time on a large library; it runs at the lowest CPU and disk priority. It is tested here on synthetic and real
recordings, not on every provider and every stream, which is the reason it is off by default. If the stitcher misbehaves, set
`STITCH_RECORDINGS=false` and run `docker compose up -d`; nothing else stays behind.

## Advanced

<details>
<summary>Build the image yourself</summary>

The compose files only pull the published image. To use an image you built yourself, build it from a clone of this
repository under the same name, then start as usual:

```bash
docker build -t ghcr.io/mackid1993/snappier-server:latest .
docker compose up -d
```

Compose uses your image as long as you do not run `docker compose pull`. The build downloads the
newest FFmpeg build from [BtbN](https://github.com/BtbN/FFmpeg-Builds), verifies its checksum, compiles upstream Comskip
against it, and runs the build-time tests. When you build again later, add `--pull --no-cache` to `docker build`, so
Docker fetches the newest FFmpeg and packages instead of reusing the ones from your last build.

</details>

<details>
<summary>Every variable</summary>

Defaults apply when a line is empty or missing. Every variable in `.env` reaches the container.

**Image and server**

| Variable | Default | What it does |
|---|---|---|
| `SNAPPIER_IMAGE_TAG` | `latest` | Which image tag to pull. Dated tags (`YYYY.MM.DD-N`) pin one build. |
| `SNAPPIER_VERSION` | `stable` | Which Snappier Server is downloaded and run at each start: `stable` (released builds), `beta` (test builds, out first), or an exact release such as `2.0.8-2`. Releases older than 2.0.7 are refused. A restart updates the server. Each download is checked against the publisher's signature, and the last good build is kept in `DATA_DIR/.snappier-cli`. Release notes: [snappierserver.app/CHANGELOG.md](https://snappierserver.app/CHANGELOG.md). |

**Network**

| Variable | Default | What it does |
|---|---|---|
| `HOST_IP` | empty (`127.0.0.1`) | The address of this machine that the port is opened on. Empty means only this machine can connect, so the Snappier IPTV app cannot. Set the machine's LAN IP (for example `192.168.1.50`). A Tailscale IP limits it to the tailnet. `0.0.0.0` opens it on every address, a public one included; Docker's published ports are not blocked by `ufw` or `firewalld`. Empty is right for a VPS or a reverse proxy on the same machine. |
| `HOST_PORT` | `8000` | The port on the machine. The container always listens on `8000` inside. |
| `PUBLIC_BASE_URL` | empty | VPN setup only, and required there. The address the app uses to reach the server, for example `http://192.168.1.50:8000`. Without it, the server gives the app an internal Docker address and playback fails. |

**User and permissions**

| Variable | Default | What it does |
|---|---|---|
| `PUID` | `1000` | The user the server runs as and that owns everything it writes. See [Choosing PUID and PGID](#choosing-puid-and-pgid) for each platform. |
| `PGID` | `1000` | The group the server runs as and that owns everything it writes. At each start, anything in the data folder not owned by `PUID`:`PGID` is fixed. |
| `UMASK` | `0000` | Permissions of new files. `0000` makes files deletable by anyone, which helps with SMB shares. `0022` is the usual Linux default. |

**Storage and time**

| Variable | Default | What it does |
|---|---|---|
| `DATA_DIR` | `./data` | The host folder that holds everything: settings (`config.json`), guide, logs, recordings (`Recordings`), films (`Movies`), series (`TVSeries`) and downloaded server builds. Relative paths are relative to the compose file's folder. Created on the first start. |
| `TZ` | `UTC` | IANA time zone, for example `America/New_York`. Used for recording times. |

**Hardware**

| Variable | Default | What it does |
|---|---|---|
| `GPU_DEVICE` | empty (`/dev/null`, no GPU) | Set `/dev/dri` for an Intel or AMD GPU. Intel: Quick Sync for video encodes and Comskip. AMD: VA-API video encodes, Comskip on the CPU. |
| `DOCKER_RUNTIME` | empty (`runc`) | Set `nvidia` for an NVIDIA GPU (NVENC encodes, NVDEC for Comskip). Needs the NVIDIA driver and the NVIDIA Container Toolkit on the host. |
| `NVIDIA_VISIBLE_DEVICES` | empty (`void`, no GPU) | Which NVIDIA GPU the container gets: `all`, or one GPU's UUID from `nvidia-smi -L`. Set it together with `DOCKER_RUNTIME=nvidia`. |
| `NVIDIA_DRIVER_CAPABILITIES` | empty (`compute,video,utility`) | Driver parts passed in; `video` is what NVENC and NVDEC need. Leave it empty. |
| `MEM_LIMIT` | empty (no limit) | Optional memory limit, such as `8g`. A container that reaches it is stopped, recordings in progress included, so make it generous. |

**Server login**

| Variable | Default | What it does |
|---|---|---|
| `SNAPPIER_API_TOKEN` | empty | Leave empty and Snappier Server creates its own token on the first start (shown in the dashboard's preferences and kept in `config.json`). Set it only to use a token of your choice; it is then written into `config.json` at every start. Keep `.env` private (`chmod 600 .env`). |

**Commercial detection** (optional, commented out in `.env`)

| Variable | Default | What it does |
|---|---|---|
| `COMSKIP_THREADS` | `4` | Threads per Comskip scan. `0` lets Comskip choose. |
| `SNAPPIER_COMSKIP_AT_ONCE` | `2` | How many scans run at the same time. Read by Snappier Server itself. |
| `COMSKIP_INI` | the image's own file | Path inside the container to your own tuning file, for example `/root/SnappierServer/comskip.ini` for a file in the data folder. |

**Advanced** (optional, commented out in `.env`)

| Variable | Default | What it does |
|---|---|---|
| `SNAPPIER_GPU` | detected | `intel`, `amd`, `nvidia` or `none`, if GPU detection guesses wrong. |
| `SNAPPIER_GPU_NODE` | first matching render node | The `/dev/dri/renderD*` node to use when there are several. |
| `REMUX_AUDIO_BITRATE` | `384k` | AAC bitrate for the second conversion run, used only when copying a recording's audio into `.mkv` fails and the audio is re-encoded. If it is not set, the older name `CATCHUP_AUDIO_BITRATE` is read. A value that is not a bitrate (such as `192k`, `384k` or `256000`) falls back to `384k`, with a line in `logs/ffmpeg_wrapper.log`. |
| `SNAPPIER_RECORDING_SILENCE_SECONDS` | `30` (Snappier Server's standard value is `10`) | Seconds a live recording's file may stop growing before Snappier Server reconnects and carries on in a new file (`.part2`, `.part3` and so on). Leave it at the default unless you really need to change it. Read by Snappier Server itself, 2.0.8 and newer; 2.0.7 ignores it. See "A recording is split into many parts" under [Troubleshooting](#troubleshooting). |

**Experimental and unsupported** (not part of Snappier Server; not supported by its developer; see [Recording stitcher](#recording-stitcher-experimental-unsupported))

| Variable | Default | What it does |
|---|---|---|
| `STITCH_RECORDINGS` | `false` | **Experimental: can corrupt files or destroy recordings even when checks pass.** Joins split recordings and deletes the original pieces after checks. Keep independent backups. Off by default. At your own risk. |

**VPN** (`example.vpn.env` only; these are gluetun's own variables, see the
[gluetun wiki](https://github.com/qdm12/gluetun-wiki))

| Variable | Default | What it does |
|---|---|---|
| `VPN_SERVICE_PROVIDER` | empty, required | Provider name in lowercase as gluetun names it: `mullvad`, `nordvpn`, `protonvpn`, `private internet access`, `surfshark`, `airvpn`, `custom` and others. |
| `VPN_TYPE` | `wireguard` | `wireguard` or `openvpn`, depending on the provider. |
| `WIREGUARD_PRIVATE_KEY` | empty | WireGuard private key (most providers). |
| `WIREGUARD_PRESHARED_KEY` | empty | WireGuard preshared key (some providers). |
| `WIREGUARD_ADDRESSES` | empty | WireGuard interface addresses (some providers; Mullvad and AirVPN need them). |
| `OPENVPN_USER`, `OPENVPN_PASSWORD` | empty | OpenVPN login. |
| `SERVER_COUNTRIES`, `SERVER_CITIES`, `SERVER_REGIONS`, `SERVER_HOSTNAMES` | empty | Optional server choice. |
| `GLUETUN_DIR` | `./gluetun` | Host folder for gluetun's own data. |
| `FIREWALL_INPUT_PORTS` | `8000` | Ports gluetun's firewall lets in. Must include `8000`. |
| `FIREWALL_OUTBOUND_SUBNETS` | empty | LAN subnets the server may reach outside the tunnel, for example `192.168.1.0/24`, when the IPTV provider, a local guide source or your devices are on the LAN. |
| `HTTP_CONTROL_SERVER_ADDRESS` | `:8001` | gluetun's control server, moved off `8000` so it does not collide with Snappier Server. |
| `DNS_UPSTREAM_RESOLVER_TYPE`, `DNS_UPSTREAM_RESOLVERS` | `plain`, `quad9` | How gluetun's DNS server resolves names inside the tunnel: plain DNS to Quad9 (`9.9.9.9`, `149.112.112.112`). gluetun's own defaults are `dot` and `cloudflare`. These replace the older `DNS_PLAINTEXT_ADDRESS`. |
| `BLOCK_MALICIOUS` | `off` | gluetun's malicious-domain blocklist, turned off. |
| `HTTPPROXY` | `off` | gluetun's built-in HTTP proxy, turned off. |

Everything else is set in Snappier Server's dashboard.

</details>

---

## License

This repository is under the [MIT License](LICENSE). You are more than welcome to fork it and make it your own:
change whatever you like, remix it, redistribute it, build on it, under the terms of the MIT License.

Snappier Server is under its own license. It is downloaded when the container starts and is not part of this
repository. Third-party software in the image (FFmpeg, Comskip and Debian packages) keeps its own licenses.
`/usr/share/doc/snappier-server/SOURCES` in the image records exactly what was built into it.

---

## Thanks

This image grew out of [RyDizz214's snappier-server-docker](https://github.com/RyDizz214/snappier-server-docker), the
first Docker packaging of Snappier Server. Thank you to RyDizz214 for getting it started.

Thanks also to [FFmpeg](https://ffmpeg.org), [BtbN](https://github.com/BtbN/FFmpeg-Builds) for the FFmpeg builds,
[Comskip](https://github.com/erikkaashoek/Comskip) by Erik Kaashoek, and [gluetun](https://github.com/qdm12/gluetun)
by Quentin McGaw.
