import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import {refreshCalendar, refreshCalendarFile} from '../scripts/refresh-release-calendar.mjs';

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
const day = {format: 'YYYYMMDD'};

test('calendar refresh groups dated platform launches and preserves watchlist and curated events', async () => {
  const calendar = await refreshCalendar(previous, {
    now, env,
    request: async (url, {body}) => {
      assert.equal(url, 'https://api.igdb.com/v4/release_dates');
      assert.match(body, /fields date,category,date_format\.format/);
      assert.match(body, /where \(date_format\.format = \("YYYYMMDD","YYYYMMMMDD","YYYY-MM-DD"\) \| category = 0\)/);
      return Response.json([{date, platform: 6, game, date_format: day}, {date, platform: 167, game, category: 0},
        {date: date + 86400, platform: 169, game, date_format: day}]);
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

test('scheduled file refresh preserves the last good calendar when acquisition is incomplete', async t => {
  const saved = readFileSync(new URL('../data/release-calendar.json', import.meta.url));
  const productionPrevious = JSON.parse(saved);
  const testNow = new Date('2026-12-29T09:05:00Z');
  const datedRelease = {
    date: Date.parse('2026-12-31T00:00:00Z') / 1000,
    platform: 6,
    game: {id: 9999999, name: 'Fixture: confirmed on 31 December', slug: 'confirmed-fixture'},
    date_format: day,
  };
  const fakeCredentials = {TWITCH_CLIENT_ID:'fixture-id', TWITCH_CLIENT_SECRET:'fixture-secret'};
  const placeholderBatch = [datedRelease, ...Array.from({length:399}, (_, index) => ({
    ...datedRelease,
    game: {id: index + 1, name: `Unverified placeholder ${index}`, slug: `placeholder-${index}`},
    date_format: index % 2 ? {format: 'YYYY'} : undefined,
  }))];
  const fullPage = Array.from({length:500}, (_, index) => ({
    ...datedRelease,
    date: datedRelease.date + (index % 60) * 86400,
    game: {...datedRelease.game, id: index + 1},
  }));
  const tokenUrl = 'https://id.twitch.tv/oauth2/token';
  const releaseUrl = 'https://api.igdb.com/v4/release_dates';
  for (const scenario of [
    {name:'normal', respond:()=>Response.json(fullPage.slice(0,300).concat(datedRelease))},
    {name:'technically valid but unexpectedly short reply', respond:()=>Response.json([datedRelease]), error:/release count fell to 1 from \d+/},
    {name:'empty', respond:()=>Response.json([]), error:/no publishable releases/},
    {name:'sign-in refused', refused:true, error:/Twitch token endpoint returned HTTP 401/},
    {name:'rate-limited after a complete first page', respond:index=>index === 1 ? Response.json(fullPage) : new Response(null,{status:429}), error:/IGDB release dates returned HTTP 429/},
    {name:'399 unconfirmed dates and one confirmed 31 December date', respond:()=>Response.json(placeholderBatch), error:/without exact day precision/},
  ]) {
    await t.test(scenario.name, async t => {
      const dir = mkdtempSync(join(tmpdir(),'gtd-calendar-file-'));
      t.after(() => rmSync(dir,{recursive:true,force:true}));
      const file = join(dir,'release-calendar.json');
      writeFileSync(file,saved);
      let pages = 0;
      const request = async (url, options) => {
        assert.equal(options.method,'POST');
        if (url === tokenUrl) {
          assert.equal(options.body.get('grant_type'),'client_credentials');
          assert.equal(options.body.get('client_id'),fakeCredentials.TWITCH_CLIENT_ID);
          return scenario.refused ? new Response(null,{status:401}) : Response.json({access_token:'fixture-token'});
        }
        assert.equal(url,releaseUrl);
        assert.equal(options.headers.Authorization,'Bearer fixture-token');
        assert.match(options.body,new RegExp(`offset ${500 * pages};`));
        return scenario.respond(++pages);
      };
      const refresh = refreshCalendarFile(file,{now:testNow,env:fakeCredentials,request});
      if (scenario.error) {
        await assert.rejects(refresh,scenario.error);
        assert.deepEqual(readFileSync(file),saved);
      } else {
        const calendar = await refresh;
        const written = JSON.parse(readFileSync(file,'utf8'));
        assert.deepEqual(written,calendar);
        assert.equal(written.updatedAt,testNow.toISOString());
        assert.deepEqual(written.events,productionPrevious.events);
        assert.deepEqual(written.undated,productionPrevious.undated);
        assert.ok(written.releases.some(release=>release.title === datedRelease.game.name && release.date === '2026-12-31'));
      }
      assert.deepEqual(readdirSync(dir),['release-calendar.json']);
      assert.equal(pages,scenario.refused ? 0 : scenario.name.startsWith('rate-limited') ? 2 : 1);
    });
  }
});
