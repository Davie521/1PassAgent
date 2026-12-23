// Real Chrome, real OpenCLI, real 1passagent. Only the vault and the website are stand-ins.
// Everything runs in temporary folders with a temporary browser profile. OpenCLI and its extension are
// copied and moved to a random port, because an everyday Chrome with the extension connects to the
// default port by itself and must never take part in a test.
//
//   OPENCLI=/path/to/@jackwener/opencli  EXTENSION=/path/to/opencli/extension  node Tests/BrowserE2E/run.mjs
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';

const root = path.resolve(import.meta.dirname, '../..');
const products = process.env.PRODUCTS || path.join(root, '.build/debug');
const { OPENCLI: opencliSource, EXTENSION: extensionSource } = process.env;
const chromePath = process.env.CHROME_PATH || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
if (!opencliSource || !extensionSource) throw new Error('请设置 OPENCLI 和 EXTENSION。');

const temp = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), '1pa-e2e-')));
const home = path.join(temp, 'home');
fs.mkdirSync(path.join(home, 'fake/tokens'), { recursive: true });
const opencli = path.join(temp, 'opencli'), extension = path.join(temp, 'extension');
const reservation = http.createServer();
await new Promise((done) => reservation.listen(0, '127.0.0.1', done));
const port = reservation.address().port;
await new Promise((done) => reservation.close(done));
fs.mkdirSync(opencli);
for (const name of ['dist', 'package.json', 'cli-manifest.json']) fs.cpSync(path.join(opencliSource, name), path.join(opencli, name), { recursive: true });
fs.symlinkSync(path.join(opencliSource, 'clis'), path.join(opencli, 'clis'));
fs.symlinkSync(fs.existsSync(path.join(opencliSource, 'node_modules')) ? path.join(opencliSource, 'node_modules') : path.resolve(opencliSource, '../..'), path.join(opencli, 'node_modules'));
for (const name of ['manifest.json', 'idle.html', 'popup.html', 'popup.js', 'icons', 'dist']) fs.cpSync(path.join(extensionSource, name), path.join(extension, name), { recursive: true });
for (const file of [path.join(opencli, 'dist/src/constants.js'), path.join(extension, 'dist/background.js')]) {
  const text = fs.readFileSync(file, 'utf8'), moved = text.replace(/\b((?:DEFAULT_)?DAEMON_PORT) = 19825;/, `$1 = ${port};`);
  if (moved === text || port === 19825) throw new Error(`无法隔离 ${file} 的端口`);
  fs.writeFileSync(file, moved);
}
const children = [];
const started = Date.now();
let failures = 0;
const check = (what, ok, detail = '') => {
  console.log(`${ok ? '通过' : '失败'}  ${what}${ok ? '' : `\n      ${detail}`}`);
  if (!ok) failures += 1;
};
const until = async (what, test, seconds = 25) => {
  for (const end = Date.now() + seconds * 1000; Date.now() < end;) {
    if (await Promise.resolve().then(test).catch(() => false)) return;
    await new Promise((done) => setTimeout(done, 100));
  }
  throw new Error(`没有等到：${what}`);
};

// MARK: A website that really checks the password

const account = { name: 'ops@example.com', password: 'shop-pass-7Kq2', logins: 0, changes: 0 };
const page = (body) => `<!doctype html><meta charset=utf-8><title>测试商店</title>${body}`;
const loginForm = (extra = '') => page(`<form method=post action=/session><input name=username autocomplete=username>
  <input id=pass name=password type=password ${extra}><button id=go>登录</button></form>`);
const site = http.createServer((request, response) => {
  const url = new URL(request.url, 'http://localhost');
  const signedIn = (request.headers.cookie || '').includes('signed=yes');
  let body = '';
  request.on('data', (chunk) => { body += chunk; }).on('end', () => {
    const form = new URLSearchParams(body);
    const send = (status, headers, text = '') => { response.writeHead(status, { 'content-type': 'text/html', ...headers }); response.end(text); };
    if (request.method === 'POST' && url.pathname === '/session') {
      if (form.get('username') !== account.name || form.get('password') !== account.password) return send(403, {}, page('密码错误'));
      account.logins += 1;
      return send(303, { location: '/orders', 'set-cookie': 'signed=yes; HttpOnly' });
    }
    if (request.method === 'POST' && url.pathname === '/password') {
      if (!signedIn || form.get('old') !== account.password || form.get('new') !== form.get('again')) return send(403, {}, page('没有修改'));
      account.password = form.get('new');
      account.changes += 1;
      return send(200, { 'set-cookie': 'signed=; Max-Age=0' }, page('<h1 id=done>密码已修改，请重新登录</h1>'));
    }
    if (url.pathname === '/reveal') return send(200, {}, loginForm(`onfocus="this.type='text'"`));
    if (url.pathname === '/orders' && signedIn) {
      return send(200, {}, page(`<p>您好，<b class=who>${account.name}</b></p><h1>${url.searchParams.get('state') || '全部'}订单 第 ${url.searchParams.get('page') || 1} 页</h1>`));
    }
    if (url.pathname === '/settings' && signedIn) {
      return send(200, {}, page(`<form method=post action=/password><input name=old type=password autocomplete=current-password>
        <input name=new type=password autocomplete=new-password><input name=again type=password autocomplete=new-password><button id=go>修改</button></form>`));
    }
    return send(200, {}, loginForm());
  });
});
await new Promise((done) => site.listen(0, 'localhost', done));
const origin = `http://localhost:${site.address().port}`;

const field = (id, value, type, purpose) => ({ id, label: id, value, type, ...(purpose && { purpose }) });
fs.writeFileSync(path.join(home, 'fake/vault.json'), JSON.stringify([{
  id: 'shop', title: '订单后台', version: 1, category: 'LOGIN', vault: { id: 'v', name: '工作' }, urls: [{ href: `${origin}/login`, primary: true }],
  fields: [field('username', account.name, 'STRING', 'USERNAME'), field('password', account.password, 'CONCEALED', 'PASSWORD')],
}, {
  id: 'other', title: '别的网站', version: 1, category: 'LOGIN', vault: { id: 'v', name: '工作' }, urls: [{ href: 'https://shop.example.com' }],
  fields: [field('username', 'x', 'STRING', 'USERNAME'), field('password', 'never-delivered', 'CONCEALED', 'PASSWORD')],
}]));
const calls = () => (fs.existsSync(path.join(home, 'fake/calls.jsonl')) ? fs.readFileSync(path.join(home, 'fake/calls.jsonl'), 'utf8').trim().split('\n').length : 0);

// MARK: The tools

const environment = { HOME: home, PATH: '/usr/bin:/bin', LANG: 'en_US.UTF-8', CODEX_THREAD_ID: 'e2e' };
// Never wait synchronously: the test website lives in this process and has to keep answering.
const run = (program, args, env) => new Promise((done) => {
  const child = spawn(program, args, { env, stdio: ['ignore', 'pipe', 'pipe'], timeout: 40_000 });
  let output = '', errors = '';
  child.stdout.on('data', (data) => { output += data; });
  child.stderr.on('data', (data) => { errors += data; });
  child.on('close', (status) => done({ status, output, text: output + errors }));
});
const agent = (...args) => run(path.join(products, '1passagent'), args, {
  ...environment, ONEPASSAGENT_TEST_OP: path.join(products, 'FakeOp'), ONEPASSAGENT_TEST_CARD: path.join(products, 'FakeCard'),
  ONEPASSAGENT_TEST_PORT: String(port),
});
const fill = (session, item, ...more) => agent('fill', '--reason', '登录订单后台，用于查询未发货订单', '--session', session, '--site', origin, '--vault', '工作', '--item', item, ...more);
const look = (...more) => agent('fill', '--session', 'shop', '--site', origin, '--check', '--account-selector', '.who', '--account-text', account.name, ...more);

const openEnvironment = { ...process.env, HOME: home, OPENCLI_CONFIG_DIR: path.join(home, '.opencli'), OPENCLI_NO_UPDATE_CHECK: '1' };
const browser = async (...args) => {
  const result = await run(process.execPath, [path.join(opencli, 'dist/src/main.js'), 'browser', ...args, '--session', 'shop'], openEnvironment);
  if (process.env.TRACE) console.log(args.join(' ').slice(0, 80), '=>', result.text.slice(0, 300));
  const reply = JSON.parse(result.output);
  if (!reply.ok) throw new Error(`opencli ${args[0]}：${result.output}`);
  return reply.data;
};
const read = (script) => browser('eval', script);
const open = async (address) => { await browser('open', origin + address); await until('页面载入', async () => await read('document.readyState') === 'complete'); };

try {
  const daemon = spawn(process.execPath, [path.join(opencli, 'dist/src/daemon.js')], { env: openEnvironment, stdio: ['ignore', 'pipe', 'pipe'] });
  children.push(daemon);
  let daemonLog = '';
  for (const stream of [daemon.stdout, daemon.stderr]) stream.on('data', (data) => { daemonLog += data; });
  const status = async () => (await fetch(`http://127.0.0.1:${port}/status`, { headers: { 'X-OpenCLI': '1' } })).json();
  await until('OpenCLI 服务', async () => (await status()).pid === daemon.pid);

  // Branded Chrome loads an unpacked extension only through its debugging pipe.
  const chrome = spawn(chromePath, [`--user-data-dir=${path.join(temp, 'profile')}`, '--headless=new', '--remote-debugging-pipe',
    '--enable-unsafe-extension-debugging', '--use-mock-keychain', '--no-first-run', '--no-default-browser-check',
    '--disable-background-networking', '--disable-sync', 'about:blank'], { stdio: ['ignore', 'ignore', 'ignore', 'pipe', 'pipe'] });
  children.push(chrome);
  let number = 0, buffer = '';
  const waiting = new Map();
  chrome.stdio[4].on('data', (data) => {
    buffer += data;
    for (let end; (end = buffer.indexOf('\0')) >= 0; buffer = buffer.slice(end + 1)) {
      const message = JSON.parse(buffer.slice(0, end));
      waiting.get(message.id)?.(message);
    }
  });
  const devtools = (method, params = {}, sessionId) => new Promise((done, fail) => {
    const id = ++number;
    waiting.set(id, (message) => (message.error ? fail(new Error(message.error.message)) : done(message.result)));
    chrome.stdio[3].write(`${JSON.stringify({ id, method, params, sessionId })}\0`);
  });
  const { id: extensionID } = await devtools('Extensions.loadUnpacked', { path: extension });
  await until('浏览器扩展连接', async () => (await status()).extensionConnected);
  const versions = await status();
  if (versions.profiles.length !== 1) throw new Error('连接了测试以外的浏览器');
  console.log(`环境  OpenCLI ${versions.daemonVersion}，扩展 ${versions.extensionVersion}，${(await devtools('Browser.getVersion')).product}\n`);

  const missing = await fill('nobody', '订单后台');
  const tabs = (await devtools('Target.getTargets')).targetInfos.filter((target) => target.type === 'page').length;
  check('会话不存在时停止，不读取，也不打开空白标签页', missing.status === 65 && missing.text.includes('没有名为') && calls() === 0 && tabs === 1, missing.text);

  await open('/login');
  const login = await fill('shop', '订单后台');
  check('真实页面填写用户名和密码', login.status === 0 && await read('document.querySelector("#pass").value') === account.password, login.text);
  check('一次填写只读取一次，没有提交', calls() === 1 && account.logins === 0, `${calls()} 次读取，${account.logins} 次登录`);

  await browser('click', '#go');
  await until('登录后的页面', async () => await read('document.querySelector(".who")?.textContent') === account.name);
  check('外层 Agent 提交后，网站接受了填入的密码', account.logins === 1);
  let steady = true;
  for (const address of ['/orders?state=未发货', '/orders?state=未发货&page=2', '/orders?state=未发货&page=3']) {
    await open(address);
    const seen = await look();
    steady &&= seen.status === 0 && seen.text.includes('已登录指定账号');
  }
  check('登录后筛选、翻页，1Password 访问为零', steady && calls() === 1, `${calls()} 次读取`);

  const wrong = await agent('fill', '--session', 'shop', '--site', origin, '--check', '--account-selector', '.who', '--account-text', 's@example.com');
  check('账号不符时停止', wrong.status === 65 && calls() === 1, wrong.text);

  await open('/reveal');
  const revealed = await fill('shop', '订单后台');
  check('获得焦点后变成明文的密码框会被清空', revealed.status === 65 && await read('document.querySelector("#pass").value') === '', revealed.text);
  await open('/login');
  const other = await fill('shop', '别的网站');
  check('条目没有登记这个网址时不交付', other.status === 65 && await read('document.querySelector("#pass").value') === '', other.text);

  // Change the password on both sides, then prove that the new one works.
  const old = account.password;
  const edit = (step) => agent('edit', '--reason', '更换订单后台密码，用于例行轮换', '--vault', '工作', '--item', '订单后台', step, '--no-passkey');
  const staged = await edit('--stage-password');
  await open('/settings');
  const changing = await fill('shop', '订单后台', '--form', 'change');
  check('新密码先存为待启用，再填入改密表单', staged.status === 0 && changing.status === 0, staged.text + changing.text);
  await browser('click', '#go');
  await until('网站确认改密', async () => await read('document.querySelector("#done") !== null'));
  const committed = await edit('--commit-password');
  check('网站确认后启用新密码', committed.status === 0 && account.changes === 1 && account.password !== old, committed.text);
  await open('/login');
  await fill('shop', '订单后台');
  await browser('click', '#go');
  await until('用新密码登录', () => account.logins === 2);
  check('用保险库里的新密码重新登录成功', account.logins === 2);

  // OpenCLI keeps results for a while. None of them may contain a password.
  const { targetInfos } = await devtools('Target.getTargets');
  const worker = targetInfos.find((target) => target.type === 'service_worker' && target.url.includes(extensionID));
  const { sessionId } = await devtools('Target.attachToTarget', { targetId: worker.targetId, flatten: true });
  const stored = await devtools('Runtime.evaluate', {
    expression: 'Promise.all([chrome.storage.session.get(null), chrome.storage.local.get(null)]).then((all) => JSON.stringify(all))', awaitPromise: true, returnByValue: true,
  }, sessionId);
  const logs = JSON.stringify(await (await fetch(`http://127.0.0.1:${port}/logs`, { headers: { 'X-OpenCLI': '1' } })).json());
  const kept = stored.result.value + logs + daemonLog;
  check('OpenCLI 的扩展存储和日志里没有密码', stored.result.value.includes('opencli_command_journal') && ![old, account.password].some((value) => kept.includes(value)));
} catch (error) {
  check('流程完整执行', false, error.stack);
} finally {
  for (const child of children.reverse()) {
    child.kill();
    await Promise.race([new Promise((done) => child.once('exit', done)), new Promise((done) => setTimeout(done, 3000))]);
    if (child.exitCode === null && child.signalCode === null) child.kill('SIGKILL');
  }
  site.close();
  site.closeAllConnections();
  fs.rmSync(temp, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
}
console.log(`\n${failures ? `${failures} 项失败` : '全部通过'}，用时 ${((Date.now() - started) / 1000).toFixed(1)} 秒`);
process.exit(failures ? 1 : 0);
