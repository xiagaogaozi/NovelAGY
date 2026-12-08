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
let stderrTail = '';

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
  const timer = setTimeout(() => controller.abort(), 800);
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
  const ports = Array.from({ length: 6 }, (_, i) => PREFERRED_PORT + i);
  const results = await Promise.all(
    ports.map(async (p) => {
      const info = await fetchPairingInfoFromPort(p);
      return info && info.status === 'ok' ? { port: p, info } : null;
    }),
  );
  const hit = results.find(Boolean);
  if (hit) {
    bridgePort = hit.port;
    return hit.info;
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
  stderrTail = '';

  // 若先前拉起的子进程仍在但 HTTP 已无响应（僵死），先清理再重启，避免开关弹回关闭
  if (bridgeProc && bridgeProc.exitCode === null) {
    const staleProc = bridgeProc;
    bridgeProc = null;
    killPidTree(staleProc.pid);
    await new Promise((r) => setTimeout(r, 250));
  }

  const proc = spawn('python', ['main.py', '--port', String(PREFERRED_PORT), '--no-qr'], {
    cwd: serverDir,
    windowsHide: true,
    env: {
      ...process.env,
      PYTHONIOENCODING: 'utf-8',
      PYTHONUTF8: '1',
    },
    // stdout 必须设为 ignore，避免 Windows 64KB 匿名管道无人消费写满导致 Python 主线程永久死锁
    stdio: ['ignore', 'ignore', 'pipe'],
  });
  bridgeProc = proc;
  proc.stderr?.on('data', (chunk) => {
    const text = Buffer.isBuffer(chunk) ? chunk.toString('utf8') : String(chunk || '');
    if (!text.trim()) return;
    stderrTail = `${stderrTail}\n${text}`.trim().slice(-1200);
    if (stderrTail.includes('Traceback') || stderrTail.includes('ERROR:') || stderrTail.includes('Error')) {
      lastStartError = stderrTail.slice(-400);
    }
  });
  proc.on('error', (err) => {
    lastStartError = `无法启动 Python 服务: ${err?.message || String(err)}`;
    if (bridgeProc === proc) bridgeProc = null;
  });
  proc.on('exit', (code) => {
    if (code && code !== 0 && !manualStopped && !lastStartError) {
      lastStartError = stderrTail.slice(-400) || `服务异常退出 (code ${code})`;
    }
    if (bridgeProc === proc) bridgeProc = null;
  });

  for (let i = 0; i < 30; i += 1) {
    await new Promise((r) => setTimeout(r, 250));
    const info = await detectRunningServer();
    if (info) {
      lastStartError = '';
      return info;
    }
    if (!bridgeProc) {
      break;
    }
  }
  return null;
}

async function requestLocalShutdown(port) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 1500);
  try {
    const res = await fetch(`http://127.0.0.1:${port}/api/local/shutdown`, {
      method: 'POST',
      signal: controller.signal,
    });
    return res.ok;
  } catch {
    return false;
  } finally {
    clearTimeout(timer);
  }
}

function killPidTree(pid) {
  if (!pid) return;
  if (process.platform === 'win32') {
    try {
      spawn('taskkill', ['/PID', String(pid), '/T', '/F'], { windowsHide: true, stdio: 'ignore' });
    } catch {
      // ignore
    }
  } else {
    try {
      process.kill(Number(pid), 'SIGTERM');
    } catch {
      // ignore
    }
  }
}

async function stopBridgeProcess() {
  manualStopped = true;
  const info = await detectRunningServer();
  const knownPid = (bridgeProc && bridgeProc.exitCode === null ? bridgeProc.pid : null) || info?.pid || null;

  if (info) {
    await requestLocalShutdown(bridgePort);
    for (let i = 0; i < 8; i += 1) {
      await new Promise((r) => setTimeout(r, 150));
      const alive = await fetchPairingInfoFromPort(bridgePort);
      if (!alive) {
        bridgeProc = null;
        return;
      }
    }
  }

  if (bridgeProc && bridgeProc.exitCode === null) {
    const proc = bridgeProc;
    bridgeProc = null;
    try {
      proc.kill('SIGTERM');
    } catch {
      // ignore
    }
    killPidTree(proc.pid);
  } else if (knownPid) {
    killPidTree(knownPid);
  } else if (info && process.platform === 'win32') {
    // 兼容极早期未暴露 pid / shutdown 的旧版 python main.py 进程
    try {
      const psCmd = `Get-NetTCPConnection -LocalPort ${bridgePort} -State Listen -ErrorAction SilentlyContinue | ForEach-Object { $p = Get-CimInstance Win32_Process -Filter "ProcessId=$($_.OwningProcess)"; if ($p.CommandLine -like '*main.py*') { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue } }`;
      spawn('powershell', ['-NoProfile', '-WindowStyle', 'Hidden', '-Command', psCmd], {
        windowsHide: true,
        stdio: 'ignore',
      });
    } catch {
      // ignore
    }
  }

  for (let i = 0; i < 10; i += 1) {
    await new Promise((r) => setTimeout(r, 150));
    const alive = await fetchPairingInfoFromPort(bridgePort);
    if (!alive) break;
  }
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
