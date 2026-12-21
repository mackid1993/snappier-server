#!/usr/bin/env python3
# [mackid1993/snappier-server] EXPERIMENTAL RECORDING STITCHER. NOT PART OF SNAPPIER SERVER.
#
# This is a design of this container, not of Snappier Server and not of its developer, who does not
# know about it, does not support it and has nothing to do with it. It is OFF unless
# STITCH_RECORDINGS=true is set in .env. It rewrites and DELETES files in the Recordings folder.
#
# What it does: the server splits one recording into several files when a connection drops or the
# server restarts (<name>.mkv, <name>.part2.mkv, ...), and may add a "(catch-up)" copy of the whole
# window. This helper finds such sets, joins them into ONE file named <name>.mkv, checks the result,
# removes the pieces and runs Comskip on the new file.
#
# How it knows which files belong together: the file name carries the recording's own id, so the
# files of one recording are exactly those sharing everything before ".partN" / " (catch-up)".
# How it joins them: every part is a copy of the SAME provider stream, so a part that overlaps
# another one has byte-identical video packets there. The packets (size + CRC32) of every part are
# compared to find where each part sits on one common timeline; overlap is used once, never
# duplicated; and where nothing overlaps (the server was down) the parts are joined end to end,
# without the missing time. Anything that does not fit is left exactly as it is.
#
# Nothing is deleted until the joined file has been checked: its video packets must equal the plan
# packet for packet, its streams and length must fit, and the joins and both ends must decode.
import argparse
import fcntl
import json
import os
import re
import shutil
import subprocess
import sys
import time

REC_DEFAULT = "/root/SnappierServer/Recordings"
CONFIG_DEFAULT = "/root/SnappierServer/config.json"
FFMPEG = os.environ.get("STITCH_FFMPEG", "/usr/bin/ffmpeg.real")
FFPROBE = os.environ.get("STITCH_FFPROBE", "/usr/bin/ffprobe")
REMUX = os.environ.get("STITCH_REMUX", "/usr/local/bin/ffmpeg")
COMSKIP = os.environ.get("COMSKIP_PATH", "/usr/local/bin/comskip")
COMSKIP_INI = os.environ.get("COMSKIP_INI", "/usr/local/etc/comskip.ini")

SIG = 12            # consecutive video packets that must match to say "same place in the stream"
HEAD_SKIP = 6       # a file's first packets may be cut short by the connection start
TAIL_SKIP = 4       # ... and its last ones by the connection end
MIN_QUIET = int(os.environ.get("STITCH_MIN_QUIET", "900"))   # seconds since any piece was written
INTERVAL = int(os.environ.get("STITCH_INTERVAL", "1800"))    # seconds between scans in loop mode
FIRST_DELAY = int(os.environ.get("STITCH_FIRST_DELAY", "120"))
CATCHUP_N = 10 ** 6  # sort key for the "(catch-up)" copy
NICE = ["nice", "-n", "10", "ionice", "-c", "3"]
UUID_RE = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")


def log(msg):
    print("[stitch] %s %s" % (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), msg), flush=True)


BUSY = "not now: "      # a Skip that starts like this is looked at again next time


class Skip(Exception):
    """A group is left as it is; the text says why."""


# ---------------------------------------------------------------------------------------------
# Files
# ---------------------------------------------------------------------------------------------
class Member:
    def __init__(self, folder, name):
        self.name = name
        self.path = os.path.join(folder, name)
        st = os.stat(self.path)
        self.size, self.mtime = st.st_size, st.st_mtime
        stem, self.ext = name.rsplit(".", 1)
        self.n = 1
        self.catchup = False
        m = re.match(r"^(.*)\.part(\d+)$", stem)
        if m:
            stem, self.n = m.group(1), int(m.group(2))
        if stem.endswith(" (catch-up)"):
            stem, self.catchup, self.n = stem[:-len(" (catch-up)")], True, CATCHUP_N
        self.base = stem
        self.stem = name.rsplit(".", 1)[0]       # the name without .mkv/.ts: sidecars share it
        self.use = self.path                     # the .mkv that is probed and cut (a .ts is remuxed first)
        self.toks = self.dts = self.keys = self.pts = None
        self.start = 0.0                         # the file's own first timestamp: ffmpeg's -ss and -to count from it
        self.g0 = None                           # position on the common timeline, in video packets

    def label(self):
        return "catch-up" if self.catchup else ("part %d" % self.n if self.n > 1 or ".part" in self.name else "part 1")


def find_groups(folder):
    groups = {}
    for name in sorted(os.listdir(folder)):
        if name.startswith(".") or not (name.endswith(".mkv") or name.endswith(".ts")):
            continue
        if not os.path.isfile(os.path.join(folder, name)):
            continue
        try:
            m = Member(folder, name)
        except OSError:
            continue
        groups.setdefault(m.base, []).append(m)
    return {b: sorted(ms, key=lambda x: (x.n, x.ext)) for b, ms in groups.items() if len(ms) > 1}


def busy_reason(base, members, scheduled):
    m = UUID_RE.search(base)
    if m and m.group(0) in scheduled:
        return "its recording is still scheduled or running"
    newest = max(x.mtime for x in members)
    if time.time() - newest < MIN_QUIET:
        return "a piece was written %d s ago" % (time.time() - newest)
    for pid in os.listdir("/proc"):
        if pid.isdigit():
            try:
                with open("/proc/%s/cmdline" % pid, "rb") as f:
                    if base.encode() in f.read():
                        return "a process (pid %s) is working on it" % pid
            except OSError:
                pass
    return None


# ---------------------------------------------------------------------------------------------
# Probing
# ---------------------------------------------------------------------------------------------
def run(cmd, **kw):
    return subprocess.run(cmd, stdin=subprocess.DEVNULL, **kw)


def probe_packets(path):
    """Video packets of the first video stream: (token, dts, keyframe) lists. A token is the
    packet's payload CRC32 and size in one integer."""
    cmd = NICE + [FFPROBE, "-v", "error", "-select_streams", "v:0", "-show_entries",
                  "packet=pts_time,dts_time,size,flags,data_hash", "-show_data_hash", "crc32",
                  "-of", "compact=p=0", path]
    p = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, text=True, bufsize=1 << 20)
    toks, dts, keys, pts = [], [], [], []
    for line in p.stdout:
        d = dict(f.split("=", 1) for f in line.rstrip("\n").split("|") if "=" in f)
        if "size" not in d or "data_hash" not in d:
            continue
        pt, dt = d.get("pts_time", "N/A"), d.get("dts_time", "N/A")
        try:
            pts.append(float(pt) if pt != "N/A" else (float(dt) if dt != "N/A" else pts[-1]))
            dts.append(float(dt) if dt != "N/A" else pts[-1])
        except (ValueError, IndexError):
            pts.append(pts[-1] if pts else 0.0)
            dts.append(dts[-1] if dts else 0.0)
        toks.append((int(d["data_hash"].split(":")[1], 16) << 32) | int(d["size"]))
        keys.append("K" in d.get("flags", ""))
    p.stdout.close()
    if p.wait() != 0:
        raise Skip("ffprobe could not read the packets of " + os.path.basename(path))
    return toks, dts, keys, pts


def probe_info(path):
    r = run(NICE + [FFPROBE, "-v", "error", "-show_entries",
                    "stream=index,codec_type,codec_name,width,height,pix_fmt,sample_rate,channels:format=duration,start_time",
                    "-of", "json", path], capture_output=True, text=True)
    if r.returncode != 0:
        raise Skip("ffprobe could not read " + os.path.basename(path))
    j = json.loads(r.stdout)
    v = next((s for s in j["streams"] if s["codec_type"] == "video"), None)
    a = next((s for s in j["streams"] if s["codec_type"] == "audio"), None)
    sig = (v and (v["codec_name"], v.get("width"), v.get("height"), v.get("pix_fmt")),
           a and (a["codec_name"], a.get("sample_rate"), a.get("channels")))
    f = j.get("format", {})
    return sig, float(f.get("duration") or 0), float(f.get("start_time") or 0)


# ---------------------------------------------------------------------------------------------
# Placing the parts on one timeline
# ---------------------------------------------------------------------------------------------
def index_of(m):
    idx = {}
    t = m.toks
    for i in range(len(t) - SIG + 1):
        idx.setdefault(hash(tuple(t[i:i + SIG])), []).append(i)
    return idx


def relate(x, y, xidx):
    """Where y starts relative to x, in video packets (negative: y starts earlier), or None.
    The overlap must agree packet for packet until one of the two ends."""
    for s in range(HEAD_SKIP + 1):
        if s + SIG > len(y.toks):
            break
        for o in xidx.get(hash(tuple(y.toks[s:s + SIG])), []):
            n = 0
            while o + n < len(x.toks) and s + n < len(y.toks) and x.toks[o + n] == y.toks[s + n]:
                n += 1
            if n >= SIG and (o + n >= len(x.toks) - TAIL_SKIP or s + n >= len(y.toks) - TAIL_SKIP):
                return o - s
    return None


def components(members):
    """Groups of parts that overlap each other, each with every part's position (g0)."""
    todo = list(members)
    comps = []
    idx = {}
    while todo:
        seed = todo.pop(0)
        seed.g0 = 0
        comp = [seed]
        grew = True
        while grew:
            grew = False
            for m in list(todo):
                for p in comp:
                    if id(p) not in idx:
                        idx[id(p)] = index_of(p)
                    off = relate(p, m, idx[id(p)])
                    if off is None:
                        if id(m) not in idx:
                            idx[id(m)] = index_of(m)
                        back = relate(m, p, idx[id(m)])
                        off = None if back is None else -back
                    if off is not None:
                        m.g0 = p.g0 + off
                        comp.append(m)
                        todo.remove(m)
                        grew = True
                        break
        comps.append(comp)
    return comps


def first_key(m, lo):
    for i in range(max(lo, 0), len(m.keys)):
        if m.keys[i]:
            return i
    return None


class Piece:
    def __init__(self, m, a, b):
        self.m, self.a, self.b = m, a, b          # local packet range [a, b); b None = to the end
        self.tight = False                        # cut inside an overlap, so the stream carries on without a break

    def toks(self):
        return self.m.toks[self.a:self.b]


def plan_component(comp):
    """The fewest pieces that cover the whole component; every cut at a keyframe inside an overlap."""
    cur = min(comp, key=lambda m: (m.g0, -len(m.toks)))
    a = first_key(cur, 0)
    if a is None:
        raise Skip("%s has no keyframe" % cur.name)
    pieces = [Piece(cur, a, None)]
    start_g = cur.g0 + a
    while True:
        end_g = cur.g0 + len(cur.toks)
        cands = sorted((m for m in comp if m is not cur and m.g0 + len(m.toks) > end_g and m.g0 < end_g - TAIL_SKIP),
                       key=lambda m: -(m.g0 + len(m.toks)))
        nxt = None
        for m in cands:
            k = first_key(m, max(HEAD_SKIP, start_g + 1 - m.g0))
            if k is not None and m.g0 + k < end_g - TAIL_SKIP:
                nxt, kk, lost = m, k, 0
                tight = True
                break
        if nxt is None and cands:
            # The overlap is too short to hold a keyframe: continue at the first keyframe after it.
            # Only what lies between the end of one file and that keyframe is missing.
            for m in cands:
                k = first_key(m, max(HEAD_SKIP, end_g - TAIL_SKIP - m.g0))
                if k is not None:
                    nxt, kk, lost = m, k, max(0, m.g0 + k - end_g)
                    tight = False
                    break
            if nxt is None:
                raise Skip("%s runs on past %s but has no keyframe to continue from" % (cands[0].name, cur.name))
            log("  short overlap between %s and %s: continuing at the next keyframe (%d video frame(s) missing)" % (
                cur.label(), nxt.label(), lost))
        if nxt is None:
            return pieces
        pieces[-1].b = nxt.g0 + kk - cur.g0 if nxt.g0 + kk < end_g else None
        pieces.append(Piece(nxt, kk, None))
        pieces[-1].tight = tight
        cur, start_g = nxt, nxt.g0 + kk


def order_components(comps):
    """Parts that do not overlap anything are joined end to end in part-number order, but only when
    that order is certain: every part of the later piece has a higher number than every part of the earlier."""
    comps = sorted(comps, key=lambda c: min(m.n for m in c))
    chain, left = [comps[0]], []
    for c in comps[1:]:
        if min(m.n for m in c) > max(m.n for m in chain[-1]):
            chain.append(c)
        else:
            left.append(c)
    return chain, left


# ---------------------------------------------------------------------------------------------
# Building and checking
# ---------------------------------------------------------------------------------------------
def build(pieces, out, has_audio):
    """Each piece is cut out of its file by ffmpeg (stream copy, at the keyframe packet's own timestamp
    and the next piece's), then the cut pieces are joined end to end."""
    maps = ["-map", "0:v:0"] + (["-map", "0:a:0"] if has_audio else [])
    cut = []
    try:
        for i, p in enumerate(pieces):
            tmp = "%s.piece%d.mkv" % (out, i)
            cut.append(tmp)
            cmd = NICE + [FFMPEG, "-nostdin", "-v", "error", "-y", "-i", p.m.use]
            if p.a > 0:           # drops the packets before the keyframe; none of them has its timestamp
                cmd += ["-ss", "%.6f" % (p.m.dts[p.a] - p.m.start - 0.0005)]
            if p.b is not None:
                cmd += ["-to", "%.6f" % (p.m.dts[p.b] - p.m.start)]
            r = run(cmd + maps + ["-c", "copy", tmp], capture_output=True, text=True)
            if r.returncode != 0:
                raise Skip("ffmpeg could not cut a piece: " + r.stderr.strip()[-300:])
        lst = out + ".list"
        with open(lst, "w") as f:
            f.write("ffconcat version 1.0\n")
            for tmp in cut:
                f.write("file '%s'\n" % tmp.replace("'", "'\\''"))
        r = run(NICE + [FFMPEG, "-nostdin", "-v", "error", "-y", "-f", "concat", "-safe", "0", "-i", lst] + maps +
                ["-c", "copy", "-f", "matroska", out], capture_output=True, text=True)
        if r.returncode != 0:
            raise Skip("ffmpeg could not join the pieces: " + r.stderr.strip()[-300:])
    finally:
        for f in cut + [out + ".list"]:
            if os.path.exists(f):
                os.unlink(f)


def same_packets(got, gkeys, expect, ekeys):
    """True if every video packet equals the plan. The joining step may add the stream's parameter sets
    (under 256 bytes) to a keyframe, so a keyframe may be that much larger; nothing else may differ."""
    if len(got) != len(expect):
        return False, min(len(got), len(expect))
    for i, (x, y) in enumerate(zip(got, expect)):
        if x != y:
            grow = (x & 0xFFFFFFFF) - (y & 0xFFFFFFFF)
            if not (gkeys[i] and ekeys[i] and 0 < grow < 256):
                return False, i
    return True, 0


def verify(out, expect, ekeys, sig, joins):
    """Raises Skip unless the joined file is exactly the plan. joins: seconds from the start where the pieces meet."""
    toks, dts, keys, _ = probe_packets(out)
    ok, n = same_packets(toks, keys, expect, ekeys)
    if not ok:
        raise Skip("the joined file differs from the plan at video packet %d (%d packets, plan %d)" % (n, len(toks), len(expect)))
    got, dur, _ = probe_info(out)
    if got != sig:
        raise Skip("the joined file's streams differ from the parts'")
    span = dts[-1] - dts[0]
    if abs(dur - span) > 3 + 0.02 * span:
        raise Skip("the joined file's length (%.1f s) does not match its video (%.1f s)" % (dur, span))
    if sig[1] is not None:
        at = audio_times(out)
        if not at or abs(at[0] - dts[0]) > 2 or abs(at[-1] - dts[-1]) > 2:
            raise Skip("the audio of the joined file does not span its video")
        for j, tight in joins:        # inside an overlap the audio may be one frame short or long, never more
            if not tight:
                continue
            w = [x for x in at if abs(x - (dts[0] + j)) < 1.5]
            if any(w[i] - w[i - 1] < 0 or w[i] - w[i - 1] > 0.1 for i in range(1, len(w))):
                raise Skip("the audio has a hole or a repeat at the join near %.1f s" % j)
    spots = [dts[0], max(dts[0], dts[-1] - 12)] + [max(dts[0], dts[0] + j - 4) for j, _ in joins]
    for t in spots:
        r = run(NICE + [FFMPEG, "-nostdin", "-v", "error", "-ss", "%.3f" % t, "-t", "10", "-i", out, "-f", "null", "-"],
                capture_output=True, text=True)
        if r.returncode != 0:
            raise Skip("the joined file does not decode near %.0f s: %s" % (t, r.stderr.strip()[-200:]))
    return len(toks), dur


# ---------------------------------------------------------------------------------------------
# One recording
# ---------------------------------------------------------------------------------------------
def sidecars(folder, stem, with_meta):
    out = [os.path.join(folder, stem + e) for e in (".edl", ".txt", ".log", ".logo.txt") if os.path.exists(os.path.join(folder, stem + e))]
    meta = os.path.join(folder, "metaData")
    if with_meta and os.path.isdir(meta):
        out += [os.path.join(meta, f) for f in os.listdir(meta) if f.startswith(stem + ".") and f.endswith(".meta.json")]
    return out


def inherit_meta(folder, base, others):
    """A recording whose own name has lost its metadata (the first piece is gone) takes the earliest piece's."""
    meta = os.path.join(folder, "metaData")
    if not os.path.isdir(meta) or any(f.startswith(base + ".") and f.endswith(".meta.json") for f in os.listdir(meta)):
        return
    for m in sorted(others, key=lambda m: m.n):
        for f in os.listdir(meta):
            if f.startswith(m.stem + ".") and f.endswith(".meta.json"):
                shutil.copy2(os.path.join(meta, f), os.path.join(meta, base + f[len(m.stem):]))
                return


def audio_times(path):
    r = run(NICE + [FFPROBE, "-v", "error", "-select_streams", "a:0", "-show_entries", "packet=dts_time",
                    "-of", "csv=p=0", path], capture_output=True, text=True)
    return [float(x) for x in r.stdout.split() if re.match(r"^-?[0-9.]+$", x)]


def stitch_group(folder, work, base, members, dry, scheduled, comskip_on):
    why = busy_reason(base, members, scheduled)
    if why:
        raise Skip(BUSY + why)
    # Every piece is looked at as a .mkv, the way the server converts them.
    if shutil.disk_usage(work).free < sum(m.size for m in members if m.ext == "ts") * 1.1 + (1 << 30):
        raise Skip("not enough free space to convert the .ts files")
    sigs, lens, usable = {}, {}, []
    for m in members:
        try:
            if m.ext == "ts" and m.stem + ".mkv" in {x.name for x in members}:
                raise Skip("the same piece exists as .mkv, which is used instead")
            if m.ext == "ts":
                tmp = os.path.join(work, "%s.%d.mkv" % (m.stem[-40:].replace("/", "_"), os.getpid()))
                r = run(NICE + [REMUX, "-y", "-i", m.path, "-c", "copy", tmp], capture_output=True, text=True)
                if r.returncode != 0 or not os.path.exists(tmp):
                    raise Skip("it cannot be converted to .mkv")
                m.use = tmp
            m.toks, m.dts, m.keys, m.pts = probe_packets(m.use)
            sig, dur, m.start = probe_info(m.use)
        except Skip as e:
            log("  left alone: %s (%s)" % (m.name, e))
            continue
        sigs.setdefault(sig, []).append(m)
        lens[m.name] = dur
        usable.append(m)
    if not sigs:
        raise Skip("no readable files")
    sig = max(sigs, key=lambda s: sum(len(m.toks) for m in sigs[s]))
    ok = [m for m in sigs[sig] if len(m.toks) > SIG + HEAD_SKIP + TAIL_SKIP]
    for m in usable:
        if m not in ok:
            log("  left alone: %s (%s)" % (m.name, "its streams differ from the others" if m not in sigs[sig] else "too short to compare"))
    if len(ok) < 2:
        raise Skip("fewer than two usable files")
    comps = components(ok)
    chain, left = order_components(comps)
    for c in left:
        log("  left alone (they cannot be put in order): " + ", ".join(m.name for m in c))
    pieces, joins, t_acc, gaps = [], [], 0.0, 0
    for ci, c in enumerate(chain):
        if ci:
            gaps += 1
            log("  no overlap between %s and %s: joined end to end (the missing time stays missing)" % (
                chain[ci - 1][-1].label(), c[0].label()))
        for p in plan_component(c):
            if pieces:
                joins.append((t_acc, p.tight))      # tight: the two sides are the same stream, so audio must carry on
            pieces.append(p)
            t_acc += p.m.dts[(p.b if p.b is not None else len(p.m.dts)) - 1] - p.m.dts[p.a]
    used = [m for c in chain for m in c]
    log("  %d files: %s" % (len(members), ", ".join("%s %.0f s" % (m.label(), lens[m.name]) for m in usable)))
    log("  plan: %d piece(s) from %s; %d join(s) inside overlaps, %d without overlap" % (
        len(pieces), ", ".join(sorted({p.m.label() for p in pieces}, key=str)), len(pieces) - 1 - gaps, gaps))
    final = os.path.join(folder, base + ".mkv")
    # One file that already holds everything is kept as it is (no rewrite, no trimming).
    whole = pieces[0].m if len(pieces) == 1 else None
    if dry:
        log("  dry run: would %s %s and remove %d other file(s)" % (
            "keep" if whole else "write", os.path.basename(final), len([m for m in used if m.path != final])))
        return
    if whole:
        out, expect, ekeys = whole.use, whole.toks, whole.keys
        joins = []
    else:
        need = sum(p.m.size for p in pieces) * 2.2 + (1 << 30)    # the cut pieces and the joined file exist together
        if min(shutil.disk_usage(folder).free, shutil.disk_usage(work).free) < need:
            raise Skip("not enough free space to write the joined file")
        out = os.path.join(work, "joined.%d.mkv" % os.getpid())
        build(pieces, out, sig[1] is not None)
        expect = [t for p in pieces for t in p.toks()]
        ekeys = [k for p in pieces for k in p.m.keys[p.a:p.b]]
    n, dur = verify(out, expect, ekeys, sig, joins)
    log("  checked: %d video packets equal the plan, %.0f s long, same streams, audio spans the video, joins and both ends decode" % (n, dur))
    # Commit. The joined file takes the recording's own name, and only then are the others removed.
    changed = not (whole and whole.path == final)
    others = [m for m in used if m.path != final]
    inherit_meta(folder, base, others)
    if changed:
        for s_ in sidecars(folder, base, False):       # the old commercial marks no longer fit
            os.unlink(s_)
    os.replace(out, final)
    for m in others:
        if os.path.exists(m.path):
            os.unlink(m.path)
        for s_ in sidecars(folder, m.stem, m.stem != base):    # the recording's own metadata stays
            os.unlink(s_)
    for m in members:
        if m.use != m.path and os.path.exists(m.use):
            os.unlink(m.use)
    log("  joined into %s; %d other file(s) and their commercial marks removed" % (os.path.basename(final), len(others)))
    if not changed:
        return
    if not comskip_on:
        log("  Comskip not run: commercial detection is off in the dashboard")
    elif os.access(COMSKIP, os.X_OK):
        t0 = time.time()
        r = run(NICE + [COMSKIP, "--ini=" + COMSKIP_INI, final], capture_output=True)
        log("  Comskip on the joined file: %s (%d s)" % (
            {0: "commercials marked", 1: "no commercials found"}.get(r.returncode, "failed, exit %d" % r.returncode), time.time() - t0))


# ---------------------------------------------------------------------------------------------
# A scan
# ---------------------------------------------------------------------------------------------
LOOKED = {}     # recording -> its files when it was last looked at and left as it is


def scan(folder, config, dry, work=None, only=""):
    folder = os.path.abspath(folder)
    work = os.path.abspath(work or os.path.join(folder, ".stitch"))
    os.makedirs(work, exist_ok=True)
    lock = open(os.path.join(work, ".lock"), "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        log("another scan is running; nothing to do")
        return
    for f in os.listdir(work):                      # leftovers of a scan that was cut short
        if not f.startswith("."):
            os.unlink(os.path.join(work, f))
    try:
        if os.path.exists(os.path.join(folder, "schedules.json")):
            with open(os.path.join(folder, "schedules.json")) as f:
                sched = json.load(f)
            scheduled = {e.get("key") for e in sched} if isinstance(sched, list) else set(sched)
        else:
            scheduled = set()           # the server writes the file when it first schedules something
    except (OSError, ValueError):
        log("cannot read schedules.json; a recording that is still running could not be told from a finished one, so this scan does nothing")
        return
    try:
        with open(config) as f:
            comskip_on = bool(json.load(f).get("enable_comskip"))
    except (OSError, ValueError):
        comskip_on = False
    groups = {b: ms for b, ms in find_groups(folder).items() if only in b}
    log("scan: %d recording file(s) in %s, %d recording(s) split into several files" % (
        sum(1 for f in os.listdir(folder) if f.endswith((".mkv", ".ts")) and not f.startswith(".")), folder, len(groups)))
    done = skipped = 0
    for base, members in groups.items():
        log("recording: %s" % base)
        looked = tuple((m.name, m.size, m.mtime) for m in members)
        if LOOKED.get(base) == looked and not dry:
            skipped += 1
            log("  left as it is: looked at before and nothing has changed since")
            continue
        try:
            stitch_group(folder, work, base, members, dry, scheduled, comskip_on)
            done += 1
        except Skip as e:
            skipped += 1
            log("  left as it is: %s" % str(e).replace(BUSY, "", 1))
            if not str(e).startswith(BUSY):
                LOOKED[base] = looked
        except Exception as e:           # a bug here must never take anything with it
            skipped += 1
            log("  left as it is: unexpected error: %r" % (e,))
        for f in os.listdir(work):
            if not f.startswith("."):
                try:
                    os.unlink(os.path.join(work, f))
                except OSError:
                    pass
    log("scan finished: %d recording(s) joined%s, %d left as they were" % (done, " (dry run: nothing changed)" if dry else "", skipped))


def main():
    ap = argparse.ArgumentParser(description="Experimental recording stitcher (not part of Snappier Server)")
    ap.add_argument("--dir", default=REC_DEFAULT)
    ap.add_argument("--config", default=CONFIG_DEFAULT)
    ap.add_argument("--work", default=None, help="folder for temporary files (default: .stitch inside the recordings folder)")
    ap.add_argument("--only", default="", help="only recordings whose name contains this text (for testing)")
    ap.add_argument("--once", action="store_true", help="scan once and exit")
    ap.add_argument("--dry-run", action="store_true", help="show what would be joined; change nothing")
    a = ap.parse_args()
    log("recording stitcher started (experimental, not part of Snappier Server; recordings in %s)" % a.dir)
    if not a.once and not a.dry_run:
        time.sleep(FIRST_DELAY)
    while True:
        try:
            scan(a.dir, a.config, a.dry_run, a.work, a.only)
        except Exception as e:
            log("scan failed: %r" % (e,))
        if a.once or a.dry_run:
            return
        time.sleep(INTERVAL)


if __name__ == "__main__":
    main()
