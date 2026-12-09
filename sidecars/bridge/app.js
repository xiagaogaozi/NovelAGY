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
const versionText = document.getElementById('version-text');
const updateBtn = document.getElementById('update-btn');
const updateBanner = document.getElementById('update-banner');

let isToggling = false;
let isUpdating = false;

function formatVersion(ver) {
  if (!ver) return '-';
  const label = ver.tag || `v${ver.version || '1.0.0'}`;
  return ver.commit ? `${label} (${ver.commit})` : label;
}

function renderState(data) {
  const running = Boolean(data?.running);
  if (!isToggling) {
    toggleEl.checked = running;
  }

  if (data?.version) {
    versionText.textContent = formatVersion(data.version);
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
    statusEl.textContent = data.managed_by_plugin ? '服务运行中（插件托管）' : '服务运行中';
    statusEl.classList.add('online');
    qrCard.classList.remove('hidden');
    offCard.classList.add('hidden');
    if (info.qr_svg) {
      qrBox.innerHTML = info.qr_svg;
    }
    const scheme = p.scheme || 'http';
    const port = p.port || (scheme === 'https' ? 443 : 18765);
    const portSuffix = (scheme === 'https' && port === 443) || (scheme === 'http' && port === 80) ? '' : `:${port}`;
    const basePath = p.base_path || '';
    metaUrl.textContent = `${scheme}://${p.host || '127.0.0.1'}${portSuffix}${basePath}`;
    metaToken.textContent = p.token || '-';
    metaRoot.textContent = info.novels_root || data.novels_dir || '-';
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
        errorBanner.textContent = '检测到外部 Bridge 进程仍在占用端口，请手动停止对应进程。';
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

updateBtn.addEventListener('click', async () => {
  if (isUpdating) return;
  isUpdating = true;
  updateBtn.disabled = true;
  updateBtn.textContent = '更新中...';
  updateBanner.className = 'update-banner';
  updateBanner.textContent = '正在从 GitHub 检查最新版本...';
  updateBanner.classList.remove('hidden');

  try {
    const res = await fetch('/api/update', { method: 'POST' });
    const data = await res.json();
    if (data?.version) {
      versionText.textContent = formatVersion(data.version);
    }
    updateBanner.textContent = data?.message || (data?.ok ? '更新完成' : '更新失败');
    updateBanner.className = `update-banner ${data?.ok ? 'ok' : 'err'}`;
    if (data?.ui_reload) {
      setTimeout(() => window.location.reload(), 1200);
    } else {
      await refreshState();
    }
  } catch (err) {
    updateBanner.textContent = `检查更新失败：${String(err)}`;
    updateBanner.className = 'update-banner err';
  } finally {
    isUpdating = false;
    updateBtn.disabled = false;
    updateBtn.textContent = '检查更新';
  }
});

refreshState();
setInterval(refreshState, 3000);
