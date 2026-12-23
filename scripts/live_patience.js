// TEMPORARY helper: sets how long a live TV channel may pause before the server opens a new provider connection.
//
// IPTV providers differ. Some send live TV in a steady stream, others in lumps with normal pauses of 10 to 20
// seconds. 25 seconds covers as many of them as possible, as SNAPPIER_RECORDING_SILENCE_SECONDS does for
// recordings. SNAPPIER_LIVE_SILENCE_SECONDS changes it (11 to 60).
//
// It runs inside the server's own process, sets that one value in memory and starts the server as usual; no
// file of the server is changed. entrypoint.sh runs it with LIVE_PATIENCE_SELFTEST=1 first, and starts the
// server without it when this server version does not have the value it expects.
'use strict';
const EXPECTED_MS = 10000;
const wanted = Number(process.env.SNAPPIER_LIVE_SILENCE_SECONDS || 25);
const seconds = wanted >= 11 && wanted <= 60 ? wanted : 25;
let applied = false;
try {
  const { timing } = require('/snapshot/snappierServer/server/live-feed.js');
  if (timing && timing.silenceMs === EXPECTED_MS) {
    timing.silenceMs = seconds * 1000;
    applied = timing.silenceMs === seconds * 1000;
  }
} catch { /* another server version: applied stays false */ }
if (process.env.LIVE_PATIENCE_SELFTEST) process.exit(applied ? 0 : 1);
console.log(applied ? `[live-patience] live TV may pause for ${seconds} s` : '[live-patience] not applied');
delete process.env.PKG_EXECPATH;
process.argv.splice(1, 1, process.pkg.defaultEntrypoint);
require(process.pkg.defaultEntrypoint);
