#!/usr/bin/env python3
"""[mackid1993/snappier-server] Lets a recording that was running when the container stopped carry on
after the restart, in the same file.

The entrypoint writes a marker file before it launches the server and removes it as soon as the server
answers. This script runs before the server, and only when that marker is still there, which means the
previous start did not finish. Each recording whose show is on right now has its start moved to a few
seconds from now, keeping its id, so the server begins it as an ordinary recording. ffmpeg-wrapper.sh
finds what was recorded before the stop by that id and carries on at its end, so there is one recording.

When a start finishes normally the marker is cleared and none of this runs.
"""
import json
import os
import shutil
import sys
import time
from datetime import datetime, timedelta, timezone

SCHEDULES = os.environ.get("SCHEDULES", "/root/SnappierServer/Recordings/schedules.json")
DELAY = int(os.environ.get("RESUME_GUARD_DELAY", "25"))      # seconds from now for the new start
MIN_LEFT = int(os.environ.get("RESUME_GUARD_MIN_LEFT", "90"))  # leave a show this close to its end alone

FORMATS = ("%Y-%m-%d %H:%M:%S %z", "%Y-%m-%dT%H:%M:%S.%f%z", "%Y-%m-%dT%H:%M:%S%z", "%Y-%m-%dT%H:%M:%S")


def log(msg):
    print("[resume-guard] %s %s" % (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), msg), flush=True)


def parse(value):
    """Returns (aware datetime, format it was written in) or (None, None)."""
    if not isinstance(value, str):
        return None, None
    text = value.strip()
    for fmt in FORMATS:
        try:
            dt = datetime.strptime(text.replace("Z", "+0000") if "%z" in fmt else text, fmt)
        except ValueError:
            continue
        if dt.tzinfo is None:
            dt = dt.astimezone()          # a time with no zone is the server's own clock
        return dt, (fmt, text.endswith("Z"))
    return None, None


def render(dt, how):
    fmt, zulu = how
    if "%z" not in fmt:
        return dt.astimezone().replace(tzinfo=None).strftime(fmt)
    if zulu:
        return dt.astimezone(timezone.utc).strftime(fmt.replace("%z", "")) [:23] + "Z" if "%f" in fmt else dt.astimezone(timezone.utc).strftime(fmt.replace("%z", "")) + "Z"
    return dt.astimezone(timezone.utc).strftime(fmt)


def main():
    if not os.path.exists(SCHEDULES):
        return 0
    try:
        with open(SCHEDULES, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError) as e:
        log("the schedule cannot be read (%s); nothing changed" % e)
        return 0
    if not isinstance(data, dict):
        return 0
    now = datetime.now(timezone.utc)
    moved = []
    for key, entry in data.items():
        if not isinstance(entry, dict):
            continue
        start, how = parse(entry.get("start_time"))
        end, _ = parse(entry.get("end_time"))
        if not start or not end or not (start <= now < end):
            continue
        if (end - now).total_seconds() < MIN_LEFT:
            continue
        entry["start_time"] = render(now + timedelta(seconds=DELAY), how)
        moved.append((key, entry.get("programme_name", "")))
    if not moved:
        log("the last start did not finish, and no recording was under way; nothing changed")
        return 0
    # The copy goes beside the logs: Snappier lists every file in the Recordings folder as a recording.
    keep = os.path.join(os.path.dirname(os.path.dirname(SCHEDULES)), "logs")
    try:
        os.makedirs(keep, exist_ok=True)
        shutil.copy2(SCHEDULES, os.path.join(keep, "schedules.before-resume-guard.json"))
    except OSError:
        pass
    tmp = SCHEDULES + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
        f.flush()
        os.fsync(f.fileno())
    shutil.copymode(SCHEDULES, tmp)
    os.replace(tmp, SCHEDULES)
    for key, name in moved:
        log("the last start did not finish; \"%s\" (%s) will start again in %ds and carry on in its file" % (name, key[:8], DELAY))
    return 0


if __name__ == "__main__":
    sys.exit(main())
