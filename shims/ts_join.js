'use strict';
// REMOVE WHEN FIXED (see live_join.js).
//
// Keeps one MPEG-TS stream continuous for the player: one clock and no repeated video.
//   - A new file on the same stream (the clock restarts near zero) carries on on the old clock. Sound and picture
//     get the SAME offset, so they stay together.
//   - Video sent again (a new connection starts some seconds back) is left out, up to the last frame already sent.
//   - Continuity counters run on, so a join does not look like lost packets.
// push(buffer) takes any bytes and returns the bytes for the player; reconnected() says the next bytes come from
// a new connection.
const PKT = 188, HZ = 90000, WRAP = 2 ** 33, HALF = 2 ** 32;
const BACK = 2 * HZ;        // a clock that goes back by more than this is a restart or a repeat
const AHEAD = 10 * HZ;      // ...and one that jumps ahead by more than this
const REPEAT = 120 * HZ;    // how far back a repeat can start
const START = 10 * HZ;      // a file's clock starts below this
const HOLD = 3000;          // packets kept at most while the start of a new file is read
const diff = (a, b) => { let d = (a - b) % WRAP; if (d >= HALF) d -= WRAP; else if (d < -HALF) d += WRAP; return d; };
const mod = (v) => ((v % WRAP) + WRAP) % WRAP;
const getTs = (b, i) => ((b[i] >> 1) & 7) * 2 ** 30 + (b[i + 1] << 22) + ((b[i + 2] >> 1) << 15) + (b[i + 3] << 7) + (b[i + 4] >> 1);
const putTs = (b, i, v) => {
  b[i] = (b[i] & 0xf1) | (Math.floor(v / 2 ** 30) & 7) << 1;
  b[i + 1] = Math.floor(v / 2 ** 22) & 255; b[i + 2] = ((Math.floor(v / 2 ** 15) & 127) << 1) | 1;
  b[i + 3] = Math.floor(v / 2 ** 7) & 255; b[i + 4] = ((v & 127) << 1) | 1;
};
const isVideo = (id) => id >= 0xe0 && id <= 0xef;
const isMedia = (id) => isVideo(id) || (id >= 0xc0 && id <= 0xdf) || id === 0xbd;

class TsJoin {
  constructor(log = () => {}) {
    this.log = log; this.rest = Buffer.alloc(0);
    this.off = 0;            // added to every time stamp
    this.pid = new Map();    // pid -> {last (raw), step, cc, open}
    this.old = null;         // the file before this one: pid -> last raw stamp
    this.since = 0;          // video time sent of this file
    this.skip = null;        // 'repeat': leave out what was sent; 'oldfile': still in the file before this one
    this.held = null;        // packets of a new file whose first stamps are being read
    this.fresh = false; this.dropped = 0; this.joins = 0; this.repeats = 0;
  }
  reconnected() { this.rest = Buffer.alloc(0); this.fresh = true; for (const p of this.pid.values()) p.open = false; }
  parse(b) {
    const pid = ((b[1] & 0x1f) << 8) | b[2], afc = (b[3] >> 4) & 3;
    let p = 4, pcr = -1;
    if (afc & 2) { if (b[4] >= 7 && (b[5] & 0x10)) pcr = 6; p = 5 + b[4]; }
    const r = { pid, pcr, pts: -1, dts: -1, id: 0, pusi: (b[1] & 0x40) !== 0, pay: (afc & 1) !== 0 && p < PKT };
    if (r.pusi && r.pay && p + 9 <= PKT && b[p] === 0 && b[p + 1] === 0 && b[p + 2] === 1 && isMedia(b[p + 3])) {
      r.id = b[p + 3]; const f = b[p + 7] >> 6;
      if (f & 2 && p + 14 <= PKT) { r.pts = p + 9; if (f === 3 && p + 19 <= PKT) r.dts = p + 14; }
    }
    r.t = r.pts < 0 ? null : getTs(b, r.dts >= 0 ? r.dts : r.pts);
    return r;
  }
  push(chunk) {
    const b = this.rest.length ? Buffer.concat([this.rest, chunk]) : Buffer.from(chunk);
    let i = 0; const out = [];
    while (i + PKT <= b.length) {
      if (b[i] !== 0x47 || (i + PKT < b.length && b[i + PKT] !== 0x47)) {   // find the packets again
        let j = i + 1; while (j < b.length && !(b[j] === 0x47 && (j + PKT >= b.length || b[j + PKT] === 0x47))) j++;
        i = j; continue;
      }
      this.packet(b.subarray(i, i + PKT), out); i += PKT;
    }
    this.rest = Buffer.from(b.subarray(i));
    return out.length ? Buffer.concat(out) : Buffer.alloc(0);
  }
  packet(b, out) {
    const r = this.parse(b);
    if (this.held) { this.held.push([Buffer.from(b), r]); this.tryJoin(out); return; }
    if (r.t !== null) {
      const s = this.pid.get(r.pid);
      if (s && s.last !== undefined) {
        const d = diff(r.t, s.last), jump = d < -BACK || d > AHEAD || (this.fresh && d <= 0);
        if (this.skip === 'oldfile') {
          if (r.t < START && diff(r.t, this.oldLast(r.pid)) < -BACK) this.skip = 'repeat'; else { this.dropped++; return; }
        }
        const restart = r.t < START && s.last > START + REPEAT;   // surely a new file, also while a repeat is left out
        if (jump && (restart || this.skip !== 'repeat')) {
          const o = this.oldLast(r.pid);
          if (d <= 0 && d > -REPEAT && !restart) { this.skip = 'repeat'; this.repeats++; this.log(`the provider sent the last ${(-d / HZ).toFixed(1)} s again; left out`); }
          else if (this.fresh && o !== null && this.since < REPEAT && diff(r.t, o) <= 0 && diff(r.t, o) > -REPEAT) { this.skip = 'oldfile'; this.repeats++; this.log('the provider went back into the file before this one; left out'); this.dropped++; this.fresh = false; return; }
          else { this.fresh = false; this.skip = null; this.held = [[Buffer.from(b), r]]; this.tryJoin(out); return; }
        }
        this.fresh = false;
      }
    }
    if (this.skip) { if (!this.past(r)) { this.dropped++; return; } }
    this.send(b, r, out);
  }
  oldLast(pid) { return this.old && this.old.has(pid) ? this.old.get(pid) : null; }
  // While a repeat is left out: true for the packets of a stream once it is past the last stamp sent.
  past(r) {
    const s = this.pid.get(r.pid);
    if (!s || s.last === undefined) return false;               // tables: they come again soon enough
    if (r.t !== null) s.open = diff(r.t, s.last) > 0;
    if (s.open && [...this.pid.values()].every((x) => x.last === undefined || x.open)) this.skip = null;
    return s.open;
  }
  tryJoin(out) {
    const first = new Map();
    for (const [, r] of this.held) if (r.t !== null && !first.has(r.pid)) first.set(r.pid, r.t);
    const known = [...this.pid].filter(([, s]) => s.last !== undefined);
    if (!(known.every(([p]) => first.has(p)) || this.held.length >= HOLD)) return;
    let off = null;                                             // one offset for all: the one that lets nothing overlap
    for (const [p, s] of known) if (first.has(p)) { const o = s.last + this.off + s.step - first.get(p); if (off === null || diff(mod(o), mod(off)) > 0) off = o; }
    const h = this.held; this.held = null;
    if (off !== null) {
      this.old = new Map(known.map(([p, s]) => [p, s.last]));
      this.log(`a new file starts on the stream (its clock went from ${(Math.max(...known.map(([, s]) => s.last)) / HZ).toFixed(1)} s to ${(Math.min(...first.values()) / HZ).toFixed(1)} s); carried on`);
      this.off = mod(off); this.joins++; this.since = 0;
      for (const [, s] of known) s.last = undefined;
    }
    for (const [b, r] of h) this.send(b, r, out);
  }
  send(b, r, out) {
    let s = this.pid.get(r.pid);
    if (!s) { s = { last: undefined, step: 3003, cc: -1, open: true }; this.pid.set(r.pid, s); }
    if (r.t !== null) {
      if (s.last !== undefined) { const d = diff(r.t, s.last); if (d > 0 && d < HZ) { s.step = d; if (isVideo(r.id)) this.since += d; } }
      s.last = r.t; s.open = true;
      if (this.off) { putTs(b, r.pts, mod(getTs(b, r.pts) + this.off)); if (r.dts >= 0) putTs(b, r.dts, mod(getTs(b, r.dts) + this.off)); }
    }
    if (r.pcr >= 0 && this.off) {
      const i = r.pcr, v = mod(b[i] * 2 ** 25 + (b[i + 1] << 17) + (b[i + 2] << 9) + (b[i + 3] << 1) + (b[i + 4] >> 7) + this.off);
      b[i] = Math.floor(v / 2 ** 25); b[i + 1] = Math.floor(v / 2 ** 17) & 255; b[i + 2] = Math.floor(v / 2 ** 9) & 255; b[i + 3] = Math.floor(v / 2) & 255;
      b[i + 4] = (b[i + 4] & 0x7f) | (v % 2) << 7;
    }
    if (r.pid !== 0x1fff) { if (r.pay) s.cc = s.cc < 0 ? b[3] & 15 : (s.cc + 1) & 15; if (s.cc >= 0) b[3] = (b[3] & 0xf0) | s.cc; }
    out.push(b);
  }
}
module.exports = { TsJoin };
