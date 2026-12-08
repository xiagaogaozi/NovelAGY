import { spawn } from 'node:child_process';
import { existsSync, promises as fsPromises } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Response, SidecarApp } from 'sidecar_sdk';

const __dirname = dirname(fileURLToPath(import.meta.url));
const DEFAULT_SERVER_DIR = 'D:\\下载\\写小说\\NovelAGY\\server';
const PREFERRED_PORT = Number(process.env.NOVELAGY_PORT || 18765);

const app = new SidecarApp();
const NO_STORE_HEADERS = { 'Cache-Control': 'no-store, no-cache, must-revalidate' };

let bridgeProc = null;
let bridgePort = PREFERRED_PORT;
let lastStartError = '';
let manualStopped = false;

function resolveServerDir() {
  if (process.env.NOVELAGY_SERVER_DIR && existsSync(join(process.env.NOVELAGY_SERVER_DIR, 'main.py'))) {
    return process.env.NOVELAGY_SERVER_DIR;
  }
  const repoCandidate = join(__dirname, '..', '..', '..', 'server');
  if (existsSync(join(repoCandidate, 'main.py'))) {
    return repoCandidate;
  }
  return DEFAULT_SERVER_DIR;
}

async function fetchPairingInfoFromPort(port) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 1500);
  try {
    const res = await fetch(`http://127.0.0.1:${port}/api/local/pairing_info`, { signal: controller.signal });
    if (!res.ok) return null;
    return await res.json();
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

async function detectRunningServer() {
  for (let offset = 0; offset < 6; offset += 1) {
    const p = PREFERRED_PORT + offset;
    const info = await fetchPairingInfoFromPort(p);
    if (info && info.status === 'ok') {
      bridgePort = p;
      return info;
    }
  }
  return null;
}

async function startBridgeProcess() {
  const already = await detectRunningServer();
  if (already) return already;

  const serverDir = resolveServerDir();
  if (!existsSync(join(serverDir, 'main.py'))) {
    lastStartError = `未找到服务端目录: ${serverDir}`;
    return null;
  }

  manualStopped = false;
  lastStartError = '';

  if (!bridgeProc || bridgeProc.exitCode !== null) {
    bridgeProc = spawn('python', ['main.py', '--port', String(PREFERRED_PORT)], {
      cwd: serverDir,
      windowsHide: true,
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    bridgeProc.stderr?.on('data', (chunk) => {
      const text = String(chunk || '').trim();
      if (text.includes('ERROR:') || text.includes('Traceback')) {
        lastStartError = text.slice(0, 300);
      }
    });
    bridgeProc.on('exit', () => {
      bridgeProc = null;
    });
  }

  for (let i = 0; i < 20; i += 1) {
    await new Promise((r) => setTimeout(r, 300));
    const info = await detectRunningServer();
    if (info) return info;
  }
  return null;
}

async function stopBridgeProcess() {
  manualStopped = true;
  if (bridgeProc && bridgeProc.exitCode === null) {
    const proc = bridgeProc;
    bridgeProc = null;
    try {
      proc.kill('SIGTERM');
    } catch {
      // ignore
    }
    if (process.platform === 'win32' && proc.pid) {
      try {
        spawn('taskkill', ['/PID', String(proc.pid), '/T', '/F'], { windowsHide: true, stdio: 'ignore' });
      } catch {
        // ignore
      }
    }
  }
  // 若外部黑框启动了服务，也可继续在面板上指示是否仍在运行
  await new Promise((r) => setTimeout(r, 300));
}

function jsonResponse(obj, status = 200) {
  return new Response(JSON.stringify(obj), {
    status,
    contentType: 'application/json; charset=utf-8',
    headers: NO_STORE_HEADERS,
  });
}

app.api('/api/state', async () => {
  const info = await detectRunningServer();
  return jsonResponse({
    running: Boolean(info),
    managed_by_plugin: Boolean(bridgeProc && bridgeProc.exitCode === null),
    manual_stopped: manualStopped,
    last_error: lastStartError,
    info,
  });
}, 'GET');

app.api('/api/toggle', async (data) => {
  let enable = true;
  if (data && typeof data === 'object' && 'enable' in data) {
    enable = Boolean(data.enable);
  } else if (typeof data === 'string') {
    try {
      const parsed = JSON.parse(data);
      if ('enable' in parsed) enable = Boolean(parsed.enable);
    } catch {
      // ignore
    }
  }
  if (enable) {
    const info = await startBridgeProcess();
    return jsonResponse({
      running: Boolean(info),
      managed_by_plugin: Boolean(bridgeProc && bridgeProc.exitCode === null),
      last_error: lastStartError,
      info,
    });
  }
  await stopBridgeProcess();
  const still = await detectRunningServer();
  return jsonResponse({
    running: Boolean(still),
    managed_by_plugin: false,
    external_still_running: Boolean(still),
    last_error: lastStartError,
    info: still,
  });
}, 'POST');

app.page('/', async () => {
  const html = await fsPromises.readFile(join(__dirname, 'index.html'), 'utf8');
  return new Response(html, { contentType: 'text/html; charset=utf-8', headers: NO_STORE_HEADERS });
});

app.page('/app.js', async () => {
  const js = await fsPromises.readFile(join(__dirname, 'app.js'), 'utf8');
  return new Response(js, { contentType: 'application/javascript; charset=utf-8', headers: NO_STORE_HEADERS });
});

app.page('/styles.css', async () => {
  const css = await fsPromises.readFile(join(__dirname, 'styles.css'), 'utf8');
  return new Response(css, { contentType: 'text/css; charset=utf-8', headers: NO_STORE_HEADERS });
});

app.run();
