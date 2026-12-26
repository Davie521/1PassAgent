// Real Codex, real sandbox, real approval requests, real 1passagent. Only the model and the vault are stand-ins:
// a local server plays the model and answers with the next planned command. Codex gets its own home folder and
// settings, and every way out to the network is closed, so no account is used and nothing leaves this Mac.
//
//   CODEX=/path/to/codex  node Tests/CodexE2E/run.mjs
// Codex 0.167.0 needs TEST_CODE_MODE=1 for the isolated code-mode fixture.
import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import zlib from 'node:zlib';

const root = path.resolve(import.meta.dirname, '../..');
const products = fs.realpathSync(process.env.PRODUCTS || path.join(root, '.build/debug'));
const program = process.env.CODEX;
if (!program) throw new Error('请设置 CODEX。');
// Not in a temporary folder: sandboxed commands may write there, which is not true of a real home folder.
// Release builds ignore FakeOp. Never let a test proceed with one, even under a temporary HOME.
const probe = execFileSync(path.join(products, '1passagent'), ['__test-mode'], {
  encoding: 'utf8', env: { PATH: '/usr/bin:/bin' }, stdio: ['ignore', 'pipe', 'ignore'],
});
if (probe.trim() !== '1passagent-fakes-enabled' || !fs.existsSync(path.join(products, 'FakeOp'))) {
  throw new Error('测试只允许使用支持 FakeOp 的 Debug 构建。');
}
const temp = fs.mkdtempSync(path.join(root, '.build/codex-e2e-'));
const secret = 'dep-secret-9f8e7d6c';
const [plainModel, codeModel] = ['gpt-5.5', 'gpt-6.3-astra'];
const started = Date.now();
let failures = 0;
const check = (what, ok, detail = '') => {
  console.log(`${ok ? '通过' : '失败'}  ${what}${ok ? '' : `\n      ${detail}`}`);
  if (!ok) failures += 1;
};
const sleep = (ms) => new Promise((done) => setTimeout(done, ms));
const until = async (what, test, seconds = 25) => {
  for (const end = Date.now() + seconds * 1000; Date.now() < end; await sleep(50)) if (await test()) return;
  throw new Error(`没有等到：${what}`);
};
const lines = (file) => (fs.existsSync(file) ? fs.readFileSync(file, 'utf8').split('\n').filter(Boolean) : []);

// MARK: The model

const textOf = (output) => (typeof output === 'string' ? output : output.map((part) => part.text ?? '').join('\n'));
const resultsIn = (request) => request.input.filter((item) => item.type.endsWith('_call_output')).map((item) => textOf(item.output));

async function startModel() {
  const model = { steps: [], requests: [] };
  const server = http.createServer(async (request, response) => {
    const parts = [];
    for await (const part of request) parts.push(part);
    if (request.method !== 'POST' || !request.url.endsWith('/responses')) return response.writeHead(404).end('{}');
    const raw = Buffer.concat(parts);
    const body = JSON.parse(request.headers['content-encoding'] === 'zstd' ? zlib.zstdDecompressSync(raw) : raw);
    const id = String(model.requests.push(body));
    let step = model.steps.shift() ?? { say: '完成' };
    if (typeof step === 'function') step = step(resultsIn(body));
    const item = step.say ? { type: 'message', role: 'assistant', id, content: [{ type: 'output_text', text: step.say }] }
      : step.code ? { type: 'custom_tool_call', id, call_id: 'c' + id, name: 'exec', input: step.code }
        : { type: 'function_call', id, call_id: 'c' + id, name: step.tool, arguments: JSON.stringify(step.with) };
    const usage = { input_tokens: 1, input_tokens_details: null, output_tokens: 1, output_tokens_details: null, total_tokens: 2 };
    response.writeHead(200, { 'content-type': 'text/event-stream' });
    for (const event of [{ type: 'response.created', response: { id } }, { type: 'response.output_item.done', output_index: 0, item },
      { type: 'response.completed', response: { id, usage } }]) response.write(`event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`);
    response.end();
  });
  await new Promise((done) => server.listen(0, '127.0.0.1', done));
  return Object.assign(model, { port: server.address().port, close: () => server.close() });
}

// MARK: Codex, driven through the interface its desktop app and editor extension use

async function open(name) {
  const home = path.join(temp, name, 'home'), work = path.join(temp, name, 'work'), settings = path.join(temp, name, 'codex');
  const fake = path.join(home, 'fake');
  for (const folder of [path.join(fake, 'tokens'), path.join(home, 'bin'), work, settings]) fs.mkdirSync(folder, { recursive: true });
  fs.writeFileSync(path.join(fake, 'vault.json'), JSON.stringify([{
    id: 'deployapi00000000000000001', title: 'Deploy API', version: 3, category: 'API_CREDENTIAL', vault: { id: 'id-dev', name: 'Development' },
    fields: [{ id: 'credential', label: 'credential', type: 'CONCEALED', value: secret }],
  }]));
  fs.symlinkSync(path.join(products, '1passagent'), path.join(home, 'bin/1passagent'));
  fs.symlinkSync(process.execPath, path.join(home, 'bin/node')); // The npm package starts Codex through a script.
  fs.cpSync(path.join(root, 'skill/1passagent'), path.join(home, '.agents/skills/1passagent'), { recursive: true });
  fs.writeFileSync(path.join(settings, 'AGENTS.md'), '网站需要登录、程序需要密钥，或者要保存、更换密码时，使用 1passagent 技能。\n');
  const model = await startModel();
  fs.writeFileSync(path.join(settings, 'config.toml'), `model_provider = "local"
check_for_update_on_startup = false
[model_providers.local]
name = "local"
base_url = "http://127.0.0.1:${model.port}/v1"
wire_api = "responses"
[analytics]
enabled = false
[features]
${name === 'code' && process.env.TEST_CODE_MODE === '1' ? 'code_mode = true' : ''}
plugins = false
apps = false
`);
  const closed = 'http://127.0.0.1:9';
  const child = spawn(program, ['app-server'], {
    cwd: home, stdio: ['pipe', 'pipe', 'ignore'],
    env: {
      HOME: home, CODEX_HOME: settings, PATH: `${home}/bin:/usr/bin:/bin:/usr/sbin:/sbin`, LANG: 'en_US.UTF-8', TMPDIR: process.env.TMPDIR,
      HTTPS_PROXY: closed, HTTP_PROXY: closed, ALL_PROXY: closed, NO_PROXY: '127.0.0.1',
      ONEPASSAGENT_TEST_OP: path.join(products, 'FakeOp'), ONEPASSAGENT_TEST_KEYCHAIN: path.join(products, 'FakeOp'),
      ONEPASSAGENT_TEST_CARD: path.join(products, 'FakeCard'), ONEPASSAGENT_TEST_PORT: '1',
    },
  });
  const waiting = new Map(), notes = [], asked = [], seen = new Map();
  const box = { home, work, asked, model, decision: 'accept' };
  const send = (message) => child.stdin.write(JSON.stringify(message) + '\n');
  const call = (method, params) => new Promise((done, fail) => {
    waiting.set(waiting.size + 1, { done, fail });
    send({ id: waiting.size, method, params });
  });
  child.on('close', (code) => { for (const { fail } of waiting.values()) fail(new Error(`Codex 已退出，代码 ${code}`)); });
  let rest = '';
  child.stdout.on('data', (data) => {
    const received = (rest + data).split('\n');
    rest = received.pop();
    for (const message of received.filter(Boolean).map((line) => JSON.parse(line))) {
      if (message.method && message.id !== undefined) {
        asked.push(message.params);
        send({ id: message.id, result: { decision: box.decision } });
      } else if (message.method) notes.push(message);
      else if (message.error) waiting.get(message.id).fail(new Error(message.error.message));
      else waiting.get(message.id).done(message.result);
    }
  });
  await call('initialize', { clientInfo: { name: 'local-test', title: null, version: '1' }, capabilities: null });
  send({ method: 'initialized' });

  return Object.assign(box, {
    chat: async (name = plainModel) => (await call('thread/start', {
      cwd: work, model: name, approvalPolicy: 'on-request', approvalsReviewer: 'user', sandbox: 'workspace-write',
    })).thread.id,
    /// Sends one user message and returns what the model got back from this message's commands.
    async say(threadId, text, steps, interruptWhen) {
      const first = model.requests.length, before = seen.get(threadId) ?? 0;
      model.steps = steps;
      const { turn } = await call('turn/start', { threadId, input: [{ type: 'text', text, text_elements: [] }] });
      const ended = () => notes.find((note) => note.method === 'turn/completed' && note.params.turn.id === turn.id);
      if (interruptWhen) {
        await until('可以打断', interruptWhen);
        await sleep(1000);
        await call('turn/interrupt', { threadId, turnId: turn.id });
      }
      await until('对话回合结束', ended, 60);
      const requests = model.requests.slice(first), all = resultsIn(requests.at(-1));
      seen.set(threadId, all.length);
      return { status: ended().params.turn.status, requests, results: all.slice(before) };
    },
    plan: (text) => fs.writeFileSync(path.join(fake, 'plan'), text),
    release: () => fs.writeFileSync(path.join(fake, 'release'), ''),
    calls: () => lines(path.join(fake, 'calls.jsonl')).map((line) => JSON.parse(line)),
    runs: () => lines(path.join(home, 'ran')).length,
    processes() {
      const folder = path.join(home, '.1passagent/tasks');
      const ids = fs.existsSync(folder) ? fs.readdirSync(folder).map((file) => file.replace('.json', '')) : [];
      let all = '';
      try { all = execFileSync('/usr/bin/pgrep', ['-fl', '__broker'], { encoding: 'utf8' }); } catch { /* none at all */ }
      return all.split('\n').filter((line) => ids.some((id) => line.includes(id)));
    },
    async close() {
      child.stdin.end();
      await until('Codex 退出', () => child.exitCode !== null || child.signalCode !== null, 10).catch(() => child.kill('SIGKILL'));
      model.close();
    },
  });
}

const outside = { sandbox_permissions: 'require_escalated', justification: '在沙箱外运行 1passagent，读取部署令牌？' };
const command = (cmd, more = outside) => ({ tool: 'exec_command', with: { cmd, ...more } });
const read = (options = '--reason "读取部署令牌，用于检查测试环境"') => `1passagent exec ${options} --env "T=op://Development/Deploy API/credential" `
  + `-- /bin/sh -c 'echo got \${#T} $T; echo >> "$HOME/ran"'`;
const waitOn = (seconds) => (results) => ({
  tool: 'write_stdin', with: { session_id: Number(/session ID (\d+)/i.exec(results.at(-1))?.[1]), chars: '', yield_time_ms: seconds * 1000 },
});
const delivered = `got ${secret.length} [已隐藏]`;

// MARK: Situations. Each has its own home folder and its own Codex, so they can run at the same time.

const situations = {
  async 沙箱与许可() {
    const box = await open('approval'), chat = await box.chat();
    const inside = await box.say(chat, '$1passagent 检查测试环境', [command(read(), {}), command('1passagent fill --session s --site https://shop.example.com --check', {})]);
    const context = JSON.stringify(inside.requests[0].input);
    check('Codex 能发现技能，点名后读到完整说明', context.includes('1passagent/SKILL.md') && context.includes('停止就是停止'));
    check('写进 AGENTS.md 的提示会进入对话', context.includes('使用 1passagent 技能'));
    check('在沙箱里直接说明原因，没有访问 1Password', inside.results.length === 2 && inside.results.every((text) => text.includes('code 69') && text.includes('沙箱（sandbox）'))
      && box.calls().length === 0, inside.results.join('\n'));
    box.decision = 'decline';
    await box.say(chat, '再试', [command(read())]);
    check('用户在 Codex 里不同意时什么都不运行', box.asked.length === 1 && box.calls().length === 0 && box.runs() === 0);
    box.decision = 'accept';
    const agreed = await box.say(chat, '可以', [command(read())]);
    check('同意后在沙箱外完成，结果已隐藏', agreed.results[0]?.includes(delivered) && box.calls().length === 1, agreed.results.join('\n'));
    await until('任务进程退出', () => box.processes().length === 0, 5);
    await box.close();
  },

  async 一个任务多次读取() {
    const box = await open('task'), chat = await box.chat();
    const begun = await box.say(chat, '开始', [command('1passagent task begin --reason "连续读取部署令牌，用于检查测试环境" --vault Development --program /bin/sh --json')]);
    const task = /"task" : "(\w+)"/.exec(begun.results[0])?.[1];
    const both = await box.say(chat, '读两次', [command(read(`--task ${task}`)), command(read(`--task ${task}`))]);
    const calls = box.calls();
    check('两条命令共用一个任务进程和终端', both.results.filter((text) => text.includes(delivered)).length === 2 && calls.length === 2
      && new Set(calls.map((call) => call.terminal + call.session)).size === 1 && box.processes().length === 1, JSON.stringify(calls));
    await box.say(chat, '结束', [command(`1passagent task end --task ${task}`)]);
    await until('任务进程退出', () => box.processes().length === 0, 5);
    check('结束后没有残留进程', true);
    await box.close();
  },

  async 拒绝() {
    const box = await open('refusal'), chat = await box.chat();
    box.plan('deny allow');
    const refused = await box.say(chat, '读取', [command(read()), command(read())]);
    check('在 1Password 里拒绝后，同一对话再次请求被拦下', refused.results.length === 2 && refused.results.every((text) => text.includes('code 77'))
      && box.calls().length === 1, refused.results.join('\n'));
    const other = await box.say(await box.chat(), '读取', [command(read())]);
    check('另一个对话不受影响', other.results.at(-1)?.includes(delivered), other.results.join('\n'));
    await box.close();
  },

  async 等待指纹() {
    const box = await open('slow'), chat = await box.chat();
    box.plan('hold-allow');
    setTimeout(box.release, 12_000);
    const turn = await box.say(chat, '读取', [command(read()), waitOn(60)]);
    check('超过 Codex 的首次等待时间后，继续等同一条命令就能拿到结果', turn.results[0]?.includes('session ID') && turn.results[1]?.includes(delivered)
      && box.calls().length === 1, turn.results.join('\n'));
    await box.close();
  },

  async 用户打断() {
    const box = await open('interrupt'), chat = await box.chat();
    box.plan('hold-allow');
    const turn = await box.say(chat, '读取', [command(read())], () => box.calls().length === 1);
    await sleep(1000);
    const stillWaiting = box.processes().length === 1;
    const next = await box.say(chat, '先别弄了', [command('1passagent status --json', {}), (results) => command(`1passagent task stop --task ${/"task" : "(\w+)"/.exec(results.at(-1))?.[1]}`)]);
    await until('任务进程退出', () => box.processes().length === 0, 8);
    box.release();
    await sleep(1000);
    check('打断对话后，按技能说明停止任务，授权请求撤回，程序不会运行', turn.status === 'interrupted' && next.results.at(-1)?.includes('任务已停止') && box.runs() === 0,
      `${turn.status} ${next.results.join('\n')} 运行 ${box.runs()} 次`);
    console.log(`      （打断后命令${stillWaiting ? '仍在后台等待，这是 Codex 的行为' : '已被 Codex 结束'}）`);
    await box.close();
  },

  async 代码模式() {
    const box = await open('code'), chat = await box.chat(codeModel);
    box.plan('hold-allow');
    setTimeout(box.release, 11_000);
    const turn = await box.say(chat, '读取', [{ code: `let r = await tools.exec_command(${JSON.stringify({ cmd: read(), ...outside })});
      while (r.session_id) r = await tools.write_stdin({ session_id: r.session_id, chars: '', yield_time_ms: 30000 }); text(r.output);` }]);
    check('用代码调用命令的模型同样可用', turn.results.at(-1)?.includes(delivered) && box.asked.length === 1 && box.calls().length === 1, turn.results.join('\n'));
    await box.close();
  },
};

setTimeout(() => { console.log('失败  90 秒内没有完成'); process.exit(1); }, 90_000).unref();
const results = await Promise.allSettled(Object.entries(situations).map(async ([name, run]) => {
  try { await run(); } catch (error) { check(name, false, error.stack); }
}));
let files = 0;
const leaks = fs.readdirSync(temp, { recursive: true }).filter((file) => {
  const full = path.join(temp, file);
  if (file.endsWith('fake/vault.json') || !fs.statSync(full, { throwIfNoEntry: false })?.isFile()) return false;
  files += 1;
  return fs.readFileSync(full).includes(secret);
});
check(`Codex 和本工具留下的 ${files} 个文件里没有密钥`, results.length > 0 && files > 0 && leaks.length === 0, leaks.join('\n'));
// Even this creates a settings folder, so it must not see the real home folder either.
const version = execFileSync(program, ['--version'], { encoding: 'utf8', env: { PATH: `${path.dirname(process.execPath)}:/usr/bin:/bin`, HOME: temp, CODEX_HOME: temp } }).trim();
fs.rmSync(temp, { recursive: true, force: true });
console.log(`\n${failures ? `${failures} 项失败` : '全部通过'}，${version}，用时 ${Math.round((Date.now() - started) / 1000)} 秒`);
process.exit(failures ? 1 : 0);
