#!/usr/bin/env python3
"""[mackid1993] config_guard.py: keeps copies of config.json and puts the settings back when they vanish.

config.json holds everything set up in the dashboard. This helper watches the file:

  * Each time it changes and still holds at least one provider, playlist login, guide source or media
    server, a copy is kept in config-backups/ in the data folder (the newest KEEP of them).
  * If one change empties every one of those lists at once, in a file that is otherwise the same
    install, that is not something the dashboard lets a person do in one step. The file is put back
    from the newest copy and the emptied one is kept beside the copies as config.emptied-<time>.json.
  * At container start (--once) a config.json that is empty or cannot be read is put back the same way.

Removing things one list at a time is left alone, and so is a config.json deleted to start over.
CONFIG_GUARD=0 turns the helper off.
"""
import glob
import json
import os
import shutil
import sys
import time

CONFIG = os.environ.get("CONFIG_GUARD_FILE", "/root/SnappierServer/config.json")
COPIES = os.path.join(os.path.dirname(CONFIG), "config-backups")
LISTS = ("iptv_providers", "playlists", "epg_urls", "plex_servers")
SAME_INSTALL = ("xtream_created_at", "plex_client_id", "snappier_client_key", "created_at")
KEEP = 5
EVERY = 2


def log(msg):
    print("[config-guard] %s %s" % (time.strftime("%Y-%m-%dT%H:%M:%S%z"), msg), flush=True)


def read(path):
    """The settings in path, or None when it is missing, empty or not a JSON object."""
    try:
        with open(path) as f:
            cfg = json.load(f)
    except (OSError, ValueError):
        return None
    return cfg if isinstance(cfg, dict) else None


def filled(cfg):
    return [k for k in LISTS if cfg.get(k)]


def same_install(a, b):
    keys = [k for k in SAME_INSTALL if a.get(k) and b.get(k)]
    return bool(keys) and all(a[k] == b[k] for k in keys)


def copies():
    return sorted(glob.glob(os.path.join(COPIES, "config.good-*.json")))


def newest_copy():
    for path in reversed(copies()):
        cfg = read(path)
        if cfg and filled(cfg):
            return path, cfg
    return None, None


def write_like_config(src, dst):
    """Copy src over dst through a file beside dst, so a stop in the middle cannot leave half a file."""
    tmp = dst + ".guard-tmp"
    shutil.copyfile(src, tmp)
    if os.path.exists(dst):
        shutil.copymode(dst, tmp)
    with open(tmp) as f:
        os.fsync(f.fileno())
    os.replace(tmp, dst)


def keep_copy(cfg):
    path, last = newest_copy()
    if last == cfg:
        return
    os.makedirs(COPIES, mode=0o700, exist_ok=True)
    new = os.path.join(COPIES, "config.good-%s.json" % time.strftime("%Y%m%d-%H%M%S"))
    shutil.copyfile(CONFIG, new + ".tmp")
    os.chmod(new + ".tmp", 0o600)
    if read(new + ".tmp") != cfg:  # the file changed while it was being copied; the next pass takes it
        os.remove(new + ".tmp")
        return
    os.replace(new + ".tmp", new)
    for old in copies()[:-KEEP]:
        os.remove(old)


def put_back(why):
    path, good = newest_copy()
    if not path:
        return False
    if os.path.exists(CONFIG):
        os.makedirs(COPIES, mode=0o700, exist_ok=True)
        aside = os.path.join(COPIES, "config.emptied-%s.json" % time.strftime("%Y%m%d-%H%M%S"))
        shutil.copyfile(CONFIG, aside)
        os.chmod(aside, 0o600)
    write_like_config(path, CONFIG)
    log("%s; config.json was put back from %s (%s)" % (
        why, os.path.basename(path), ", ".join("%d %s" % (len(good[k]), k) for k in filled(good))))
    return True


def check(at_start=False):
    """One look at config.json. Returns True when it was put back."""
    if not os.path.exists(CONFIG):
        return False
    cfg = read(CONFIG)
    if cfg is None:
        # While the server runs, an unreadable file is a save in progress. At start nothing is writing it.
        if at_start:
            return put_back("config.json was empty or unreadable at start")
        return False
    if filled(cfg):
        keep_copy(cfg)
        return False
    path, good = newest_copy()
    if good and (len(filled(good)) >= 2 and same_install(good, cfg) or (at_start and len(cfg) <= 1)):
        return put_back("every provider, playlist login, guide source and media server left config.json in one change")
    return False


def main():
    if os.environ.get("CONFIG_GUARD", "1").strip().lower() in ("0", "false", "no", "off"):
        return
    if "--once" in sys.argv:
        check(at_start=True)
        return
    log("watching config.json; copies are kept in %s" % COPIES)
    seen = None
    while True:
        try:
            st = os.stat(CONFIG)
            now = (st.st_mtime_ns, st.st_size, st.st_ino)
            if now != seen:
                check()
                if read(CONFIG) is not None:
                    st = os.stat(CONFIG)
                    seen = (st.st_mtime_ns, st.st_size, st.st_ino)
        except OSError:
            pass
        except Exception as e:  # never let the watcher die on one bad pass
            log("skipped a pass: %s" % e)
        time.sleep(EVERY)


if __name__ == "__main__":
    main()
