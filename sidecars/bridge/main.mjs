import { spawn } from 'node:child_process';
import { existsSync, mkdirSync, promises as fsPromises, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Response, SidecarApp } from 'sidecar_sdk';

const __dirname = dirname(fileURLToPath(import.meta.url));
// 插件根目录即仓库根目录（<plugin-root>/sidecars/bridge/main.mjs）
const PLUGIN_ROOT = join(__dirname, '..', '..');
const PREFERRED_PORT = Number(process.env.NOVELAGY_PORT || 18765);

const app = new SidecarApp();
const NO_STORE_HEADERS = { 'Cache-Control': 'no-store, no-cache, must-revalidate' };

let bridgeProc = null;
let bridgePort = PREFERRED_PORT;
let lastStartError = '';
let manualStopped = false;
let stderrTail = '';
let isUpdating = false;

function resolveServerDir() {
  if (process.env.NOVELAGY_SERVER_DIR && existsSync(join(process.env.NOVELAGY_SERVER_DIR, 'main.py'))) {
    return process.env.NOVELAGY_SERVER_DIR;
  }
  return join(PLUGIN_ROOT, 'server');
}

function resolveNovelsDir() {
  if (process.env.NOVELAGY_ROOT) {
    return process.env.NOVELAGY_ROOT;
  }
  return join(PLUGIN_ROOT, 'novels');
}

function resolvePythonBin() {
  if (process.env.NOVELAGY_PYTHON) {
    return process.env.NOVELAGY_PYTHON;
  }
  const serverDir = resolveServerDir();
  const venvPy = process.platform === 'win32'
    ? join(serverDir, '.venv', 'Scripts', 'python.exe')
    : join(serverDir, '.venv', 'bin', 'python');
  if (existsSync(venvPy)) {
    return venvPy;
  }
  return process.platform === 'win32' ? 'python' : 'python3';
}

function execCommand(cmd, args, cwd, timeoutMs = 45000) {
  return new Promise((resolve) => {
    const proc = spawn(cmd, args, {
      cwd,
      windowsHide: true,
      env: {
        ...process.env,
        GODEBUG: 'tlsmlkem=0',
        PYTHONIOENCODING: 'utf-8',
        PYTHONUTF8: '1',
      },
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let stdout = '';
    let stderr = '';
    let settled = false;
    const finish = (code) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve({ code, stdout: stdout.trim(), stderr: stderr.trim() });
    };
    const timer = setTimeout(() => {
      try {
        proc.kill('SIGTERM');
      } catch {
        // ignore
      }
      finish(-1);
    }, timeoutMs);

    proc.stdout?.on('data', (c) => {
      stdout += Buffer.isBuffer(c) ? c.toString('utf8') : String(c || '');
    });
    proc.stderr?.on('data', (c) => {
      stderr += Buffer.isBuffer(c) ? c.toString('utf8') : String(c || '');
    });
    proc.on('error', (err) => {
      stderr = `${stderr}\n${err?.message || String(err)}`.trim();
      finish(-1);
    });
    proc.on('exit', (code) => finish(code ?? 0));
  });
}

async function getVersionInfo() {
  let manifestVersion = '1.0.0';
  try {
    const raw = readFileSync(join(PLUGIN_ROOT, 'plugin.json'), 'utf8');
    manifestVersion = JSON.parse(raw).version || manifestVersion;
  } catch {
    // ignore
  }
  const isGitRepo = existsSync(join(PLUGIN_ROOT, '.git'));
  if (!isGitRepo) {
    return { version: manifestVersion, commit: '', tag: '', is_git_repo: false };
  }
  const [commitRes, tagRes] = await Promise.all([
    execCommand('git', ['rev-parse', '--short', 'HEAD'], PLUGIN_ROOT, 5000),
    execCommand('git', ['describe', '--tags', '--abbrev=0'], PLUGIN_ROOT, 5000),
  ]);
  return {
    version: manifestVersion,
    commit: commitRes.code === 0 ? commitRes.stdout : '',
    tag: tagRes.code === 0 ? tagRes.stdout : '',
    is_git_repo: true,
  };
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

async function startBridgeProcess() {
  const already = await detectRunningServer();
  if (already) return already;

  const serverDir = resolveServerDir();
  const novelsDir = resolveNovelsDir();
  if (!existsSync(join(serverDir, 'main.py'))) {
    lastStartError = `未找到服务端目录: ${serverDir}`;
    return null;
  }
  try {
    mkdirSync(novelsDir, { recursive: true });
  } catch {
    // ignore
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

  const pyBin = resolvePythonBin();
  const proc = spawn(pyBin, ['main.py', '--port', String(PREFERRED_PORT), '--root', novelsDir, '--no-qr'], {
    cwd: serverDir,
    windowsHide: true,
    env: {
      ...process.env,
      NOVELAGY_ROOT: novelsDir,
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
    lastStartError = `无法启动 Python 服务 (${pyBin}): ${err?.message || String(err)}`;
    if (bridgeProc === proc) bridgeProc = null;
  });
  proc.on('exit', (code) => {
    const requestedSelfRestart = code === 75 && !manualStopped;
    if (code && code !== 0 && code !== 75 && !manualStopped && !lastStartError) {
      lastStartError = stderrTail.slice(-400) || `服务异常退出 (code ${code})`;
    }
    if (bridgeProc === proc) bridgeProc = null;
    if (requestedSelfRestart) {
      setTimeout(() => {
        if (!manualStopped && !bridgeProc) {
          void startBridgeProcess();
        }
      }, 500);
    }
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

async function performPluginUpdate() {
  if (isUpdating) {
    return { ok: false, updated: false, message: '正在检查更新，请稍候...' };
  }
  if (!existsSync(join(PLUGIN_ROOT, '.git'))) {
    return {
      ok: false,
      updated: false,
      message: '当前插件目录不是 Git 仓库，请通过 git clone 安装以启用一键更新。',
    };
  }

  isUpdating = true;
  try {
    const beforeCommit = (await execCommand('git', ['rev-parse', '--short', 'HEAD'], PLUGIN_ROOT, 5000)).stdout;
    const beforeHeadFull = (await execCommand('git', ['rev-parse', 'HEAD'], PLUGIN_ROOT, 5000)).stdout;

    // 带 TLS 重试的 git fetch
    let fetchRes = await execCommand('git', ['fetch', 'origin', '--tags'], PLUGIN_ROOT, 30000);
    if (fetchRes.code !== 0) {
      fetchRes = await execCommand('git', ['fetch', 'origin', '--tags'], PLUGIN_ROOT, 30000);
    }
    if (fetchRes.code !== 0) {
      return {
        ok: false,
        updated: false,
        message: `拉取远程更新失败：${fetchRes.stderr || '请检查网络连接'}`,
        version: await getVersionInfo(),
      };
    }

    const upstreamRes = await execCommand(
      'git',
      ['rev-parse', '--abbrev-ref', '--symbolic-full-name', '@{u}'],
      PLUGIN_ROOT,
      5000,
    );
    const targetRef = upstreamRes.code === 0 && upstreamRes.stdout ? upstreamRes.stdout : 'origin/main';
    const remoteHead = (await execCommand('git', ['rev-parse', targetRef], PLUGIN_ROOT, 5000)).stdout;

    if (beforeHeadFull && remoteHead && beforeHeadFull === remoteHead) {
      const ver = await getVersionInfo();
      return {
        ok: true,
        updated: false,
        message: `当前已是最新版本 (${ver.tag || ver.version}${ver.commit ? ` · ${ver.commit}` : ''})`,
        version: ver,
      };
    }

    const diffRes = await execCommand('git', ['diff', '--name-only', `${beforeHeadFull}..${remoteHead}`], PLUGIN_ROOT, 8000);
    const changedFiles = diffRes.code === 0 ? diffRes.stdout.split(/\r?\n/).filter(Boolean) : [];

    const pullRes = await execCommand('git', ['pull', '--ff-only'], PLUGIN_ROOT, 30000);
    if (pullRes.code !== 0) {
      return {
        ok: false,
        updated: false,
        message: `更新失败（可能存在本地代码改动冲突）：${pullRes.stderr || pullRes.stdout}`,
        version: await getVersionInfo(),
      };
    }

    // 若依赖清单变化，自动安装最新 Python 依赖
    if (changedFiles.includes('server/requirements.txt')) {
      const pyBin = resolvePythonBin();
      await execCommand(pyBin, ['-m', 'pip', 'install', '-r', join(resolveServerDir(), 'requirements.txt')], PLUGIN_ROOT, 120000);
    }

    // 若桥接服务正在运行且服务端代码有更新，自动重启桥接服务使其立即生效
    let restarted = false;
    const wasRunning = Boolean(await detectRunningServer());
    if (wasRunning && changedFiles.some((f) => f.startsWith('server/'))) {
      await stopBridgeProcess();
      const started = await startBridgeProcess();
      restarted = Boolean(started);
    }

    const ver = await getVersionInfo();
    const uiChanged = changedFiles.some((f) => f.startsWith('sidecars/bridge/') || f === 'plugin.json');
    const mainMjsChanged = changedFiles.includes('sidecars/bridge/main.mjs');

    let note = `已更新至最新版 (${beforeCommit} → ${ver.commit || 'latest'})`;
    if (restarted) note += '，已自动重启桥接服务';
    if (mainMjsChanged) {
      note += '；核心插件脚本有更新，建议在 Plugins 页重新开关一次 NovelAGY 完成重载';
    } else if (uiChanged) {
      note += '，正在刷新面板';
    }

    return {
      ok: true,
      updated: true,
      restarted,
      ui_reload: uiChanged && !mainMjsChanged,
      message: note,
      version: ver,
    };
  } finally {
    isUpdating = false;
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
  const [info, version] = await Promise.all([detectRunningServer(), getVersionInfo()]);
  return jsonResponse({
    running: Boolean(info),
    managed_by_plugin: Boolean(bridgeProc && bridgeProc.exitCode === null),
    manual_stopped: manualStopped,
    last_error: lastStartError,
    novels_dir: resolveNovelsDir(),
    version,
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
  const version = await getVersionInfo();
  if (enable) {
    const info = await startBridgeProcess();
    return jsonResponse({
      running: Boolean(info),
      managed_by_plugin: Boolean(bridgeProc && bridgeProc.exitCode === null),
      last_error: lastStartError,
      novels_dir: resolveNovelsDir(),
      version,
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
    novels_dir: resolveNovelsDir(),
    version,
    info: still,
  });
}, 'POST');

app.api('/api/update', async () => {
  const result = await performPluginUpdate();
  return jsonResponse(result, result.ok ? 200 : 500);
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
