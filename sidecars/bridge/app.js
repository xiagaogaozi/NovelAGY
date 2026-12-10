const $ = (id) => document.getElementById(id);
const [toggleEl, statusEl, qrCard, offCard, qrBox, errorBanner, metaUrl, metaToken, metaRoot, metaStats, versionText, updateBtn, updateBanner] =
  ['toggle-switch', 'status-text', 'qr-card', 'off-card', 'qr-box', 'error-banner', 'meta-url', 'meta-token', 'meta-root', 'meta-stats', 'version-text', 'update-btn', 'update-banner'].map($);

let isToggling = false;
let isUpdating = false;

const formatVersion = (v) => (!v ? '-' : `${v.tag || `v${v.version || '1.0.0'}`}${v.commit ? ` (${v.commit})` : ''}`);
const showErr = (msg) => { errorBanner.textContent = msg || ''; errorBanner.classList.toggle('hidden', !msg); };

function renderState(data) {
  const running = Boolean(data?.running);
  if (!isToggling) toggleEl.checked = running;
  if (data?.version) versionText.textContent = formatVersion(data.version);
  showErr(data?.last_error);

  const online = running && data.info;
  statusEl.textContent = online ? (data.managed_by_plugin ? '服务运行中（插件托管）' : '服务运行中') : '服务未开启';
  statusEl.classList.toggle('online', Boolean(online));
  qrCard.classList.toggle('hidden', !online);
  offCard.classList.toggle('hidden', Boolean(online));
  if (!online) return;

  const { info } = data;
  const p = info.pairing || {};
  if (info.qr_svg) qrBox.innerHTML = info.qr_svg;
  const scheme = p.scheme || 'http';
  const port = p.port || (scheme === 'https' ? 443 : 18765);
  const portSuffix = (scheme === 'https' && port === 443) || (scheme === 'http' && port === 80) ? '' : `:${port}`;
  metaUrl.textContent = `${scheme}://${p.host || '127.0.0.1'}${portSuffix}${p.base_path || ''}`;
  metaToken.textContent = p.token || '-';
  metaRoot.textContent = info.novels_root || data.novels_dir || '-';
  metaStats.textContent = `${info.online_clients ?? 0} 台在线 / ${info.active_tasks ?? 0} 任务运行中`;
}

async function refreshState() {
  try {
    const res = await fetch('/api/state', { cache: 'no-store' });
    if (res.ok) renderState(await res.json());
  } catch { /* ignore transient poll error */ }
}

toggleEl.addEventListener('change', async () => {
  const target = toggleEl.checked;
  isToggling = true;
  statusEl.textContent = target ? '正在启动 NovelAGY 服务...' : '正在停止服务...';
  try {
    const res = await fetch('/api/toggle', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ enable: target }) });
    if (res.ok) {
      const data = await res.json();
      isToggling = false;
      renderState(data);
      if (!target && data.external_still_running) showErr('检测到外部 Bridge 进程仍在占用端口，请手动停止对应进程。');
      return;
    }
  } catch (err) {
    showErr(String(err));
  } finally {
    isToggling = false;
  }
  await refreshState();
});

updateBtn.addEventListener('click', async () => {
  if (isUpdating) return;
  isUpdating = updateBtn.disabled = true;
  updateBtn.textContent = '更新中...';
  updateBanner.className = 'update-banner';
  updateBanner.textContent = '正在从 GitHub 检查最新版本...';
  try {
    const data = await (await fetch('/api/update', { method: 'POST' })).json();
    if (data?.version) versionText.textContent = formatVersion(data.version);
    updateBanner.textContent = data?.message || (data?.ok ? '更新完成' : '更新失败');
    updateBanner.className = `update-banner ${data?.ok ? 'ok' : 'err'}`;
    data?.ui_reload ? setTimeout(() => window.location.reload(), 1200) : await refreshState();
  } catch (err) {
    updateBanner.textContent = `检查更新失败：${String(err)}`;
    updateBanner.className = 'update-banner err';
  } finally {
    isUpdating = updateBtn.disabled = false;
    updateBtn.textContent = '检查更新';
  }
});

refreshState();
setInterval(refreshState, 3000);
