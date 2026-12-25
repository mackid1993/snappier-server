'use strict';
// REMOVE WHEN FIXED: this file and the blocks marked the same way in entrypoint.sh, the Dockerfile and tests/.
//
// Some 24/7 channels send the same sound twice, and how many copies there are can change with every episode. This sends
// the player one copy, always under the same PID. Sound tracks that differ in any way (language, codec, description)
// are all kept, and so are tracks without a language. The picture, the sound and the times are not changed.
//
// It is loaded into Snappier Server's own process and works on live MPEG-TS only. entrypoint.sh checks it first
// (ONE_AUDIO_SELFTEST=1) and starts the server without it when this server version does not fit.
const PKT = 188, AUDIO = new Set([0x03, 0x04, 0x0f, 0x11, 0x81, 0x87]);
const pidAt = (b, i) => ((b[i] & 0x1f) << 8) | b[i + 1];
const setPid = (b, i, pid) => { b[i] = (b[i] & 0xe0) | (pid >> 8); b[i + 1] = pid & 255; };
const crc32 = (b) => { let c = 0xffffffff; for (const x of b) { c ^= x << 24; for (let k = 0; k < 8; k++) c = c & 0x80000000 ? (c << 1) ^ 0x04c11db7 : c << 1; } return c >>> 0; };
const hasLang = (d) => { for (let i = 0; i + 2 <= d.length; i += 2 + d[i + 1]) if (d[i] === 0x0a) return true; return false; };

class OneAudio {
  constructor() { this.rest = Buffer.alloc(0); this.pmt = -1; this.route = new Map(); this.sent = new Map(); }
  push(chunk) {
    const b = Buffer.concat([this.rest, chunk]), out = [];
    let i = 0, from = 0;
    for (; i + PKT <= b.length; i += PKT) {
      if (b[i] !== 0x47) { const j = b.indexOf(0x47, i); i = (j < 0 ? b.length : j) - PKT; continue; }   // find the packets again
      const p = b.subarray(i, i + PKT), pid = pidAt(p, 1), to = this.route.get(pid);
      if (pid === 0) this.readPat(p);
      else if (pid === this.pmt) this.editPmt(p);
      else if (to === -1) { out.push(b.subarray(from, i)); from = i + PKT; }                             // the second copy
      else if (to !== undefined && to !== pid) setPid(p, 1, to);
    }
    i = Math.min(i, b.length); out.push(b.subarray(from, i)); this.rest = Buffer.from(b.subarray(i));
    return Buffer.concat(out);
  }
  table(p, id) {                                     // where a table starts and ends, if it is whole in this packet
    if (!(p[1] & 0x40)) return null;
    let s = p[3] & 0x20 ? 5 + p[4] : 4; s += 1 + p[s];
    if (!(s + 12 < PKT) || p[s] !== id) return null;
    const e = s + 3 + (((p[s + 1] & 15) << 8) | p[s + 2]);
    return e <= PKT ? [s, e] : null;
  }
  readPat(p) {                                       // the list of programs: used only when there is exactly one
    const t = this.table(p, 0); if (!t || crc32(p.subarray(t[0], t[1]))) return;
    const pids = []; for (let i = t[0] + 8; i < t[1] - 4; i += 4) if (p[i] | p[i + 1]) pids.push(pidAt(p, i + 2));
    this.pmt = pids.length === 1 ? pids[0] : -1; if (this.pmt < 0) this.route.clear();
  }
  editPmt(p) {                                       // the list of tracks: take the second copy out of it
    const t = this.table(p, 2); if (!t) { if (p[1] & 0x40) this.route.clear(); return; }
    if (crc32(p.subarray(t[0], t[1]))) return;       // damaged: keep going by the last good one
    const [s, e] = t, head = s + 12 + (((p[s + 10] & 15) << 8) | p[s + 11]), clock = pidAt(p, s + 8), all = [];
    for (let i = head; i < e - 4; i += 5 + p[i + 4]) all.push({ pid: pidAt(p, i + 1), audio: AUDIO.has(p[i]), what: p.toString('latin1', i, i + 1) + p.toString('latin1', i + 5, i + 5 + p[i + 4]), lang: hasLang(p.subarray(i + 5, i + 5 + p[i + 4])), bytes: Buffer.from(p.subarray(i, i + 5 + p[i + 4])) });
    this.route.clear();
    const keep = all.filter((x) => {
      if (!x.audio || !x.lang) return true;          // without a language it cannot be called a copy
      const copies = all.filter((y) => y.audio && y.what === x.what);
      if (copies[0] !== x) { if (x.pid !== copies[0].pid) this.route.set(x.pid, -1); return x.pid === clock; }
      const known = this.sent.get(x.what), free = known !== this.pmt && ![...this.route.values()].includes(known) && !all.some((y) => y.pid === known && !copies.includes(y));
      if (known !== undefined && known !== x.pid && free && !copies.some((y) => y.pid === clock)) { this.route.set(x.pid, known); setPid(x.bytes, 1, known); } else this.sent.set(x.what, x.pid);
      return true;
    });
    if (this.route.get(clock) === -1) this.route.delete(clock);
    if (!this.route.size) return;
    const list = Buffer.concat([p.subarray(s, head), ...keep.map((x) => x.bytes)]), n = list.length + 1, sum = Buffer.alloc(4);
    list[1] = (list[1] & 0xf0) | (n >> 8); list[2] = n & 255; sum.writeUInt32BE(crc32(list));
    p.fill(0xff, s); list.copy(p, s); sum.copy(p, s + list.length);
  }
}
module.exports = { OneAudio };

if (process.pkg) {
  let ready = false;
  try {
    const feed = require('/snapshot/snappierServer/server/live-feed.js'), { passLive, isLiveTs } = feed;
    if (typeof passLive === 'function' && typeof isLiveTs === 'function') {
      feed.passLive = function (o) {
        if (o && o.res && isLiveTs(o.response) && !o.response.headers.get('content-length')) {
          const write = o.res.write.bind(o.res), one = new OneAudio();
          o.res.write = (b, ...rest) => write(b instanceof Uint8Array ? one.push(b) : b, ...rest);
        }
        return passLive.call(this, o);
      };
      ready = feed.passLive !== passLive;
    }
  } catch { /* another server version */ }
  if (process.env.ONE_AUDIO_SELFTEST) process.exit(ready ? 0 : 1);
  console.log(ready ? '[one-audio] on' : '[one-audio] not used with this server version');
  delete process.env.PKG_EXECPATH;
  process.argv.splice(1, 1, process.pkg.defaultEntrypoint);
  require(process.pkg.defaultEntrypoint);
}
