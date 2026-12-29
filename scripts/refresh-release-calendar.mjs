import fs from 'node:fs';
import { setTimeout as wait } from 'node:timers/promises';
import { pathToFileURL } from 'node:url';
import { validateCalendarData } from './public-data-contract.mjs';

const CALENDAR = 'data/release-calendar.json';
const PLATFORM_NAMES = new Map([
  [6, 'Windows PC'],
  [48, 'PlayStation 4'],
  [49, 'Xbox One'],
  [167, 'PlayStation 5'],
  [169, 'Xbox Series X/S'],
]);
const PAGE_SIZE = 500;
const PAGE_INTERVAL_MS = 260;
const DAY_SECONDS = 86400;
const DAY_FORMATS = new Set(['YYYYMMDD', 'YYYYMMMMDD', 'YYYY-MM-DD']);
const MIN_COMPARABLE_RELEASES = 20;
const MIN_RELEASE_RETENTION = 0.5;
const londonDate = new Intl.DateTimeFormat('en-CA', { timeZone: 'Europe/London',
  year: 'numeric', month: '2-digit', day: '2-digit' });

async function postJson(url, options, label, request) {
  const response = await request(url, {
    ...options, method: 'POST', redirect: 'error', signal: AbortSignal.timeout(20000),
  });
  if (!response.ok) throw new Error(`${label} returned HTTP ${response.status}`);
  return response.json();
}

export async function refreshCalendar(previous, { now = new Date(), request = fetch, env = process.env } = {}) {
  const clientId = env.TWITCH_CLIENT_ID;
  const secret = env.TWITCH_CLIENT_SECRET;
  if (!clientId || (!secret && !env.IGDB_ACCESS_TOKEN)) {
    throw new Error('Set TWITCH_CLIENT_ID and TWITCH_CLIENT_SECRET (or IGDB_ACCESS_TOKEN).');
  }
  const token = secret ? (await postJson('https://id.twitch.tv/oauth2/token', {
    body: new URLSearchParams({ client_id: clientId, client_secret: secret, grant_type: 'client_credentials' }),
  }, 'Twitch token endpoint', request)).access_token : env.IGDB_ACCESS_TOKEN;
  if (typeof token !== 'string' || !token.trim()) throw new Error('Twitch returned no access token');

  const today = londonDate.format(now);
  const from = Date.parse(`${today}T00:00:00Z`) / 1000;
  const until = from + 91 * DAY_SECONDS;
  const releases = new Map();
  let nextRequest = 0;
  for (let offset = 0; offset < 5000; offset += PAGE_SIZE) {
    const query = `fields date,category,date_format.format,platform,game.id,game.name,game.slug;
      where (date_format.format = (${[...DAY_FORMATS].map(format => JSON.stringify(format)).join(',')}) | category = 0)
      & date >= ${from} & date < ${until} & platform = (${[...PLATFORM_NAMES.keys()].join(',')})
      & (game.hypes > 0 | game.follows >= 2 | game.total_rating_count >= 2);
      sort id asc; limit ${PAGE_SIZE}; offset ${offset};`;
    // Start no more than four IGDB requests per second, even under fast pagination.
    const delay = nextRequest - performance.now();
    if (delay > 0) await wait(Math.ceil(delay));
    nextRequest = performance.now() + PAGE_INTERVAL_MS;
    const rows = await postJson('https://api.igdb.com/v4/release_dates', {
      headers: { 'Client-ID': clientId, Authorization: `Bearer ${token}`, 'Content-Type': 'text/plain' },
      body: query,
    }, 'IGDB release dates', request);
    if (!Array.isArray(rows)) throw new Error('IGDB release dates did not return a list');
    for (const row of rows) {
      const game = row.game;
      const platform = PLATFORM_NAMES.get(row.platform);
      const format = row.date_format?.format;
      // The legacy day enum is documented as 0. An explicit newer format takes precedence.
      if (!(format == null ? row.category === 0 : DAY_FORMATS.has(format))) {
        throw new Error('IGDB returned a release without exact day precision; kept the previous calendar');
      }
      if (!platform || !Number.isInteger(game?.id) || !game?.name || !Number.isInteger(row.date)
          || row.date < from || row.date >= until) {
        throw new Error('IGDB returned an invalid dated release');
      }
      const date = new Date(row.date * 1000).toISOString().slice(0, 10);
      const id = `igdb-game-${game.id}-${date}`;
      const release = releases.get(id) || { id, title: game.name, date, platforms: [], source: 'IGDB' };
      if (/^[a-z0-9-]+$/.test(game.slug)) release.igdbUrl = `https://www.igdb.com/games/${game.slug}`;
      if (!release.platforms.includes(platform)) release.platforms.push(platform);
      releases.set(id, release);
    }
    if (rows.length < PAGE_SIZE) break;
    if (offset + PAGE_SIZE === 5000) throw new Error('IGDB pagination limit reached before collecting all releases');
  }

  if (!releases.size) throw new Error('IGDB returned no publishable releases; kept the previous calendar');
  const windowEnd = new Date(until * 1000).toISOString().slice(0, 10);
  const priorCount = previous.releases.filter(({ours, source, date}) =>
    !ours && source === 'IGDB' && date >= today && date < windowEnd
  ).length;
  if (priorCount >= MIN_COMPARABLE_RELEASES && releases.size < priorCount * MIN_RELEASE_RETENTION) {
    throw new Error(`IGDB release count fell to ${releases.size} from ${priorCount} in the same date window. Kept the previous calendar.`);
  }

  const calendar = {
    ...previous,
    updatedAt: now.toISOString(),
    defaultFocusMonth: today.slice(0, 7),
    status: 'published',
    source: { label: 'IGDB', kind: 'api', url: 'https://www.igdb.com/' },
    releases: [...releases.values(), ...previous.releases.filter(release => release.ours)]
      .sort((a, b) => a.date.localeCompare(b.date) || a.title.localeCompare(b.title)),
  };
  validateCalendarData(calendar, { now, maxSourceAgeHours: 1 });
  return calendar;
}

export async function refreshCalendarFile(path, options) {
  const previous = JSON.parse(fs.readFileSync(path, 'utf8'));
  const calendar = await refreshCalendar(previous, options);
  const pending = `${path}.tmp`;
  fs.writeFileSync(pending, JSON.stringify(calendar, null, 2) + '\n');
  fs.renameSync(pending, path);
  return calendar;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const calendar = await refreshCalendarFile(CALENDAR);
  console.log(`Validated ${calendar.releases.length} releases and retained ${calendar.events.length} curated events.`);
}
