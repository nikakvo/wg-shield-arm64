// WG Shield Arm64 - WebUI check (node, no browser): a tunnel row rendered for
// a name with quotes keeps the name out of its handler code.
//   node tests/webui_rows.js webroot/index.html
// With the output of `ctl.sh files` and the file names in it, the page's own
// parser (parseKV + fileRow) is checked on it as well:
//   node tests/webui_rows.js webroot/index.html FILES_OUTPUT NAME...
// The outside-link check reads every page next to index.html (help.html too).
// Prints one "ok"/"FAIL" line per check; exit 1 on a failure.
const fs = require('fs'), path = require('path'), vm = require('vm');
const html = fs.readFileSync(process.argv[2], 'utf8');
const js = html.slice(html.indexOf('<script>') + 8, html.lastIndexOf('</script>'));
// the page script runs against a do-nothing DOM; only its functions are used
const stub = new Proxy(function () {}, { get: (t, k) => k === Symbol.toPrimitive ? () => '' : stub, apply: () => stub, construct: () => stub, set: () => true });
const ctx = { document: stub, window: stub, localStorage: stub, navigator: stub, location: stub, setInterval: () => 0, setTimeout: () => 0, performance: { now: () => 0 }, console };
vm.createContext(ctx);
vm.runInContext(js, ctx);
const dec = s => s.replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&');
let fail = 0;
const check = (d, ok) => { console.log((ok ? '  ok   ' : '  FAIL ') + d); if (!ok) fail++; };
const name = `it's "x" <b>&`;
const st = { active: name, state: 'up', handshake_age: '5', awg_kernel: '1' };
for (const fav of [false, true]) {
  const row = vm.runInContext('tunRow', ctx)({ name, ep: '203.0.113.1:51820', addr: '10.2.0.2/32', valid: '1', v6: '0', type: 'wireguard', fav, cc: '' }, st, false);
  const els = [...row.matchAll(/<(button|input)\b([^>]*)>/g)].map(m => Object.fromEntries([...m[2].matchAll(/([a-z-]+)="([^"]*)"/g)].map(a => [a[1], dec(a[2])])));
  const h = els.filter(e => e.onclick || e.onchange);
  check(`fav=${fav}: three handlers`, h.length === 3);
  check(`fav=${fav}: no handler contains the name`, h.every(e => { const c = e.onclick || e.onchange; return !c.includes("it's") && !c.includes('"x"'); }));
  check(`fav=${fav}: the name reaches each handler whole`, h.every(e => e['data-n'] === name));
  check(`fav=${fav}: handler code is valid JS`, h.every(e => { try { new Function(e.onclick || e.onchange); return true; } catch (x) { return false; } }));
}
// outside sites: never loaded in this WebView, which carries the root bridge -
// no link to one (any quoting), no new window, no script navigation, on any page
const dir = path.dirname(process.argv[2]), far = '(?:https?:)?//';
const nav = [
  new RegExp(`<a\\b[^>]*\\bhref\\s*=\\s*["']?${far}`, 'i'),
  new RegExp('\\btarget\\s*=\\s*["\']?_blank', 'i'),
  new RegExp(`\\blocation(?:\\.href)?\\s*=\\s*["'\`]${far}`, 'i'),
  new RegExp(`\\blocation\\.(?:assign|replace)\\s*\\(\\s*["'\`]${far}`, 'i'),
  new RegExp(`\\bwindow\\.open\\s*\\(\\s*["'\`]${far}`, 'i'),
];
for (const f of fs.readdirSync(dir).filter(n => /\.html?$/i.test(n)).sort()) {
  const t = fs.readFileSync(path.join(dir, f), 'utf8');
  check(`${f}: no link or script navigates the WebUI to an outside site`, !nav.some(r => r.test(t)));
}
if (process.argv[3]) {
  const want = process.argv.slice(4).sort();
  const r = vm.runInContext('parseKV', ctx)(fs.readFileSync(process.argv[3], 'utf8'));
  const rows = r.file.map(l => vm.runInContext('fileRow', ctx)(l));
  const got = rows.map(x => x.name).sort();
  check(`files: names whole (${JSON.stringify(got)})`, JSON.stringify(got) === JSON.stringify(want));
  check('files: size, time and count are numbers', rows.length > 0 && rows.every(x => /^\d+$/.test(x.size) && /^\d+$/.test(x.mtime) && /^\d+$/.test(x.n)));
}
// openExt: the outside site goes to the browser through am start; when that
// fails (no root bridge, an exception, a non-zero exit, am's "Error:" line)
// the page says so (toast), in both forms of ksu.exec. Async: every check
// below must have run before the exit, else that is a failure too.
let asyncDone = false;
process.on('exit', () => { if (!asyncDone) { console.log('  FAIL the openExt checks did not finish'); process.exitCode = 1; } });
(async () => {
  const oe = vm.runInContext('typeof openExt === "function" ? openExt : null', ctx);
  check('openExt exists', !!oe);
  if (!oe) return;
  const toasts = [];
  ctx.toast = (m, t, ms) => { toasts.push([String(m), t, ms]); };
  // the hook sees the page's own toasts (Backup with no tunnels always toasts)
  await vm.runInContext('doBackup', ctx)(null);
  check('the toast hook sees the page\'s toasts', toasts.length === 1 && toasts[0][1] === 'err');
  ctx.window = {};                       // callbackExec keeps its callback here
  let cmd = null, ans = null;
  // ans: [errno, stdout, stderr] for the callback form; for the legacy one a
  // string, or [stdout, stderr]: that form hands back stdout only, so am's
  // stderr comes back only when the command sends it there (2>&1)
  ctx.ksu = { exec: (c, o, cb) => {
    cmd = c;
    if (ans instanceof Error) throw ans;
    if (cb) { Promise.resolve().then(() => ctx.window[cb](...ans)); return; }
    return Array.isArray(ans) ? ans[0] + (/ 2>&1$/.test(c) ? ans[1] : '') : ans;
  } };
  const run = async (url, a, mode) => {
    vm.runInContext(`EXEC_MODE = ${JSON.stringify(mode || 'callback')}`, ctx);
    cmd = null; ans = a; toasts.length = 0;
    let r, threw = false;
    try { r = await oe(url); } catch (e) { threw = true; }
    return { cmd, r, threw, err: toasts.filter(t => t[1] === 'err').map(t => t[0]) };
  };
  const ok = 'Starting: Intent { act=android.intent.action.VIEW dat=https://www.example.org/... }\n';
  const nf = 'Error: Activity not started, unable to resolve Intent { act=android.intent.action.VIEW }\n';
  let x = await run('https://www.example.org/', [0, ok, '']);
  check('an outside site opens in the browser (am start VIEW)', /^am start -a android\.intent\.action\.VIEW -d 'https:\/\/www\.example\.org\/' 2>&1$/.test(x.cmd) && x.err.length === 0);
  x = await run("https://x.example.org/'; reboot; '", [0, ok, '']);
  check('a URL with a quote is refused', x.cmd === null);
  x = await run('javascript:alert(1)', [0, ok, '']);
  check('a URL that is not https is refused', x.cmd === null);
  x = await run('https://www.example.org/', [1, '', 'Exception occurred while executing: ...\n']);
  check('am start ends non-zero: an error toast', x.err.length === 1 && !x.threw);
  x = await run('https://www.example.org/', [0, nf, '']);
  check('am start prints "Error: Activity not started": an error toast naming it', x.err.length === 1 && /Activity not started/.test(x.err[0]));
  x = await run('https://www.example.org/', new Error('bridge gone'));
  check('ksu.exec throws: an error toast, no exception out of openExt', x.err.length === 1 && !x.threw);
  x = await run('https://www.example.org/', ['', nf], 'legacy');
  check('legacy form, "Error:" on stderr: an error toast', x.err.length === 1 && /Activity not started/.test(x.err[0]));
  x = await run('https://www.example.org/', [ok, ''], 'legacy');
  check('legacy form, the browser opens: no toast', x.cmd !== null && x.err.length === 0);
  delete ctx.ksu;
  x = await run('https://www.example.org/', [0, ok, '']);
  check('no root bridge: an error toast', x.err.length === 1 && !x.threw);
  // ctl: a command whose exec fails (an exception, no answer in time) is
  // reported for an action; poll keeps its banner, no toast every 4 s
  const ctl = vm.runInContext('ctl', ctx);
  const ctlRun = async (args, exec) => {
    vm.runInContext('EXEC_MODE = "legacy"', ctx);
    ctx.ksu = { exec }; toasts.length = 0;
    let threw = false;
    try { await ctl(args); } catch (e) { threw = true; }
    return { threw, err: toasts.filter(t => t[1] === 'err').map(t => t[0]) };
  };
  x = await ctlRun('backup', () => { throw new Error('bridge gone'); });
  check('an action whose command fails to run: an error toast', x.threw && x.err.length === 1 && /bridge gone/.test(x.err[0]));
  x = await ctlRun('poll', () => { throw new Error('bridge gone'); });
  check('poll whose command fails to run: no toast (the banner says it)', x.threw && x.err.length === 0);
  x = await ctlRun('backup', () => 'b2s9MQ==');
  check('an action that runs: no toast from ctl', !x.threw && x.err.length === 0);
  delete ctx.ksu;
  // no answer in time (callback form, the timer fires): openExt stays quiet
  // (the browser took the screen), an action says the module gave no answer
  const st0 = ctx.setTimeout;
  ctx.setTimeout = f => { Promise.resolve().then(f); return 0; };
  vm.runInContext('EXEC_MODE = "callback"', ctx);
  ctx.ksu = { exec: (c) => { cmd = c; } };
  toasts.length = 0; cmd = null;
  const oeR = await oe('https://www.example.org/');
  check('openExt, no answer in time: no toast', cmd !== null && oeR === true && toasts.length === 0);
  toasts.length = 0;
  let toThrew = false;
  try { await ctl('backup'); } catch (e) { toThrew = true; }
  check('an action, no answer in time: an error toast', toThrew && toasts.filter(t => t[1] === 'err' && /timeout/.test(t[0])).length === 1);
  ctx.setTimeout = st0; delete ctx.ksu;
  // the Tunnels tab's lists: a read that fails shows their error line instead
  // of "Looking for ..." for good, and nothing is rejected (showTab does not wait)
  const els = {}, doc = ctx.document;
  ctx.document = { getElementById: id => els[id] || (els[id] = { innerHTML: '', textContent: '', disabled: false }) };
  for (const [fn, id, txt] of [['loadFiles', 'file-body', 'Could not read Download'], ['loadBackup', 'bk-body', 'Could not read the backup folder']]) {
    vm.runInContext('EXEC_MODE = "legacy"', ctx);
    ctx.ksu = { exec: () => { throw new Error('bridge gone'); } };
    let threw = false;
    try { await vm.runInContext(fn, ctx)(); } catch (e) { threw = true; }
    check(`${fn}: a read that fails shows "${txt}", no rejection`, !threw && (els[id] || {}).innerHTML.includes(txt));
  }
  // Check (exit address): a command that gets no answer ends "Asking..." with a message
  vm.runInContext('EXEC_MODE = "legacy"', ctx);
  ctx.ksu = { exec: () => { throw new Error('bridge gone'); } };
  let exThrew = false;
  try { await vm.runInContext('checkExit', ctx)(); } catch (e) { exThrew = true; }
  check('checkExit: no answer ends "Asking..." with a message, no rejection', !exThrew && /no answer/i.test((els['exit-sub'] || {}).textContent || '') && !/Asking/.test(els['exit-sub'].textContent));
  // Log: Clear succeeds, the reload of the lines that follows gets no answer:
  // the page says the log was cleared, the old lines are gone, nothing rejected
  {
    const ctlL = ctx.ctl, ct0 = ctx.clearTimeout;
    ctx.clearTimeout = () => {};
    ctx.ctl = async (args) => { if (args === 'log clear') return 'ok=1\n'; if (/^log \d/.test(args)) throw new Error('exec timeout'); return ''; };
    vm.runInContext('LOGTXT = "2026-01-01 10:00:00 [INFO] old line example"; drawLog()', ctx);
    const had = /old line example/.test(els['log-body'].innerHTML);
    toasts.length = 0;
    let lThrew = false;
    try { await vm.runInContext('clearLog', ctx)({ classList: { contains: () => true, remove: () => {} }, textContent: '' }); } catch (e) { lThrew = true; }
    check('Log: Clear done, the reload gets no answer: "Log cleared", old lines gone, no rejection', had && !lThrew && toasts.some(t => t[1] === 'ok' && /Log cleared/.test(t[0])) && !/old line example/.test(els['log-body'].innerHTML));
    ctx.ctl = ctlL; ctx.clearTimeout = ct0;
  }
  // speed test: the page waits for `ctl test` as long as its box can take -
  // per tunnel of the box (every type, as speed.sh test_in_box counts them)
  const ctl0 = ctx.ctl, tc = [];
  ctx.ctl = async (args, ms) => { tc.push([args, ms]); return /^test /.test(args) ? 'ok=1\naddresses=1\ntunnels=1\n' : ''; };
  const trow = (n, cc, ty) => Array.from({ length: n }, (_, i) => `wg-${cc}-${i + 1}|203.0.113.${i + 1}:51820|10.2.0.2/32|1|0|${ty}|0`);
  for (const [n, want] of [[2, 300000], [40, 60000 + 60000 * 40]]) {
    const t = trow(n / 2, 'BG', 'wireguard').concat(trow(n / 2, 'BG', 'amneziawg').map(l => l.replace('wg-BG-', 'awg-BG-')), trow(5, 'NL', 'wireguard'));
    vm.runInContext(`TUN_SEL = "BG"; TUN_FILT = "wireguard"; ST = ${JSON.stringify({ t })}`, ctx);
    tc.length = 0;
    let tThrew = false;
    try { await vm.runInContext('runTest', ctx)({ disabled: false, textContent: '' }); } catch (e) { tThrew = true; }
    const c = tc.find(x => /^test /.test(x[0]));
    check(`speed test of a box of ${n} tunnels (both types): the page waits ${want / 1000} s for it`, !tThrew && !!c && c[0] === "test 'BG'" && c[1] === want);
  }
  ctx.ctl = ctl0;
  // Copy report without navigator.clipboard: the page says "Report copied"
  // only when the copy worked (execCommand returns false when it did not)
  const nav0 = ctx.navigator;
  ctx.navigator = {};
  for (const [res, want] of [[false, 'err'], [true, 'ok']]) {
    ctx.document = { getElementById: () => ({ textContent: 'report' }), createElement: () => ({ select() {}, remove() {} }), body: { appendChild() {} }, execCommand: () => res };
    toasts.length = 0;
    vm.runInContext('copyDiag', ctx)();
    check(`Copy report, the copy ${res ? 'works: "Report copied"' : 'fails: an error toast, not "Report copied"'}`, toasts.length === 1 && toasts[0][1] === want && /Report copied/.test(toasts[0][0]) === res);
  }
  ctx.navigator = nav0;
  // the error banner says what is wrong in words, also for a tunnel file that
  // is no longer valid (reason invalid_tunnel: <why>, the why from the file)
  ctx.document = { getElementById: id => els[id] || (els[id] = { innerHTML: '', textContent: '' }) };
  for (const [reason, want] of [['tunnel_missing', 'Error - direct connection: the tunnel file is missing'], ['invalid_tunnel: Endpoint has no host <b>x</b>', 'Error - direct connection: the tunnel file is invalid: Endpoint has no host &lt;b&gt;x&lt;/b&gt;']]) {
    vm.runInContext('renderBanner', ctx)({ watchdog: 'running', state: 'error', reason, killswitch: '0', tunnel: 'wg-X' });
    const b = (els.banner || {}).innerHTML || '';
    check(`error banner, reason ${reason.split(':')[0]}: in words, the file's text escaped`, b.endsWith(want) && !b.includes('invalid_tunnel'));
  }
  // the route's tunnel node of a down tunnel names the status reason: it
  // handshakes but nothing answers through it (no_answer), no handshake, no network
  for (const [reason, want] of [['no_answer', 'no answer'], ['no_handshake', 'no handshake'], ['no_network', 'no network']]) {
    vm.runInContext('renderRoute', ctx)({ state: 'down', reason, killswitch: '1', tunnel: 'wg-X', endpoint: '203.0.113.1:51820' });
    check(`route, down (${reason}): the tunnel node says "${want}"`, (els['rn-tun2'] || {}).textContent === want);
  }
  // Import: the toast names the first skipped file and why (ctl prints
  // skipped=<file> reason=<why> per file, then the count skipped=N)
  {
    const ctlI = ctx.ctl;
    let impOut = '';
    ctx.ctl = async (args) => /^import /.test(args) ? impOut : '';
    vm.runInContext('FILES = ["export.zip"]', ctx);
    const imp = async (o) => { impOut = o; toasts.length = 0; let threw = false; try { await vm.runInContext('importFile', ctx)({ dataset: { i: '0' } }); } catch (e) { threw = true; } return threw ? ['threw'] : toasts.map(t => t[1] + ' ' + t[0] + (t[2] >= 8000 ? ' [8s+]' : '')); };
    let got = await imp('skipped=bad <b>1</b> reason=Endpoint has no host\nok=1\nimported=2\nskipped=1\nnote=delete the export\n');
    check('import, one file skipped: the toast names it and why, shown 8 s', got.length === 1 && got[0] === 'ok Imported 2, skipped 1 (bad <b>1</b>: Endpoint has no host) - delete the file now [8s+]');
    got = await imp('skipped=a reason=no PrivateKey\nskipped=b reason=no peer PublicKey\nok=0\nimported=0\nskipped=2\n');
    check('import, every file skipped: the first one and why, the rest in Log', got.length === 1 && got[0] === 'err Nothing imported: 2 skipped (a: no PrivateKey - all in Log) [8s+]');
    got = await imp('skipped=c reason=' + 'x'.repeat(300) + '\nok=0\nimported=0\nskipped=1\n');
    check('import, a long reason: cut short', got.length === 1 && got[0].length < 200 && got[0].startsWith('err Nothing imported: 1 skipped (c: xxx') && got[0].endsWith('…) [8s+]'));
    ctx.ctl = ctlI;
  }
  // switching a tunnel on: the toast gives the state's reason in words,
  // not the status token (error reasons as the banner has them)
  {
    const ctlT = ctx.ctl, pollT = ctx.poll;
    let upOut = '';
    ctx.ctl = async () => upOut; ctx.poll = async () => {};
    const sw = { classList: { add() {}, remove() {} } };
    const up = async (o) => { upOut = o; toasts.length = 0; await vm.runInContext('toggleTunnel', ctx)({ checked: true, closest: () => sw }, 'wg-X'); return toasts.map(t => t[1] + ' ' + t[0]); };
    for (const [out, want] of [
      ['ok=1\nstate=error\nreason=endpoint_needs_ipv6\n', 'err wg-X: error (the server address is IPv6 - this network has no IPv6, or IPv6 is off on this phone)'],
      ['ok=1\nstate=error\nreason=invalid_tunnel: Endpoint has no host\n', 'err wg-X: error (the tunnel file is invalid: Endpoint has no host)'],
      ['ok=1\nstate=down\nreason=no_handshake\n', 'err wg-X: down (no handshake)'],
      ['ok=1\nstate=up\n', 'ok wg-X connected'],
    ]) {
      const got = await up(out);
      check(`tunnel on, ${out.split('\n').slice(1, 3).join(' ')}: toast "${want.slice(0, 40)}…"`, got.length === 1 && got[0] === want);
    }
    ctx.ctl = ctlT; ctx.poll = pollT;
  }
  ctx.document = doc; delete ctx.ksu;
})().catch(e => check(`openExt checks: no exception (${e && e.message})`, false))
  .finally(() => { asyncDone = true; process.exit(fail ? 1 : 0); });
