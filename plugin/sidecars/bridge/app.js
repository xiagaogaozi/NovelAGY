const toggleEl = document.getElementById('toggle-switch');
const statusEl = document.getElementById('status-text');
const qrCard = document.getElementById('qr-card');
const offCard = document.getElementById('off-card');
const qrBox = document.getElementById('qr-box');
const errorBanner = document.getElementById('error-banner');
const metaUrl = document.getElementById('meta-url');
const metaToken = document.getElementById('meta-token');
const metaRoot = document.getElementById('meta-root');
const metaStats = document.getElementById('meta-stats');

let isToggling = false;

function renderState(data) {
  const running = Boolean(data?.running);
  if (!isToggling) {
    toggleEl.checked = running;
  }

  if (data?.last_error) {
    errorBanner.textContent = data.last_error;
    errorBanner.classList.remove('hidden');
  } else {
    errorBanner.classList.add('hidden');
  }

  if (running && data.info) {
    const info = data.info;
    const p = info.pairing || {};
    statusEl.textContent = data.managed_by_plugin ? '服务运行中（插件托管）' : '服务运行中（外部进程）';
    statusEl.classList.add('online');
    qrCard.classList.remove('hidden');
    offCard.classList.add('hidden');
    if (info.qr_svg) {
      qrBox.innerHTML = info.qr_svg;
    }
    metaUrl.textContent = `http://${p.host || '127.0.0.1'}:${p.port || 18765}`;
    metaToken.textContent = p.token || '-';
    metaRoot.textContent = info.novels_root || '-';
    metaStats.textContent = `${info.online_clients ?? 0} 台在线 / ${info.active_tasks ?? 0} 任务运行中`;
  } else {
    statusEl.textContent = '服务未开启';
    statusEl.classList.remove('online');
    qrCard.classList.add('hidden');
    offCard.classList.remove('hidden');
  }
}

async function refreshState() {
  try {
    const res = await fetch('/api/state', { cache: 'no-store' });
    if (res.ok) {
      renderState(await res.json());
    }
  } catch {
    // ignore transient poll error
  }
}

toggleEl.addEventListener('change', async () => {
  const target = toggleEl.checked;
  isToggling = true;
  statusEl.textContent = target ? '正在启动 NovelAGY 服务...' : '正在停止服务...';
  try {
    const res = await fetch('/api/toggle', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ enable: target }),
    });
    if (res.ok) {
      const data = await res.json();
      isToggling = false;
      renderState(data);
      if (!target && data.external_still_running) {
        errorBanner.textContent = '检测到外部手动打开的 start.bat 黑框仍在运行，请手动关闭黑框窗口。';
        errorBanner.classList.remove('hidden');
      }
      return;
    }
  } catch (err) {
    errorBanner.textContent = String(err);
    errorBanner.classList.remove('hidden');
  } finally {
    isToggling = false;
  }
  await refreshState();
});

refreshState();
setInterval(refreshState, 3000);
