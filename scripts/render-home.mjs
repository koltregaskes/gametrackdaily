import fs from 'node:fs';
import vm from 'node:vm';

const manifest = JSON.parse(fs.readFileSync('data/games-manifest.json', 'utf8'));
const app = fs.readFileSync('app.js', 'utf8');
const context = vm.createContext({ document: { addEventListener() {} } });
vm.runInContext(app.replace(/\}\)\(\);\s*$/,
  'globalThis.render = manifest => homeFrame({games: normaliseGames(manifest), meta: {}}); })();'), context);
const frame = context.render(manifest).replace(/[ \t]+$/gm, '');
const image = frame.match(/<img src="([^"]+)"[^>]+fetchpriority="high"/)?.[1];
if (!image) throw new Error('The homepage needs a first card with local artwork');

const source = fs.readFileSync('index.html', 'utf8');
function replaceBlock(name, content, html) {
  const block = new RegExp(`(<!-- ${name}:start -->)[\\s\\S]*?(<!-- ${name}:end -->)`);
  if (!block.test(html)) throw new Error(`Missing homepage block: ${name}`);
  return html.replace(block, (_, start, end) => `${start}\n${content}\n${end}`);
}
const rendered = replaceBlock('home-frame', `    <div id="site-frame">${frame}    </div>`,
  replaceBlock('home-preload', `    <link rel="preload" as="image" href="${image}" fetchpriority="high">`, source));
if (process.argv.includes('--check')) {
  if (source !== rendered) throw new Error('Homepage markup is stale; run node scripts/render-home.mjs');
} else {
  fs.writeFileSync('index.html', rendered);
}
