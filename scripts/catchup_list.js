// [mackid1993/snappier-server] Catch-up recovery: an empty catch-up list is not a "no".
//
// When a recording comes out short, Snappier Server asks the provider's Xtream API for
// the channel's catch-up list (get_simple_data_table) and fetches the show from catch-up
// only if the show is on that list. Some Xtream servers answer that call with an empty
// list for every channel even though the channel has catch-up and /timeshift/ serves
// it, so the recovery gave up on every recording without ever asking for the show.
//
// This file runs inside the server process (the pkg binary runs it when PKG_EXECPATH is
// the binary's real path; entrypoint.sh launches it that way) and wraps one exported
// function, programmeArchive(listings, programme), before the server loads:
//
// - Only an EMPTY list is filled in. A list with entries is the provider's answer and is
//   never changed, including when the show is missing from it or marked as not archived.
// - The filled-in entry is the show itself: its own start and end times, marked as
//   archived. No guide, window, provider or channel is assumed. Whether the channel has
//   catch-up, and for how long, is still decided by the server from what the provider
//   reports, and the provider's /timeshift/ answer decides whether the fetch works. If it
//   does not, the server's recovery fails the try as before and keeps the live recording.
//
// CATCHUP_LIST_SELFTEST=1 checks the wrap against the real function and exits.
'use strict';

const TAG = '[catch-up list]';
const MODULE = '/snapshot/snappierServer/server/catchup-recovery.js';

function pad(n) { return String(n).padStart(2, '0'); }
function utc(ms) {
  const d = new Date(ms);
  return `${d.getUTCFullYear()}-${pad(d.getUTCMonth() + 1)}-${pad(d.getUTCDate())} ` +
    `${pad(d.getUTCHours())}:${pad(d.getUTCMinutes())}:${pad(d.getUTCSeconds())}`;
}

function entryFor(programme) {
  const s = Number(programme.startMs), e = Number(programme.endMs);
  return {
    id: '0', epg_id: '', title: '', lang: '', description: '', channel_id: '',
    start: utc(s), end: utc(e),
    start_timestamp: String(Math.floor(s / 1000)), stop_timestamp: String(Math.floor(e / 1000)),
    now_playing: 0, has_archive: 1,
  };
}

function install(mod) {
  const original = mod.programmeArchive;
  if (typeof original !== 'function') throw new Error('programmeArchive not found');
  mod.programmeArchive = function programmeArchive(listings, programme) {
    const answer = original.apply(this, arguments);
    if (!answer || answer.status !== 'not_listed') return answer;
    if (!Array.isArray(listings) || listings.length !== 0) return answer;
    if (!programme || !Number.isFinite(Number(programme.startMs)) ||
        !Number.isFinite(Number(programme.endMs)) || Number(programme.endMs) <= Number(programme.startMs)) {
      return answer;
    }
    const filled = original.call(this, [entryFor(programme)], programme);
    if (filled && filled.status === 'archived') {
      console.log(`${TAG} the provider sent an empty catch-up list; asking its catch-up for ` +
        `${utc(Number(programme.startMs))} to ${utc(Number(programme.endMs))} UTC anyway`);
      return filled;
    }
    return answer;
  };
  return original;
}

function selftest(mod, original) {
  const p = { startMs: Date.UTC(2026, 0, 1, 2), endMs: Date.UTC(2026, 0, 1, 3) };
  const listed = { ...entryFor(p), has_archive: 0 };
  const checks = [
    ['empty list is filled', mod.programmeArchive([], p).status === 'archived'],
    ['real function says not_listed for it', original([], p).status === 'not_listed'],
    ['a non-empty list is left alone', mod.programmeArchive([listed], p).status === original([listed], p).status],
    ['bad times are left alone', mod.programmeArchive([], { startMs: NaN, endMs: 1 }).status === 'not_listed'],
  ];
  let ok = true;
  for (const [name, pass] of checks) { console.log(`${TAG} selftest ${pass ? 'ok' : 'FAILED'}: ${name}`); ok = ok && pass; }
  process.exit(ok ? 0 : 1);
}

let mod, original;
try {
  mod = require(MODULE);
  original = install(mod);
  if (process.env.CATCHUP_LIST_SELFTEST !== '1') console.log(`${TAG} active`);
} catch (err) {
  console.log(`${TAG} not active: ${err.message}`);
  if (process.env.CATCHUP_LIST_SELFTEST === '1') process.exit(1);
}
if (process.env.CATCHUP_LIST_SELFTEST === '1') selftest(mod, original);

process.argv.splice(1, 1, process.pkg.defaultEntrypoint);
require(process.pkg.defaultEntrypoint);
