import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import path from 'node:path';
import readline from 'node:readline';
import { spawn } from 'node:child_process';
import { createRequire } from 'node:module';

/// 猫源桥：把 bundle 起成 HTTP 服务，再用 stdin/stdout 的 JSON 协议转发
/// `config` 与 `/spider/...` 调用；服务只监听 127.0.0.1，端口由 Dart 侧分配。
///
/// 猫源 bundle 有两代，宿主都要支持：
///
/// **① 旧式 CatVodOpen**（如 `9280.kstore.vip/cat/index.js`）：
/// bundle 末尾是 `DTr() && Ott()` —— 只有 `DTr()` 为真才自启动 Fastify 服务，
/// 而 `DTr()` 的第三个条件是 `/index\.js$/.test(process.argv[1])`。
/// `process.argv[1]` 是**当前运行的脚本**，无法通过 import 改变；早先的 runner
/// 跑的是 catvod_runner.mjs，这个条件永远不成立，服务从未启动。
/// 旧代码另找出路，手动调了一个它以为的入口 `Rtt` —— 那其实是 bundle 内部的
/// deep-merge 工具（structuredClone 复制默认对象再合并），传进去的函数不能
/// 结构化克隆，直接 DataCloneError 崩掉。这就是「导入转圈后失败」的根因。
/// 现在的做法：把 bundle 落成 `<dataDir>/index/index.js` 并以**主脚本**启动它，
/// argv[1] 命中后 bundle 自己 listen；本进程只做协议 ↔ HTTP 转发。
///
/// **② 新式 CatPaw / panzy**（如 `raw.giteeusercontent.com/…/cat/index.js`）：
/// bundle 是 CJS，**导出 `{start, stop}` 但绝不自启动**（`start` 在 bundle 内
/// 没有任何调用点，`0&&(module.exports={start,stop})` 只是 esbuild 的导出标注）。
/// 宿主必须 `require()` 之后调用 `start()`；它只认 `DEV_HTTP_PORT` /
/// `DEV_HTTP_HOST`，**不读 `PORT`**。按旧契约跑它只会一直等不到服务。
/// 旧式 bundle 的入口带 top-level await，`require()` 会在解析阶段直接抛错、
/// 没有任何副作用，所以可以安全地先探测一次再决定走哪条路。

const scriptPath = path.resolve(process.argv[2] || '');
const dataDir = path.resolve(process.argv[3] || process.cwd());
const port = Number(process.env.PORT || 9988);

if (!scriptPath || !fs.existsSync(scriptPath)) {
  process.stderr.write('CatVod script not found\n');
  process.exit(2);
}
fs.mkdirSync(dataDir, { recursive: true });

// stdout 是协议通道：bundle 的任何 console 输出都改走 stderr，避免污染协议。
const toStderr =
  (level) =>
  (...args) =>
    process.stderr.write(
      '[' + level + '] ' + args.map((v) => String(v)).join(' ') + '\n',
    );
console.log = toStderr('log');
console.info = toStderr('info');
console.debug = toStderr('debug');
console.warn = toStderr('warn');
console.error = toStderr('error');

// bundle 用 NODE_PATH 作为数据目录根（db.json、cookie 等）。
process.env.NODE_PATH = dataDir;
// 新式 bundle 的监听端口 / 地址（它不读 PORT）。
process.env.DEV_HTTP_PORT = String(port);
process.env.DEV_HTTP_HOST = '127.0.0.1';
// MisaTV 自行处理弹幕。支持此选项的包无需在开放配置端口前先启动
// 附属的 vendor/danmu_api 服务，单文件订阅通常也不包含该目录。
process.env.SKIP_DANMU_API_BOOT ??= '1';

// 部分新式猫源 bundle 是「Dart 宿主定制版 CatPaw」：start() 里直接引用宿主
// 预先注入的两个全局，Node 单独加载时并不存在：
//   catServerFactory —— Fastify 的 serverFactory，默认用 node:http 创建服务器；
//   catDartServerPort() —— Dart 侧消息桥端口，桌面端没有该桥，返回 0 表示不启用。
// 不补齐时 start() 会抛 `catServerFactory is not defined`，导入直接失败。
// 部分 CatPaw 包固定调用 listen(0, ...)，并不读取 DEV_HTTP_PORT。
// 让宿主创建的主服务始终监听 Dart 预留的回环端口；不要改全局 HTTP 原型。
let primaryServer;
globalThis.catServerFactory = (handler) => {
  const server = http.createServer(handler);
  const listen = server.listen.bind(server);
  server.listen = (...args) => {
    primaryServer ??= server;
    const callback = args.at(-1);
    const options = {
      host: '127.0.0.1',
      port: server === primaryServer ? port : 0,
    };
    return typeof callback === 'function'
      ? listen(options, callback)
      : listen(options);
  };
  return server;
};
if (typeof globalThis.catDartServerPort !== 'function') {
  globalThis.catDartServerPort = () => 0;
}

let catpaw = null;
try {
  const mod = createRequire(import.meta.url)(scriptPath);
  if (mod && typeof mod.start === 'function') {
    catpaw = mod;
  } else {
    process.stderr.write(
      'CatVod bundle exports no start(); fallback to self-start mode\n',
    );
  }
} catch (_) {
  // 旧式 bundle（入口带 top-level await）无法 require：走子进程自启动。
}

let child = null;
let childExited = false;

if (!catpaw) {
  // bundle 是 esbuild 产物：内部用 require()，入口又有 top-level await。
  // 以 .js 作为主脚本跑会走 CJS 解析并报错，所以包一层 ESM 头部再落盘。
  const moduleDir = path.join(dataDir, 'index');
  fs.mkdirSync(moduleDir, { recursive: true });
  const entry = path.join(moduleDir, 'index.js');
  {
    const source = fs.readFileSync(scriptPath, 'utf8');
    const wrapped =
      'import { createRequire as __kniephosCreateRequire } from "node:module";\n' +
      'const require = __kniephosCreateRequire(import.meta.url);\n' +
      'const __filename = ' + JSON.stringify(entry) + ';\n' +
      'const __dirname = ' + JSON.stringify(moduleDir) + ';\n' +
      'globalThis.module = globalThis.module || { exports: {} };\n' +
      'globalThis.exports = globalThis.module.exports;\n' +
      source;
    fs.writeFileSync(entry, wrapped, 'utf8');
  }

  // 子进程继承 PORT / NODE_PATH：bundle 用 NODE_PATH 作为数据目录根。
  //
  // ★ 必须清掉 CATVOD_DISABLE_AUTOSTART。
  // 旧版宿主为「由宿主手动调入口」的旧契约传过这个变量；现在的实现完全依赖
  // bundle 自启动，变量留着，bundle 加载完就 exit(0)，服务永不 listen。
  const childEnv = { ...process.env, PORT: String(port), NODE_PATH: dataDir };
  delete childEnv.CATVOD_DISABLE_AUTOSTART;
  child = spawn(process.execPath, [entry], {
    cwd: moduleDir,
    env: childEnv,
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  // bundle 日志量很大，全部转到 stderr，避免污染 stdin/stdout 协议。
  child.stdout.on('data', (d) => process.stderr.write(d));
  child.stderr.on('data', (d) => process.stderr.write(d));
  child.on('exit', (code) => {
    childExited = true;
    process.stderr.write('CatVod bundle exited with code ' + code + '\n');
  });
} else {
  // fastify 的 pino logger 默认直接写 fd 1（stdout），会污染协议通道。
  // bundle 里 NODE_ENV 只出现在这一处 logger 开关上（实测唯一一处引用），
  // 设成 development 关掉日志；其余行为不受影响。
  process.env.NODE_ENV = 'development';
  try {
    // 新式 bundle 的 start(config) 会把宿主传入的配置挂到 fastify 实例上；
    // Dart 定制版 CatPaw 会读 config.color（未传时 /config 在运行期抛
    // `Cannot read properties of undefined (reading 'color')`）。
    // 桌面端没有宿主配置，传空对象即可让 bundle 走默认值。
    await catpaw.start({});
  } catch (error) {
    process.stderr.write(
      'CatVod start() failed: ' +
        (error && error.message ? error.message : String(error)) +
        '\n',
    );
    process.exit(4);
  }
}

async function waitForServer(timeoutMs = 90000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline && !childExited) {
    // 这里只检查端口。/config 可能要加载大量站点，不能在启动时重复调用，
    // 也不能把配置 HTTP 错误误判为服务尚未启动而重试 90 秒。
    const listening = await new Promise((resolve) => {
      const socket = net.createConnection({host: '127.0.0.1', port});
      const finish = (value) => {
        socket.destroy();
        resolve(value);
      };
      socket.once('connect', () => finish(true));
      socket.once('error', () => finish(false));
      socket.setTimeout(1000, () => finish(false));
    });
    if (listening) return true;
    await new Promise((r) => setTimeout(r, 250));
  }
  return false;
}

function send(message) {
  process.stdout.write(JSON.stringify(message) + '\n');
}

function shutdown(code = 0) {
  try {
    if (child) child.kill();
  } catch (_) {}
  if (catpaw && typeof catpaw.stop === 'function') {
    // 新式 bundle 要自己收尾（关 fastify / 本地代理），最多等 3 秒。
    const timer = setTimeout(() => process.exit(code), 3000);
    Promise.resolve()
      .then(() => catpaw.stop())
      .catch(() => {})
      .finally(() => {
        clearTimeout(timer);
        process.exit(code);
      });
    return;
  }
  process.exit(code);
}

const ready = await waitForServer();
if (!ready) {
  process.stderr.write('CatVod server did not start in time\n');
  shutdown(4);
}
send({ ready: true });

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on('line', async (line) => {
  let request;
  try {
    request = JSON.parse(line);
  } catch (_) {
    send({ id: null, ok: false, error: 'invalid JSON request' });
    return;
  }
  try {
    const op = String(request.op || '');
    if (op === 'close') {
      send({ id: request.id, ok: true });
      setTimeout(() => shutdown(0), 0);
      return;
    }
    let url;
    let init;
    if (op === 'config') {
      url = 'http://127.0.0.1:' + port + '/config';
      init = { method: 'GET' };
    } else if (op === 'invoke') {
      const target = String(request.path || '');
      if (!target.startsWith('/spider/')) {
        throw new Error('invalid spider path');
      }
      url = 'http://127.0.0.1:' + port + target;
      init = {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify(
          request.body && typeof request.body === 'object' ? request.body : {},
        ),
      };
    } else {
      throw new Error('unknown operation: ' + op);
    }
    let res = await fetch(url, init);
    if (op === 'config' && (res.status === 404 || res.status === 405)) {
      await res.body?.cancel();
      res = await fetch('http://127.0.0.1:' + port + '/full-config', init);
    }
    const body = await res.text();
    send({ id: request.id, ok: res.ok, status: res.status, body });
  } catch (error) {
    send({
      id: request && request.id,
      ok: false,
      error: error && error.message ? error.message : String(error),
    });
  }
});
rl.on('close', () => shutdown(0));
