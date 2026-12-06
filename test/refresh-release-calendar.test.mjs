import assert from 'node:assert/strict';
import test from 'node:test';
import {refreshCalendar} from '../scripts/refresh-release-calendar.mjs';

const now = new Date('2026-12-06T01:00:00Z');
const previous = {
  updatedAt: '2026-11-12T17:30:03.778Z',
  events: [{id: 'gdc', title: 'GDC', date: '2027-03-01', officialUrl: 'https://gdconf.com/'}],
  releases: [],
  undated: [{id: 'watch', title: 'Watch list'}],
};
const env = {TWITCH_CLIENT_ID: 'fixture-client', IGDB_ACCESS_TOKEN: 'fixture-token'};
const game = {id: 42, name: 'Game', slug: 'game'};
const date = Date.parse('2026-12-10T00:00:00Z') / 1000;

test('calendar refresh groups dated platform launches and preserves watchlist and curated events', async () => {
  const calendar = await refreshCalendar(previous, {
    now, env,
    request: async (url, {body}) => {
      assert.equal(url, 'https://api.igdb.com/v4/release_dates');
      assert.match(body, /date_format.format = "YYYYMMDD"/);
      return Response.json([{date, platform: 6, game}, {date, platform: 167, game},
        {date: date + 86400, platform: 169, game}]);
    },
  });
  assert.equal(calendar.updatedAt, now.toISOString());
  assert.equal(calendar.defaultFocusMonth, '2026-12');
  assert.equal(calendar.releases.length, 2);
  assert.deepEqual(calendar.releases[0].platforms, ['Windows PC', 'PlayStation 5']);
  assert.equal(calendar.releases[1].igdbUrl, 'https://www.igdb.com/games/game');
  assert.deepEqual(calendar.events, previous.events);
  assert.deepEqual(calendar.undated, previous.undated);
});

test('missing credentials, source failure and empty data cannot yield a new timestamp', async () => {
  await assert.rejects(refreshCalendar(previous, {now, env: {}}), /TWITCH_CLIENT_ID/);
  await assert.rejects(refreshCalendar(previous, {
    now, env, request: async () => new Response(null, {status: 503}),
  }), /HTTP 503/);
  await assert.rejects(refreshCalendar(previous, {
    now, env, request: async () => Response.json([]),
  }), /no publishable releases/);
  assert.equal(previous.updatedAt, '2026-11-12T17:30:03.778Z');
});
