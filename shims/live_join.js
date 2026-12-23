// REMOVE WHEN FIXED: this file, ts_join.js, and the blocks marked the same way in entrypoint.sh, the Dockerfile
// and tests/entrypoint.test.sh.
//
// Keeps live TV continuous for the player. IPTV providers differ: some send live TV with long pauses, start a new
// connection some seconds in the past, or restart the clock at every episode of a 24/7 channel. With this:
//   1. A live channel may pause for 25 seconds before a new provider connection is opened.
//   2. The player stays connected over a new provider connection.
//   3. ts_join.js keeps one clock running and leaves out video that was already sent.
//
// It runs inside the server's own process and changes these things in memory only; no file of the server is
// changed. entrypoint.sh runs it with LIVE_JOIN_SELFTEST=1 first, and starts the server without it when this server
// version does not have the parts it expects. Recordings, catch-up, movies and series do not pass through it.
'use strict';
const WAIT_MS = 25000;
let ready = false;
try {
  const { TsJoin } = require('/opt/shims/ts_join.js');
  const feed = require('/snapshot/snappierServer/server/live-feed.js'), { passLive, isLiveTs, timing } = feed;
  if (typeof passLive === 'function' && passLive.length === 1 && typeof isLiveTs === 'function' && timing && timing.silenceMs > 0) {
    timing.silenceMs = Math.max(timing.silenceMs, WAIT_MS);
    feed.passLive = function (o) {
      try {
        if (!o || !o.res || !isLiveTs(o.response)) return passLive.call(this, o);
        const { res, reopen, label } = o, write = res.write.bind(res);
        const join = new TsJoin((m) => console.log(`[live-join] ${label || 'a live channel'}: ${m}`));
        let plain = false;
        res.write = (b, ...rest) => {
          if (plain || !Buffer.isBuffer(b)) return write(b, ...rest);
          let out;
          try { out = join.push(b); } catch (e) { plain = true; console.log(`[live-join] switched off for this channel: ${e.message}`); return write(b, ...rest); }
          return out.length ? write(out, ...rest) : !res.writableNeedDrain;
        };
        const p = { ...o };
        if (typeof reopen === 'function') {
          p.canContinue = !o.response.headers.get('content-length');
          p.reopen = async (...a) => { const r = await reopen(...a); if (r) join.reconnected(); return r; };
        }
        return passLive.call(this, p);
      } catch (e) { console.log(`[live-join] not used: ${e.message}`); return passLive.call(this, o); }
    };
    ready = feed.passLive !== passLive && timing.silenceMs >= WAIT_MS;
  }
} catch { /* another server version: ready stays false */ }
if (process.env.LIVE_JOIN_SELFTEST) process.exit(ready ? 0 : 1);
console.log(ready ? '[live-join] on' : '[live-join] not used with this server version');
delete process.env.PKG_EXECPATH;
process.argv.splice(1, 1, process.pkg.defaultEntrypoint);
require(process.pkg.defaultEntrypoint);
