"""家宽沙盒 Colab 控制器：查询 GPU/显存/真实计算单元额度、自动开机、远程一键关机、按需 VNC 登录与音色工坊。"""
from __future__ import annotations

import asyncio, base64, hashlib, io, json, os, re, secrets, shutil, subprocess, sys, tarfile, tempfile, time, uuid, wave
from contextlib import suppress
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import httpx

_GPU_CU_PER_HOUR = {"L4": 2.33, "T4": 1.96, "V100": 5.36, "A100": 11.77, "H100": 15.0}
_COLAB_HDRS = {"X-Colab-Tunnel": "Google", "Accept": "application/json"}
_VOICE_ID_RE = re.compile(r"^[A-Za-z0-9_-]{2,40}$")
_KEEPALIVE_SCRIPT = """import json, os, subprocess, time, urllib.request, uuid
PORT, TF, TOK = 18080, '/tmp/drama3_keepalive_loop.token', uuid.uuid4().hex
open(TF, 'w', encoding='utf-8').write(TOK)
print(f'🔄 启动常驻单单元格循环保活 (token={TOK[:8]})...', flush=True)
fail, beat = 0, 0.0
while True:
    try:
        if os.path.isfile('/tmp/drama3_shutdown_requested'):
            try: os.remove('/tmp/drama3_shutdown_requested')
            except Exception: pass
            try:
                from google.colab import runtime as _rt
                _rt.unassign()
            except Exception: pass
            break
        if os.path.isfile(TF) and open(TF, encoding='utf-8').read().strip() != TOK: break
        hok, vcnt = False, 0
        try:
            with urllib.request.urlopen(f'http://127.0.0.1:{PORT}/v1/health', timeout=4) as r:
                if r.status == 200:
                    hok, vcnt, fail = True, len((json.loads(r.read().decode()).get('voices') or [])), 0
        except Exception: fail += 1
        if not hok and fail >= 3 and subprocess.run(['pgrep', '-f', 'drama3_api_server.py'], capture_output=True).returncode != 0 and os.path.isfile('/content/drama3_api_server.py'):
            subprocess.Popen(['python3', '-u', '/content/drama3_api_server.py', '--config', '/content/drama3_runtime_cfg.json', '--port', str(PORT)], stdout=open('/content/drama3_server.log', 'a'), stderr=subprocess.STDOUT)
            fail = 0
        tstate = 'skip'
        try:
            rcfg = json.load(open('/content/drama3_runtime_cfg.json', encoding='utf-8'))
            tm = str(rcfg.get('resolved_tunnel') or rcfg.get('tunnel_mode') or '').strip()
            if tm == 'cf_tunnel':
                tok = str(rcfg.get('cf_tunnel_token') or '').strip().split()[-1]
                if subprocess.run(['pgrep', '-f', 'cloudflared tunnel'], capture_output=True).returncode == 0: tstate = 'cf_ok'
                elif tok:
                    subprocess.Popen(['cloudflared', 'tunnel', '--no-autoupdate', 'run', '--token', tok], stdout=open('/content/tunnel.log', 'a'), stderr=subprocess.STDOUT)
                    tstate = 'cf_restarted'
            elif tm == 'vps_ssh':
                vh, vp = str(rcfg.get('vps_host') or '').strip(), int(rcfg.get('vps_port') or 22)
                vu, vrp = str(rcfg.get('vps_user') or 'root').strip(), int(rcfg.get('vps_remote_port') or PORT)
                vk = str(rcfg.get('vps_ssh_key_or_pass') or '/content/drama3_voices/id_ed25519').strip()
                if subprocess.run(['pgrep', '-f', f'{vrp}:127.0.0.1:{PORT}'], capture_output=True).returncode == 0: tstate = 'ssh_ok'
                elif vh and os.path.isfile(vk):
                    os.chmod(vk, 0o600)
                    subprocess.Popen(['ssh', '-N', '-o', 'StrictHostKeyChecking=no', '-o', 'UserKnownHostsFile=/dev/null', '-o', 'ServerAliveInterval=15', '-o', 'ServerAliveCountMax=3', '-o', 'ExitOnForwardFailure=yes', '-o', 'TCPKeepAlive=yes', '-i', vk, '-p', str(vp), '-R', f'127.0.0.1:{vrp}:127.0.0.1:{PORT}', f'{vu}@{vh}'], stdout=open('/content/tunnel.log', 'a'), stderr=subprocess.STDOUT)
                    tstate = 'ssh_restarted'
        except Exception as te: tstate = f'err:{te}'
        if time.time() - beat >= 60.0:
            beat = time.time()
            try: vram = subprocess.check_output(['nvidia-smi', '--query-gpu=memory.used,memory.total', '--format=csv,noheader'], text=True, timeout=5).strip()
            except Exception: vram = ''
            print(f'[{time.strftime("%H:%M:%S")}] 💓 alive | health={"ok" if hok else "wait"} | voices={vcnt} | tunnel={tstate} | VRAM={vram}', flush=True)
    except KeyboardInterrupt: break
    except Exception as e: print(f'⚠️ keepalive error: {e}', flush=True)
    time.sleep(15.0)
"""

DEFAULT_COLAB_CONFIG: dict[str, Any] = {
    "notebook_url": "https://colab.research.google.com/drive/1bJbbi22RUENkHyRl6LJbO_vLQ3My92PJ",
    "tts_base_url": "https://claude.lunemys5.org/tts",
    "tts_api_key": "",
    "default_voice": "mucheng",
    "profile_dir": "/workspace/.chrome-data",
    "keep_browser_alive": True,
    "auto_restart_on_reclaim": False,
    "desired_running": False,
    "last_known_cu_balance": None,
    "last_known_tier": "",
    "last_quota_checked_at": 0.0,
}


def _strip_xssi(text: str) -> Any:
    s = (text or "").strip()
    if s.startswith(")]}'"):
        s = s[s.find("\n") + 1 :] if "\n" in s else s[4:]
    return json.loads(s.strip())


def _estimate_cu_rate(gpu_name: str) -> float:
    upper = (gpu_name or "").upper()
    return next((rate for key, rate in _GPU_CU_PER_HOUR.items() if key in upper), 2.33)


def _proxy_headers(ptok: str) -> dict[str, str]:
    return {"X-Colab-Runtime-Proxy-Token": ptok, "X-Colab-Client-Agent": "vscode"}


def _jupyter_exec_payload(code: str, session_id: str, stop_on_error: bool = True) -> tuple[str, dict[str, Any]]:
    msg_id = uuid.uuid4().hex
    return msg_id, {
        "header": {"msg_id": msg_id, "username": "novelagy", "session": session_id, "msg_type": "execute_request", "version": "5.3"},
        "parent_header": {}, "metadata": {}, "channel": "shell",
        "content": {"code": code, "silent": False, "store_history": False, "user_expressions": {}, "allow_stdin": False, "stop_on_error": stop_on_error},
    }


@dataclass
class ColabPowerState:
    state: str = "idle"
    message: str = ""
    updated_at: float = 0.0


class _JupyterProxy:
    """统一的 Colab Jupyter Contents / Kernels 客户端（复用共享长连接池）。"""

    def __init__(self, http: httpx.AsyncClient, purl: str, ptok: str) -> None:
        self.http, self.purl, self.ptok, self.hdrs = http, purl.rstrip("/"), ptok, _proxy_headers(ptok)
        self._prefix: str | None = None

    def update_proxy(self, purl: str, ptok: str) -> None:
        self.purl, self.ptok, self.hdrs = purl.rstrip("/"), ptok, _proxy_headers(ptok)

    async def wait_ready(self, max_sec: float = 45.0) -> bool:
        """等待新分配 Colab VM 的 Jupyter Proxy 完成冷启动并响应 /api/status。"""
        deadline = time.time() + max_sec
        while time.time() < deadline:
            with suppress(Exception):
                r = await self.http.get(f"{self.purl}/api/status", headers=self.hdrs, timeout=12.0)
                if r.status_code == 200:
                    return True
            await asyncio.sleep(2.0)
        return False

    async def prefix(self) -> str:
        if self._prefix is None:
            self._prefix = ""
            for att in range(1, 4):
                try:
                    r = await self.http.get(f"{self.purl}/api/contents", headers=self.hdrs, timeout=20.0)
                    if r.status_code == 200:
                        if any(isinstance(it, dict) and it.get("name") == "content" for it in (r.json().get("content") or [])):
                            self._prefix = "content/"
                        break
                except Exception:
                    pass
                if att < 3:
                    await asyncio.sleep(1.5 * att)
        return self._prefix

    async def mkdir(self, rel: str, retries: int = 4) -> None:
        last_exc: Exception | None = None
        for att in range(1, retries + 1):
            try:
                url = f"{self.purl}/api/contents/{await self.prefix()}{rel.strip('/')}"
                r = await self.http.put(url, headers=self.hdrs, json={"type": "directory"}, timeout=25.0)
                if r.status_code in (200, 201, 409):
                    return
                last_exc = RuntimeError(f"创建目录 {rel} 失败 (HTTP {r.status_code})")
            except Exception as exc:
                last_exc = exc
            if att < retries:
                await asyncio.sleep(1.5 * att)
        if last_exc is not None:
            raise last_exc

    async def put_bytes(self, rel: str, data: bytes, retries: int = 1) -> bool:
        url = f"{self.purl}/api/contents/{await self.prefix()}{rel.lstrip('/')}"
        body = {"type": "file", "format": "base64", "content": base64.b64encode(data).decode("ascii")}
        for att in range(1, retries + 1):
            with suppress(Exception):
                if (await self.http.put(url, headers=self.hdrs, json=body, timeout=45.0)).status_code in (200, 201):
                    return True
            if att < retries:
                await asyncio.sleep(1.2 * att)
        return False

    async def delete(self, rel: str) -> None:
        with suppress(Exception):
            await self.http.delete(f"{self.purl}/api/contents/{await self.prefix()}{rel.lstrip('/')}", headers=self.hdrs, timeout=15.0)

    async def list_dir(self, rel: str) -> list[dict[str, Any]]:
        r = await self.http.get(f"{self.purl}/api/contents/{await self.prefix()}{rel.strip('/')}", headers=self.hdrs, timeout=20.0)
        return [it for it in (r.json().get("content") or []) if isinstance(it, dict)] if r.status_code == 200 else []

    async def download_file(self, rel: str, dst: Path) -> bool:
        r = await self.http.get(f"{self.purl}/api/contents/{await self.prefix()}{rel.lstrip('/')}", headers=self.hdrs, timeout=45.0)
        if r.status_code != 200:
            return False
        obj = r.json()
        content, fmt = obj.get("content"), obj.get("format")
        if content is None:
            return False
        dst.parent.mkdir(parents=True, exist_ok=True)
        if fmt == "base64":
            dst.write_bytes(base64.b64decode(content))
        elif isinstance(content, str):
            dst.write_text(content, encoding="utf-8")
        return True

    async def ensure_kernel(self, preferred_id: str = "", retries: int = 4) -> str:
        last_exc: Exception | None = None
        for att in range(1, retries + 1):
            try:
                rks = await self.http.get(f"{self.purl}/api/kernels", headers=self.hdrs, timeout=25.0)
                if rks.status_code == 200 and isinstance(kernels := rks.json(), list):
                    if preferred_id and any(str(k.get("id")) == preferred_id for k in kernels):
                        return preferred_id
                    if kernels:
                        return str(kernels[0].get("id") or "")
                rc = await self.http.post(f"{self.purl}/api/kernels", headers=self.hdrs, json={"name": "python3"}, timeout=35.0)
                if rc.status_code in (200, 201):
                    return str(rc.json().get("id") or "")
                last_exc = RuntimeError(f"创建 Colab Python Kernel 失败 (HTTP {rc.status_code})")
                if rc.status_code in (401, 403):
                    raise last_exc
            except Exception as exc:
                last_exc = exc
                if isinstance(exc, RuntimeError) and ("401" in str(exc) or "403" in str(exc)):
                    raise
            if att < retries:
                await asyncio.sleep(2.0 * att)
        raise last_exc or RuntimeError("创建 Colab Python Kernel 失败")

    async def kernel_state(self, kid: str) -> str | None:
        with suppress(Exception):
            await self.http.get(f"{self.purl}/api/status", headers=self.hdrs, timeout=12.0)
            rk = await self.http.get(f"{self.purl}/api/kernels/{kid}", headers=self.hdrs, timeout=12.0)
            if rk.status_code == 200:
                return str(rk.json().get("execution_state") or "idle")
            if rk.status_code in (401, 403):
                return "token_expired"
            if rk.status_code == 404:
                return "kernel_gone"
        return None


class ColabController:
    """管理家宽沙盒内的持久化 Chromium、Drama 3 Colab 运行时生命周期与音色工坊。"""

    def __init__(self, config_path: Path) -> None:
        self.config_path = config_path
        self._config: dict[str, Any] = self._load_config()
        self.power = ColabPowerState()
        self._op_lock = asyncio.Lock()
        self._start_task = self._keepalive_task = self._backup_task = None
        self._monitor_task: asyncio.Task[Any] | None = None
        self._auto_restart_task: asyncio.Task[Any] | None = None
        self._auto_restart_failures = 0
        self._next_auto_restart_at = 0.0
        self._one_time_bundles: dict[str, tuple[float, list[bytes]]] = {}
        self._active_endpoint = self._active_kernel_id = self._proxy_url = self._proxy_token = ""
        self._proxy_token_expires_at = 0.0
        self._colab_cookies: list[dict[str, Any]] = []
        self._last_control_keepalive_at = 0.0
        self._pw_manager = self._pw_context = self._pw_page = None
        self._vnc_procs: list[subprocess.Popen[Any]] = []
        self._last_health: dict[str, Any] | None = None
        self._last_health_at = 0.0
        self._health_fail_streak = 0
        self._http: httpx.AsyncClient | None = None
        self._http_loop: asyncio.AbstractEventLoop | None = None
        self._dur_cache: dict[tuple[str, int, int], float] = {}

    def get_http_client(self) -> httpx.AsyncClient:
        """获取按当前事件循环复用的共享长连接池（减少重复 TCP/TLS 握手）。"""
        loop = asyncio.get_running_loop()
        if self._http is None or self._http.is_closed or self._http_loop is not loop:
            self._http = httpx.AsyncClient(
                follow_redirects=True,
                timeout=httpx.Timeout(connect=10.0, read=60.0, write=45.0, pool=10.0),
                limits=httpx.Limits(max_connections=32, max_keepalive_connections=16, keepalive_expiry=45.0),
            )
            self._http_loop = loop
        return self._http

    async def aclose(self) -> None:
        for t in (self._monitor_task, self._auto_restart_task, self._keepalive_task):
            if t and not t.done():
                t.cancel()
        if self._http and not self._http.is_closed:
            with suppress(Exception):
                await self._http.aclose()
        self._http = None

    def _load_config(self) -> dict[str, Any]:
        cfg = dict(DEFAULT_COLAB_CONFIG)
        if self.config_path.is_file():
            with suppress(Exception):
                if isinstance(loaded := json.loads(self.config_path.read_text(encoding="utf-8")), dict):
                    cfg.update(loaded)
        return cfg

    def _save_config(self) -> None:
        self.config_path.parent.mkdir(parents=True, exist_ok=True)
        self.config_path.write_text(json.dumps(self._config, ensure_ascii=False, indent=2), encoding="utf-8")

    @property
    def tts_base_url(self) -> str:
        return str(self._config.get("tts_base_url") or "").strip().rstrip("/")

    @property
    def tts_api_key(self) -> str:
        return str(self._config.get("tts_api_key") or "").strip()

    @property
    def default_voice(self) -> str:
        return str(self._config.get("default_voice") or "mucheng").strip() or "mucheng"

    def _tts_headers(self) -> dict[str, str]:
        return {"Authorization": f"Bearer {self.tts_api_key}"} if self.tts_api_key else {}

    def _assets_dir(self) -> Path:
        return self.config_path.parent / ".drama3_assets"

    def get_public_config(self) -> dict[str, Any]:
        key = self.tts_api_key
        return {
            "notebook_url": self._config.get("notebook_url", ""),
            "tts_base_url": self.tts_base_url,
            "has_api_key": bool(key),
            "api_key_masked": f"{key[:4]}****{key[-4:]}" if len(key) >= 10 else ("已配置" if key else ""),
            "default_voice": self.default_voice,
            "keep_browser_alive": bool(self._config.get("keep_browser_alive", True)),
            "auto_restart_on_reclaim": bool(self._config.get("auto_restart_on_reclaim", False)),
        }

    def update_config(self, updates: dict[str, Any]) -> dict[str, Any]:
        allowed = {"notebook_url", "tts_base_url", "tts_api_key", "default_voice", "keep_browser_alive", "auto_restart_on_reclaim"}
        for k, v in updates.items():
            if k in allowed and v is not None and not (k == "tts_api_key" and isinstance(v, str) and not v.strip()):
                self._config[k] = v.strip() if isinstance(v, str) else v
        self._save_config()
        return self.get_public_config()

    def _set_desired_running(self, val: bool) -> None:
        if bool(self._config.get("desired_running", False)) != bool(val):
            self._config["desired_running"] = bool(val)
            self._save_config()

    def _set_power(self, state: str, message: str) -> None:
        self.power = ColabPowerState(state=state, message=message, updated_at=time.time())

    # MARK: - 状态查询与健康探测

    async def probe_tts_health(self, timeout: float = 4.0) -> dict[str, Any] | None:
        if not self.tts_base_url:
            return None
        with suppress(Exception):
            resp = await self.get_http_client().get(f"{self.tts_base_url}/v1/health", headers=self._tts_headers(), timeout=timeout)
            if resp.status_code == 200 and isinstance(data := resp.json(), dict) and data.get("status") == "ok":
                return data
        return None

    async def get_status(self) -> dict[str, Any]:
        health, now = await self.probe_tts_health(timeout=6.0), time.time()
        if health is not None:
            self._last_health, self._last_health_at, self._health_fail_streak = dict(health), now, 0
        elif self.power.state == "stopping":
            self._last_health, self._health_fail_streak = None, 3
        else:
            self._health_fail_streak += 1
            if self._last_health is not None and self._health_fail_streak < 3 and (now - self._last_health_at) < 45.0:
                health = {**self._last_health, "uptime_sec": float(self._last_health.get("uptime_sec") or 0.0) + max(0.0, now - self._last_health_at)}
            else:
                self._last_health = None

        online = health is not None
        gpu_name = str(health.get("gpu_name") or "") if health else ""
        uptime_sec = float(health.get("uptime_sec") or 0.0) if health else 0.0
        session_cu = round((uptime_sec / 3600.0) * _estimate_cu_rate(gpu_name or "L4"), 2) if online and uptime_sec > 0 else 0.0
        if online and self.power.state in ("idle", "starting"):
            self._set_power("running", f"Drama 3 已在线（{gpu_name or 'GPU'}）")
        elif not online and self.power.state == "running":
            self._set_power("idle", "Colab 运行时已离线")

        known_bal = self._config.get("last_known_cu_balance")
        return {
            "online": online, "power_state": self.power.state, "power_message": self.power.message, "gpu_name": gpu_name,
            "vram_used_mb": int(health.get("vram_used_mb") or 0) if health else 0,
            "vram_total_mb": int(health.get("vram_total_mb") or 0) if health else 0,
            "uptime_sec": uptime_sec, "estimated_session_cu": session_cu, "cu_balance": known_bal,
            "estimated_remaining_cu": round(max(0.0, float(known_bal) - session_cu), 2) if isinstance(known_bal, (int, float)) else None,
            "subscription_tier": self._config.get("last_known_tier") or "",
            "quota_checked_at": self._config.get("last_quota_checked_at") or 0.0,
            "voices": list(health.get("voices") or []) if health else [],
            "keepalive_active": bool(self._keepalive_task and not self._keepalive_task.done()),
            "auto_restart_on_reclaim": bool(self._config.get("auto_restart_on_reclaim", False)),
            "desired_running": bool(self._config.get("desired_running", False)),
            "browser_active": self._pw_context is not None, "vnc_running": any(p.poll() is None for p in self._vnc_procs),
            "config": self.get_public_config(),
        }

    # MARK: - 持久化家宽浏览器与 Colab 账号 API

    async def _close_browser(self) -> None:
        for obj, method in ((self._pw_context, "close"), (self._pw_manager, "stop")):
            if obj is not None:
                with suppress(Exception):
                    await getattr(obj, method)()
        self._pw_page = self._pw_context = self._pw_manager = None

    async def _ensure_browser_page(self) -> Any:
        if self._pw_page is not None:
            try:
                _ = self._pw_page.url
                return self._pw_page
            except Exception:
                await self._close_browser()
        if any(p.poll() is None for p in self._vnc_procs):
            self.stop_login_vnc()
            await asyncio.sleep(0.8)

        os.environ.setdefault("PLAYWRIGHT_BROWSERS_PATH", "/workspace/.cache/ms-playwright")
        from playwright.async_api import async_playwright

        profile_dir = str(self._config.get("profile_dir") or "/workspace/.chrome-data")
        Path(profile_dir).mkdir(parents=True, exist_ok=True)
        for name in ("SingletonLock", "SingletonSocket", "SingletonCookie"):
            with suppress(Exception):
                (Path(profile_dir) / name).unlink(missing_ok=True)

        pw = await async_playwright().start()
        ctx = await pw.chromium.launch_persistent_context(
            user_data_dir=profile_dir, channel="chromium", headless=True, viewport={"width": 1280, "height": 800}, locale="en-US",
            args=["--no-sandbox", "--disable-dev-shm-usage", "--disable-gpu", "--disable-software-rasterizer", "--disable-extensions",
                  "--disable-background-networking", "--disable-blink-features=AutomationControlled", "--renderer-process-limit=1", "--js-flags=--max-old-space-size=384"],
        )
        self._pw_manager, self._pw_context = pw, ctx
        self._pw_page = ctx.pages[0] if ctx.pages else await ctx.new_page()
        return self._pw_page

    @staticmethod
    def _is_login_or_challenge_url(url: str) -> bool:
        low = (url or "").lower()
        return any(k in low for k in ("accounts.google.com", "servicelogin", "challenge", "sorry/index"))

    async def _goto_notebook_and_wait(self, page: Any, nb_url: str) -> None:
        await page.goto(nb_url, wait_until="commit", timeout=45000)
        for _ in range(25):
            await asyncio.sleep(2.0)
            if self._is_login_or_challenge_url(page.url):
                raise PermissionError("Google 登录已失效或触发验证，请在沙盒 VNC 桌面手动登录后重试")
            with suppress(Exception):
                if await page.locator(".cell, colab-cell").count() > 0:
                    break
        await asyncio.sleep(2.5)

    async def _unassign_endpoint(self, ctx: Any, ep: str) -> bool:
        with suppress(Exception):
            u1 = await ctx.request.get(f"https://colab.research.google.com/tun/m/unassign/{ep}?authuser=0", headers=_COLAB_HDRS, timeout=15000)
            if u1.status == 200 and (utok := str(_strip_xssi(await u1.text()).get("token") or "")):
                hdrs = {**_COLAB_HDRS, "X-Goog-Colab-Token": utok, "Origin": "https://colab.research.google.com", "Referer": "https://colab.research.google.com/"}
                return (await ctx.request.post(f"https://colab.research.google.com/tun/m/unassign/{ep}?authuser=0", headers=hdrs, timeout=15000)).status in (200, 204)
        return False

    async def _read_quota_from_context(self, page: Any | None = None) -> dict[str, Any]:
        result: dict[str, Any] = {}
        if self._pw_context is not None:
            with suppress(Exception):
                resp = await self._pw_context.request.get("https://colab.research.google.com/tun/m/ccu-info?authuser=0", headers=_COLAB_HDRS, timeout=20000)
                if self._is_login_or_challenge_url(resp.url or "") or resp.status in (401, 403):
                    return {"needs_login": True}
                if resp.status == 200:
                    data = _strip_xssi(await resp.text())
                    if isinstance(data, dict):
                        for k in ("currentBalance", "computeUnitsBalance", "balance"):
                            if isinstance(data.get(k), (int, float)):
                                result["cu_balance"] = round(float(data[k]), 2)
                                break
                        if isinstance(data.get("consumptionRateHourly"), (int, float)):
                            result["consumption_rate_hourly"] = round(float(data["consumptionRateHourly"]), 2)
                        tier = data.get("subscriptionTier") or data.get("tier") or (
                            "可用 GPU: " + "/".join(str(g) for g in data["eligibleGpus"][:5]) if isinstance(data.get("eligibleGpus"), list) and data["eligibleGpus"] else ""
                        )
                        if tier:
                            result["tier"] = str(tier)
                    elif isinstance(data, list) and data and isinstance(data[0], (int, float)):
                        result["cu_balance"] = round(float(data[0]), 2)

        if "cu_balance" not in result and page is not None:
            with suppress(Exception):
                if m := re.search(r"(\d+(?:\.\d+)?)\s*(?:compute units|计算单元)", await page.inner_text("body"), flags=re.I):
                    result["cu_balance"] = round(float(m.group(1)), 2)

        if "cu_balance" in result:
            self._config.update(last_known_cu_balance=result["cu_balance"], last_quota_checked_at=time.time())
            if result.get("tier"):
                self._config["last_known_tier"] = result["tier"]
            self._save_config()
        return result

    async def refresh_quota(self) -> dict[str, Any]:
        async with self._op_lock:
            was_open = self._pw_context is not None
            try:
                page = await self._ensure_browser_page()
                quota = await self._read_quota_from_context(page=None)
                if quota.get("needs_login"):
                    self._set_power("needs_login", "需要人工在沙盒 VNC 桌面登录一次 Google 账号")
                    return {"ok": False, "needs_login": True, "message": self.power.message}
                if "cu_balance" not in quota:
                    await page.goto(str(self._config.get("notebook_url") or "https://colab.research.google.com/"), wait_until="commit", timeout=35000)
                    await asyncio.sleep(5.0)
                    if self._is_login_or_challenge_url(page.url):
                        self._set_power("needs_login", "需要人工在沙盒 VNC 桌面登录一次 Google 账号")
                        return {"ok": False, "needs_login": True, "message": self.power.message}
                    quota = await self._read_quota_from_context(page=page)
                return {"ok": True, "quota": quota, "status": await self.get_status()}
            except Exception as exc:
                return {"ok": False, "message": f"刷新额度失败：{(str(exc) or '').splitlines()[0][:180]}"}
            finally:
                if not was_open:
                    await self._close_browser()

    # MARK: - 一键远程开机（Colab L4 直连 + Jupyter Kernel）

    async def start_colab(self, wait_ready: bool = False) -> dict[str, Any]:
        self._set_desired_running(True)
        if await self.probe_tts_health(timeout=3.0) is not None:
            self._auto_restart_failures, self._next_auto_restart_at = 0, 0.0
            self._set_power("running", "Drama 3 已在线，无需重复开机")
            if not (self._keepalive_task and not self._keepalive_task.done()):
                with suppress(Exception):
                    await self.ensure_keepalive_cell_attached()
            return {"started": True, "already_online": True, "status": await self.get_status()}
        if self._start_task and not self._start_task.done():
            if wait_ready:
                await self._start_task
            return {"started": True, "in_progress": True, "status": await self.get_status()}
        self._set_power("starting", "正在通过家宽沙盒申请 Colab L4 GPU 运行时...")
        self._start_task = asyncio.create_task(self._run_start_flow())
        if wait_ready:
            await self._start_task
        return {"started": True, "status": await self.get_status()}

    async def _cache_cookies_from_ctx(self, ctx: Any) -> None:
        if ctx is not None:
            with suppress(Exception):
                if cks := await ctx.cookies(["https://colab.research.google.com"]):
                    self._colab_cookies = list(cks)

    def _colab_httpx_cookies(self) -> httpx.Cookies:
        jar = httpx.Cookies()
        for c in self._colab_cookies:
            if name := str(c.get("name") or ""):
                jar.set(name, str(c.get("value") or ""), domain=str(c.get("domain") or ""), path=str(c.get("path") or "/"))
        return jar

    async def _colab_control_get(self, url: str, timeout: float = 15.0) -> tuple[int, str]:
        """优先用缓存的 Google Cookie 走轻量 httpx 调 Colab 控制面；Cookie 缺失或失效时自动用无头浏览器刷新一次。"""
        if self._colab_cookies:
            try:
                async with httpx.AsyncClient(cookies=self._colab_httpx_cookies(), follow_redirects=False, timeout=timeout) as hc:
                    r = await hc.get(url, headers=_COLAB_HDRS)
                if r.status_code in (200, 404):
                    return r.status_code, r.text
            except Exception:
                pass
        async with self._op_lock:
            was_open = self._pw_context is not None
            try:
                await self._ensure_browser_page()
                ctx = self._pw_context
                r = await ctx.request.get(url, headers=_COLAB_HDRS, timeout=int(timeout * 1000))
                await self._cache_cookies_from_ctx(ctx)
                return int(r.status), await r.text()
            finally:
                if not was_open:
                    await self._close_browser()

    async def _ping_control_plane_keepalive(self, ep: str) -> str:
        """第一层保活：向 Colab Tunnel Frontend 发送官方 /tun/m/<ep>/keep-alive/ 心跳，刷新 LastActiveTime。"""
        if not ep:
            return "skip"
        try:
            st, _ = await self._colab_control_get(f"https://colab.research.google.com/tun/m/{ep}/keep-alive/?authuser=0", timeout=15.0)
            if st == 200:
                self._last_control_keepalive_at = time.time()
                return "ok"
            if st == 404:
                ast, atxt = await self._colab_control_get("https://colab.research.google.com/tun/m/assignments?authuser=0", timeout=15.0)
                if ast == 200:
                    eps = {str(it.get("endpoint") or "") for it in (_strip_xssi(atxt).get("assignments") or []) if isinstance(it, dict)}
                    return "gone" if ep not in eps else "retry"
        except Exception:
            return "retry"
        return "retry"

    async def _refresh_proxy_token(self, ep: str) -> tuple[str, str, int] | None:
        """刷新约 1 小时过期的 X-Colab-Runtime-Proxy-Token；若运行明确已释放返回 None，瞬态网络故障抛异常。"""
        if ep:
            st, txt = await self._colab_control_get(
                f"https://colab.research.google.com/tun/m/runtime-proxy-token?endpoint={ep}&port=8080&authuser=0",
                timeout=18.0,
            )
            if st == 200:
                d = _strip_xssi(txt)
                if isinstance(d, dict) and (tok := str(d.get("token") or "")):
                    purl = str(d.get("url") or self._proxy_url).rstrip("/")
                    ttl = max(300, int(d.get("tokenExpiresInSeconds") or 3600))
                    if purl:
                        self._proxy_url, self._proxy_token, self._proxy_token_expires_at = purl, tok, time.time() + ttl
                        return purl, tok, ttl

        ast, atxt = await self._colab_control_get("https://colab.research.google.com/tun/m/assignments?authuser=0", timeout=18.0)
        if ast != 200:
            raise ConnectionError(f"colab assignments check failed: HTTP {ast}")
        assigns = [it for it in (_strip_xssi(atxt).get("assignments") or []) if isinstance(it, dict)]
        for it in assigns:
            it_ep, px = str(it.get("endpoint") or ""), it.get("runtimeProxyInfo") or {}
            if (not ep or it_ep == ep) and it_ep and px.get("url") and px.get("token"):
                purl, tok = str(px["url"]).rstrip("/"), str(px["token"])
                ttl = max(300, int(px.get("tokenExpiresInSeconds") or 3600))
                self._active_endpoint, self._proxy_url, self._proxy_token = it_ep, purl, tok
                self._proxy_token_expires_at = time.time() + ttl
                return purl, tok, ttl
        return None

    async def _list_assignments(self, ctx: Any, timeout: int = 20000) -> list[dict[str, Any]]:
        r = await ctx.request.get("https://colab.research.google.com/tun/m/assignments?authuser=0", headers=_COLAB_HDRS, timeout=timeout)
        if r.status in (401, 403) or self._is_login_or_challenge_url(r.url or ""):
            raise PermissionError("Google 登录已失效，请在沙盒 VNC 桌面重新登录一次")
        await self._cache_cookies_from_ctx(ctx)
        return list(_strip_xssi(await r.text()).get("assignments") or []) if r.status == 200 else []

    async def _find_gpu_assignment(self, ctx: Any, *, allow_any: bool = False, unassign_t4: bool = False) -> tuple[str, str, str] | None:
        for it in await self._list_assignments(ctx, timeout=15000 if unassign_t4 else 20000):
            acc, ep, px = str(it.get("accelerator") or "").upper(), str(it.get("endpoint") or ""), it.get("runtimeProxyInfo") or {}
            if (allow_any or acc in ("L4", "G4", "A100", "H100")) and ep and px.get("url") and px.get("token"):
                self._proxy_token_expires_at = time.time() + max(300, int(px.get("tokenExpiresInSeconds") or 3600))
                return ep, str(px["url"]).rstrip("/"), str(px["token"])
            if unassign_t4 and acc == "T4" and ep:
                await self._unassign_endpoint(ctx, ep)
        return None

    async def _assign_l4_runtime(self) -> tuple[str, str, str]:
        async with self._op_lock:
            page, ctx = await self._ensure_browser_page(), self._pw_context
            try:
                if hit := await self._find_gpu_assignment(ctx):
                    await self._read_quota_from_context(page=None)
                    return hit

                last_err = ""
                for idx, gpu in enumerate(("L4", "G4", "A100")):
                    self._set_power("starting", f"[1/4] 正在申请 {gpu} GPU..." if idx == 0 else f"[1/4] 前置卡繁忙（{last_err}），自动切换申请 {gpu}...")
                    nbh = hashlib.sha256(f"novelagy-{gpu.lower()}-{uuid.uuid4()}".encode()).hexdigest()[:44]
                    url = f"https://colab.research.google.com/tun/m/assign?nbh={nbh}&variant=GPU&accelerator={gpu}&authuser=0"
                    try:
                        r1 = await ctx.request.get(url, headers=_COLAB_HDRS, timeout=22000)
                    except Exception:
                        last_err = f"{gpu} 预检波动"; continue
                    if r1.status in (401, 403) or self._is_login_or_challenge_url(r1.url or ""):
                        raise PermissionError("Google 登录已失效，请在沙盒 VNC 桌面重新登录一次")
                    if r1.status != 200:
                        last_err = f"HTTP {r1.status}"; continue
                    d1 = _strip_xssi(await r1.text())
                    if d1.get("endpoint") and (px := d1.get("runtimeProxyInfo") or {}).get("url"):
                        self._proxy_token_expires_at = time.time() + max(300, int(px.get("tokenExpiresInSeconds") or 3600))
                        await self._cache_cookies_from_ctx(ctx)
                        await self._read_quota_from_context(page=None)
                        return str(d1["endpoint"]), str(px["url"]).rstrip("/"), str(px["token"])
                    if not (xsrf := str(d1.get("token") or "")):
                        last_err = "无 XSRF Token"; continue
                    try:
                        r2 = await ctx.request.post(url, headers={**_COLAB_HDRS, "X-Goog-Colab-Token": xsrf, "Origin": "https://colab.research.google.com", "Referer": "https://colab.research.google.com/"}, timeout=38000)
                    except Exception:
                        last_err = f"{gpu} 分配超时"; continue
                    if r2.status == 200 and (d2 := _strip_xssi(await r2.text())).get("endpoint") and (px := d2.get("runtimeProxyInfo") or {}).get("url") and px.get("token"):
                        self._proxy_token_expires_at = time.time() + max(300, int(px.get("tokenExpiresInSeconds") or 3600))
                        await self._cache_cookies_from_ctx(ctx)
                        await self._read_quota_from_context(page=None)
                        return str(d2["endpoint"]), str(px["url"]).rstrip("/"), str(px["token"])
                    last_err = f"HTTP {r2.status}"
                    await asyncio.sleep(0.8)

                self._set_power("starting", "[1/4] 直连均繁忙，自动切换 Colab 网页通道申请 L4...")
                await self._goto_notebook_and_wait(page, str(self._config.get("notebook_url") or "https://colab.research.google.com/"))
                with suppress(Exception):
                    for sel, wait in (
                        ("#runtime-menu-button", 0.8),
                        (".goog-menuitem:has-text('更改运行时类型'), .goog-menuitem:has-text('Change runtime type')", 1.5),
                        ("md-dialog label:has-text('L4'), mwc-dialog label:has-text('L4'), colab-runtime-settings-dialog label:has-text('L4'), md-radio[value*='L4'], input[value*='L4']", 0.8),
                        ("md-dialog :text-is('保存'), md-dialog :text-is('Save'), mwc-dialog :text-is('保存'), mwc-dialog :text-is('Save')", 1.5),
                    ):
                        await page.locator(sel).first.click(timeout=5000); await asyncio.sleep(wait)
                await page.locator("colab-connect-button").first.click(timeout=8000)
                self._set_power("starting", "[1/4] 已通过 Colab 网页发起 L4 排队分配，等待出卡...")

                for sec in range(1, 81):
                    await asyncio.sleep(3.0)
                    with suppress(Exception):
                        if hit := await self._find_gpu_assignment(ctx, unassign_t4=True):
                            await self._read_quota_from_context(page=None)
                            return hit
                    if sec % 5 == 0:
                        dlg = ""
                        with suppress(Exception):
                            dlg = await page.evaluate("() => { const d = document.querySelector('md-dialog[open], mwc-dialog[open], [role=\"dialog\"]'); return d ? (d.innerText || '').trim().slice(0, 160) : ''; }")
                        if dlg and any(k in dlg.lower() for k in ("无法连接", "cannot connect", "不可用", "unavailable", "使用量限制")):
                            raise RuntimeError(f"Google Colab 提示：{dlg}")
                        self._set_power("starting", f"[1/4] Google 正在分配 L4 运行时（已等待 {sec * 3}s）...")
                raise RuntimeError("等待 Google 分配 L4 GPU 超时（240s），请稍后再试")
            finally:
                await self._close_browser()

    async def _unassign_all_runtimes(self) -> int:
        unassigned = 0
        async with self._op_lock:
            try:
                await self._ensure_browser_page()
                ctx = self._pw_context
                eps = [str(it["endpoint"]) for it in await self._list_assignments(ctx) if it.get("endpoint")]
                if self._active_endpoint and self._active_endpoint not in eps:
                    eps.append(self._active_endpoint)
                for ep in eps:
                    unassigned += int(await self._unassign_endpoint(ctx, ep))
                await self._read_quota_from_context(page=None)
            finally:
                await self._close_browser()
        self._active_endpoint = self._proxy_url = self._proxy_token = ""
        self._proxy_token_expires_at = 0.0
        return unassigned

    def create_one_time_assets_bundle(self, assets_dir: Path, ttl_sec: float = 600.0) -> tuple[str, int]:
        """打包音色目录为 4MB 切片 tar.gz 并签发阅后即焚临时下载令牌。"""
        now = time.time()
        for k in [k for k, (exp, _) in self._one_time_bundles.items() if exp < now]:
            self._one_time_bundles.pop(k, None)
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w:gz", compresslevel=1) as tf:
            for root, dirs, files in os.walk(assets_dir):
                rel_root = Path(root).relative_to(assets_dir)
                dirs[:] = [d for d in dirs if not d.startswith(".") and d != "models"]
                if any(part.startswith(".") or part == "models" for part in rel_root.parts):
                    continue
                for fname in sorted(files):
                    fp = Path(root) / fname
                    if fp.suffix.lower() != ".onnx" and not (rel_root == Path(".") and (fp.suffix.lower() == ".ipynb" or fname == "drama3_config.json")):
                        tf.add(fp, arcname=fp.relative_to(assets_dir).as_posix())
        raw, part_sz = buf.getvalue(), 4 * 1024 * 1024
        parts = [raw[i : i + part_sz] for i in range(0, len(raw), part_sz)] or [b""]
        tok = secrets.token_urlsafe(32)
        self._one_time_bundles[tok] = (now + ttl_sec, parts)
        return tok, len(parts)

    def get_one_time_bundle_part(self, token: str, part_idx: int) -> bytes | None:
        item = self._one_time_bundles.get(token)
        if not item or item[0] < time.time() or not (0 <= part_idx < len(item[1])):
            if item and item[0] < time.time():
                self._one_time_bundles.pop(token, None)
            return None
        data = item[1][part_idx]
        if part_idx == len(item[1]) - 1:
            self._one_time_bundles.pop(token, None)
        return data

    async def _upload_drama3_assets(self, jp: _JupyterProxy, assets_dir: Path) -> tuple[str, int]:
        bundle_tok, part_count = await asyncio.to_thread(self.create_one_time_assets_bundle, assets_dir)
        await jp.mkdir("drama3_voices")
        if (id_key := assets_dir / "id_ed25519").is_file():
            self._set_power("starting", "[1/4] 正在同步 SSH 隧道密钥...")
            if not await jp.put_bytes("drama3_voices/id_ed25519", id_key.read_bytes(), retries=3):
                raise RuntimeError("上传 SSH 隧道密钥失败")
        cfg = json.loads((assets_dir / "drama3_config.json").read_text(encoding="utf-8"))
        cfg.update(voice_dir="/content/drama3_voices", no_drive_mode=True, vps_ssh_key_or_pass="/content/drama3_voices/id_ed25519")
        tmode = str(cfg.get("tunnel_mode") or "auto").strip()
        if tmode == "cf_tunnel" and str(cfg.get("cf_tunnel_token") or "").strip():
            cfg["resolved_tunnel"] = "cf_tunnel"
        elif tmode in ("auto", "vps_ssh"):
            cfg["tunnel_mode"] = cfg["resolved_tunnel"] = "vps_ssh"
        else:
            cfg["resolved_tunnel"] = tmode
        self._set_power("starting", "[1/4] 正在同步运行时配置...")
        if not await jp.put_bytes("drama3_runtime_cfg.json", json.dumps(cfg, ensure_ascii=False, indent=2).encode("utf-8"), retries=3):
            raise RuntimeError("上传 drama3_runtime_cfg.json 失败")
        return bundle_tok, part_count

    async def _run_jupyter_cell(self, purl: str, ptok: str, kernel_id: str, code: str, stage_label: str, timeout_sec: float = 480.0) -> str:
        import websockets

        ws_base, session_id = purl.replace("https://", "wss://").replace("http://", "ws://"), uuid.uuid4().hex
        msg_id, exec_msg = _jupyter_exec_payload(code, session_id, stop_on_error=True)
        ws, last_exc = None, None
        for att in range(1, 4):
            try:
                ws = await websockets.connect(
                    f"{ws_base}/api/kernels/{kernel_id}/channels?session_id={session_id}",
                    additional_headers=_proxy_headers(ptok), origin="https://colab.research.google.com",
                    open_timeout=45, close_timeout=10, max_size=8 * 1024 * 1024, ping_interval=25,
                )
                break
            except Exception as exc:
                last_exc = exc
                if att < 3:
                    self._set_power("starting", f"{stage_label} | 通道握手重试 ({att + 1}/3)...")
                    await asyncio.sleep(2.0 * att)
        if ws is None:
            raise RuntimeError(f"{stage_label} 通道握手失败: {last_exc}")

        output_tail: list[str] = []
        deadline = time.time() + timeout_sec
        try:
            await ws.send(json.dumps(exec_msg))
            while True:
                if self.power.state == "stopping":
                    raise asyncio.CancelledError("用户取消开机")
                if (rem := deadline - time.time()) <= 0:
                    raise TimeoutError(f"{stage_label} 执行超时 ({int(timeout_sec)}s)")
                try:
                    raw = await asyncio.wait_for(ws.recv(), timeout=min(10.0, rem))
                except asyncio.TimeoutError:
                    continue
                if not isinstance(raw, str):
                    continue
                try:
                    msg = json.loads(raw)
                except Exception:
                    continue
                if (msg.get("parent_header") or {}).get("msg_id") != msg_id:
                    continue
                mtype, content = msg.get("msg_type"), msg.get("content") or {}
                if mtype == "stream":
                    for line in str(content.get("text") or "").splitlines():
                        if clean := line.strip():
                            output_tail = (output_tail + [clean])[-40:]
                            if not clean.startswith(("\r", "%")) and len(clean) >= 4:
                                self._set_power("starting", f"{stage_label} | {clean[:72]}")
                elif mtype == "error":
                    raise RuntimeError(f"{stage_label} 报错: {content.get('ename') or 'Error'}: {content.get('evalue') or ''}")
                elif mtype == "status" and content.get("execution_state") == "idle":
                    break
        finally:
            with suppress(Exception):
                await ws.close()
        return "\n".join(output_tail[-12:])

    async def _keepalive_loop(self, purl: str, ptok: str, kernel_id: str, ep: str = "") -> None:
        """三层真保活：
        1. Colab 控制面 /tun/m/<ep>/keep-alive/ 定时心跳 + Proxy Token 过期前自动续期；
        2. Jupyter Proxy WebSocket 长连接与 /api/status 心跳；
        3. Kernel 内单单元格常驻循环（守护 Drama 3 服务与公网隧道并持续输出 IOPub 流）。
        """
        import websockets

        ep = ep or self._active_endpoint
        jp = _JupyterProxy(self.get_http_client(), purl, ptok)
        ws_base = purl.replace("https://", "wss://").replace("http://", "ws://")
        if self._proxy_token_expires_at <= 0:
            self._proxy_token_expires_at = time.time() + 3600.0
        print(f"[NovelAGY] 启动三层保活循环 (ep={ep or 'unknown'}, kernel={kernel_id[:8] or 'auto'})", flush=True)

        async def _handle_runtime_reclaimed(reason: str) -> None:
            print(f"[NovelAGY] {reason}，退出保活循环 (ep={ep})", flush=True)
            self._active_endpoint = self._proxy_url = self._proxy_token = ""
            self._proxy_token_expires_at = 0.0
            if self.power.state != "stopping":
                self._set_power("idle", "Colab 运行时已离线")
                self._schedule_auto_restart("检测到运行时被 Google 回收（含 24h 上限）", delay_sec=15.0)

        async def _ensure_fresh_token(force: bool = False) -> bool:
            nonlocal purl, ptok, ws_base
            if not ep:
                return True
            if not force and self._proxy_token_expires_at > 0 and time.time() < self._proxy_token_expires_at - 600.0:
                return True
            try:
                refreshed = await self._refresh_proxy_token(ep)
            except Exception as exc:
                print(f"[NovelAGY] 刷新 Proxy Token 暂失败，稍后重试 (ep={ep}): {exc}", flush=True)
                return True
            if refreshed is None:
                if await self.probe_tts_health(timeout=4.0) is None:
                    await _handle_runtime_reclaimed("保活检测：Colab 运行时已释放")
                    return False
                return True
            new_purl, new_ptok, ttl = refreshed
            purl, ptok = new_purl, new_ptok
            jp.update_proxy(purl, ptok)
            ws_base = purl.replace("https://", "wss://").replace("http://", "ws://")
            print(f"[NovelAGY] 已续期 Colab Proxy Token (ep={ep}, ttl={ttl}s)", flush=True)
            return True

        last_ctrl_ping = 0.0
        while self._proxy_url == purl and self.power.state != "stopping":
            now = time.time()
            if ep and now - last_ctrl_ping >= 120.0:
                last_ctrl_ping = now
                if await self._ping_control_plane_keepalive(ep) == "gone" and await self.probe_tts_health(timeout=4.0) is None:
                    await _handle_runtime_reclaimed("控制面保活确认运行时已释放")
                    return

            if not await _ensure_fresh_token(force=False):
                return

            if not kernel_id:
                try:
                    kernel_id = self._active_kernel_id = await jp.ensure_kernel()
                except Exception:
                    if not await _ensure_fresh_token(force=True):
                        return
                    await asyncio.sleep(10.0)
                    continue

            kstate = await jp.kernel_state(kernel_id)
            if kstate == "token_expired":
                if not await _ensure_fresh_token(force=True):
                    return
                await asyncio.sleep(2.0)
                continue
            if kstate == "kernel_gone":
                kernel_id = self._active_kernel_id = ""
                await asyncio.sleep(3.0)
                continue

            session_id, ws = uuid.uuid4().hex, None
            try:
                ws = await websockets.connect(
                    f"{ws_base}/api/kernels/{kernel_id}/channels?session_id={session_id}",
                    additional_headers=jp.hdrs, origin="https://colab.research.google.com",
                    open_timeout=35, close_timeout=10, max_size=4 * 1024 * 1024, ping_interval=25,
                )
                if kstate != "busy":
                    await ws.send(json.dumps(_jupyter_exec_payload(_KEEPALIVE_SCRIPT, session_id, stop_on_error=False)[1]))
                last_ping = time.time()
                while self._proxy_url == purl and self.power.state != "stopping":
                    try:
                        raw = await asyncio.wait_for(ws.recv(), timeout=35.0)
                    except asyncio.TimeoutError:
                        raw = None
                    except asyncio.CancelledError:
                        raise
                    except Exception:
                        break
                    if isinstance(raw, str):
                        with suppress(Exception):
                            if (msg := json.loads(raw)).get("msg_type") == "status" and (msg.get("content") or {}).get("execution_state") == "idle":
                                break
                    now = time.time()
                    if ep and now - last_ctrl_ping >= 120.0:
                        last_ctrl_ping = now
                        if await self._ping_control_plane_keepalive(ep) == "gone" and await self.probe_tts_health(timeout=4.0) is None:
                            await _handle_runtime_reclaimed("控制面保活确认运行时已释放")
                            return
                    if ep and self._proxy_token_expires_at > 0 and now >= self._proxy_token_expires_at - 600.0:
                        if not await _ensure_fresh_token(force=True):
                            return
                        break
                    if now - last_ping >= 45.0:
                        last_ping = now
                        st_now = await jp.kernel_state(kernel_id)
                        if st_now == "token_expired":
                            if not await _ensure_fresh_token(force=True):
                                return
                            break
                        if st_now == "kernel_gone":
                            kernel_id = self._active_kernel_id = ""
                            break
            except asyncio.CancelledError:
                raise
            except Exception as exc:
                if any(code in str(exc) for code in ("401", "403")):
                    if not await _ensure_fresh_token(force=True):
                        return
            finally:
                if ws is not None:
                    with suppress(Exception):
                        await ws.close()
            await asyncio.sleep(5.0)

    def _can_auto_restart(self) -> bool:
        if not bool(self._config.get("auto_restart_on_reclaim", False)):
            return False
        if not bool(self._config.get("desired_running", False)):
            return False
        if self.power.state in ("stopping", "starting", "needs_login"):
            return False
        known_bal = self._config.get("last_known_cu_balance")
        if isinstance(known_bal, (int, float)) and float(known_bal) < 5.0:
            return False
        return True

    def _schedule_auto_restart(self, reason: str, delay_sec: float = 15.0) -> None:
        if not self._can_auto_restart():
            return
        if self._auto_restart_task and not self._auto_restart_task.done():
            return

        async def _runner() -> None:
            try:
                if delay_sec > 0:
                    await asyncio.sleep(delay_sec)
                if not self._can_auto_restart():
                    return
                if await self.probe_tts_health(timeout=5.0) is not None:
                    await self.ensure_keepalive_cell_attached()
                    return
                print(f"[NovelAGY] 跨 24h 自动重开触发 ({reason})，正在重新申请 Colab L4...", flush=True)
                await self.start_colab(wait_ready=True)
                if self.power.state == "running":
                    self._auto_restart_failures, self._next_auto_restart_at = 0, 0.0
                    print("[NovelAGY] 跨 24h 自动重开成功，Drama 3 与三层保活已恢复在线！", flush=True)
                elif self.power.state == "needs_login":
                    print("[NovelAGY] 跨 24h 自动重开暂停：需要人工在 VNC 重新登录 Google 账号", flush=True)
                else:
                    self._auto_restart_failures += 1
                    backoff = min(900.0, 180.0 * (2 ** min(self._auto_restart_failures - 1, 3)))
                    self._next_auto_restart_at = time.time() + backoff
                    print(f"[NovelAGY] 跨 24h 自动重开暂未成功 ({self.power.message})，将在 {int(backoff)}s 后重试", flush=True)
            except asyncio.CancelledError:
                raise
            except Exception as exc:
                self._auto_restart_failures += 1
                backoff = min(900.0, 180.0 * (2 ** min(self._auto_restart_failures - 1, 3)))
                self._next_auto_restart_at = time.time() + backoff
                print(f"[NovelAGY] 跨 24h 自动重开异常 ({type(exc).__name__}: {exc})，将在 {int(backoff)}s 后重试", flush=True)

        self._auto_restart_task = asyncio.create_task(_runner())

    def start_auto_restart_monitor(self) -> None:
        """启动常驻巡检协程：配合 auto_restart_on_reclaim + desired_running，在 24h 回收或重启后自动无缝拉起。"""
        if self._monitor_task and not self._monitor_task.done():
            return

        async def _monitor_loop() -> None:
            offline_streak = 0
            while True:
                await asyncio.sleep(120.0)
                try:
                    if not self._can_auto_restart():
                        offline_streak = 0
                        continue
                    if (self._start_task and not self._start_task.done()) or (self._auto_restart_task and not self._auto_restart_task.done()):
                        continue
                    if self._keepalive_task and not self._keepalive_task.done():
                        offline_streak = 0
                        continue
                    if await self.probe_tts_health(timeout=6.0) is not None:
                        offline_streak = 0
                        await self.ensure_keepalive_cell_attached()
                        continue
                    offline_streak += 1
                    if offline_streak >= 2 and time.time() >= self._next_auto_restart_at:
                        offline_streak = 0
                        self._schedule_auto_restart("常驻巡检确认离线", delay_sec=2.0)
                except asyncio.CancelledError:
                    raise
                except Exception:
                    pass

        self._monitor_task = asyncio.create_task(_monitor_loop())

    def _start_keepalive(self, purl: str, ptok: str, kernel_id: str = "", ep: str = "") -> None:
        if self._keepalive_task and not self._keepalive_task.done():
            self._keepalive_task.cancel()
        self._keepalive_task = asyncio.create_task(self._keepalive_loop(purl, ptok, kernel_id, ep=ep or self._active_endpoint))

    async def ensure_keepalive_cell_attached(self) -> dict[str, Any]:
        if (health := await self.probe_tts_health(timeout=4.0)) is None:
            return {"ok": False, "reason": "colab_offline"}
        if (proxy := await self._find_active_proxy()) is None:
            return {"ok": False, "reason": "no_active_proxy"}
        purl, ptok = proxy
        try:
            kernel_id = self._active_kernel_id = await _JupyterProxy(self.get_http_client(), purl, ptok).ensure_kernel(self._active_kernel_id)
        except Exception as exc:
            return {"ok": False, "reason": f"kernel_lookup_failed: {exc}"}
        vcnt = len(health.get("voices") or [])
        self._set_desired_running(True)
        self._auto_restart_failures, self._next_auto_restart_at = 0, 0.0
        self._set_power("running", f"Drama 3 已在线（{health.get('gpu_name') or 'NVIDIA L4'}，{vcnt} 个音色，三层保活运行中）")
        self._start_keepalive(purl, ptok, kernel_id, ep=self._active_endpoint)
        return {"ok": True, "endpoint": self._active_endpoint, "kernel_id": kernel_id, "proxy_url": purl, "voices_count": vcnt}

    async def _wait_tts_online(self, max_sec: float, interval: float, on_tick: Any = None) -> dict[str, Any] | None:
        deadline = time.time() + max_sec
        while time.time() < deadline:
            if self.power.state == "stopping":
                return None
            if (health := await self.probe_tts_health(timeout=4.0)) is not None:
                return health
            if on_tick is not None:
                on_tick()
            await asyncio.sleep(interval)
        return None

    async def _run_direct_l4_start_flow(self, assets_dir: Path) -> None:
        try:
            self._set_power("starting", "[1/4] 正在通过家宽沙盒申请 Colab L4 (24GB) GPU...")
            ep, purl, ptok = await self._assign_l4_runtime()
            self._active_endpoint, self._proxy_url, self._proxy_token = ep, purl, ptok
            if (health := await self.probe_tts_health(timeout=4.0)) is not None:
                self._set_power("running", f"开机成功！{health.get('gpu_name') or 'NVIDIA L4'} 已就绪，加载 {len(health.get('voices') or [])} 个音色")
                return self._start_keepalive(purl, ptok, self._active_kernel_id, ep=ep)

            jp = _JupyterProxy(self.get_http_client(), purl, ptok)
            self._set_power("starting", "[1/4] L4 已分配，等待 Jupyter 运行环境冷启动就绪...")
            await jp.wait_ready(max_sec=45.0)
            self._set_power("starting", "[1/4] L4 已就绪，正在同步配置并准备分片音色包...")
            bundle_tok, part_count = await asyncio.wait_for(self._upload_drama3_assets(jp, assets_dir), timeout=120.0)
            kernel_id = self._active_kernel_id = await jp.ensure_kernel()
            await asyncio.sleep(1.5)

            nb = json.loads((assets_dir / "Drama3_TTS_Distributable_Colab.ipynb").read_text(encoding="utf-8"))
            code_cells = ["".join(c.get("source") or []) for c in (nb.get("cells") or []) if c.get("cell_type") == "code"]
            if len(code_cells) < 4:
                raise RuntimeError("Drama3 笔记本代码单元数量不足")

            bdom = (os.environ.get("NOVELAGY_PANEL_BUNDLE_URL") or "https://claude.lunemys5.org/tts-panel").rstrip("/")
            bundle_bases = [f"{bdom}/internal-bundle/{bundle_tok}"] + ([f"https://118.89.172.171/tts-panel/internal-bundle/{bundle_tok}"] if "118.89.172.171" not in bdom else [])
            prep_code = (
                "import os, shutil, subprocess, tarfile, time, urllib.request\n"
                "for sub in ('', 'drama3_fast', 'private_voices', 'pending_voices', 'public_hub'): os.makedirs(os.path.join('/content/drama3_voices', sub), exist_ok=True)\n"
                "for c in ('/drama3_voices', os.path.join(os.getcwd(), 'drama3_voices')):\n"
                "    if c != '/content/drama3_voices' and os.path.isdir(c) and not os.path.exists('/content/drama3_voices/id_ed25519'): shutil.copytree(c, '/content/drama3_voices', dirs_exist_ok=True)\n"
                "for c in ('/drama3_runtime_cfg.json', os.path.join(os.getcwd(), 'drama3_runtime_cfg.json')):\n"
                "    if c != '/content/drama3_runtime_cfg.json' and os.path.isfile(c) and not os.path.isfile('/content/drama3_runtime_cfg.json'): shutil.copy2(c, '/content/drama3_runtime_cfg.json')\n"
                "if not shutil.which('cloudflared'): urllib.request.urlretrieve('https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64', '/usr/local/bin/cloudflared'); os.chmod('/usr/local/bin/cloudflared', 0o755)\n"
                f"bases, n_parts, bp = {bundle_bases!r}, {part_count}, '/tmp/drama3_assets_bundle.tar.gz'\n"
                "with open(bp, 'wb') as out_f:\n"
                "    for i in range(n_parts):\n"
                "        err = None\n"
                "        for att in range(4):\n"
                "            try:\n"
                "                chunk = urllib.request.urlopen(urllib.request.Request(f'{bases[att % len(bases)]}/{i}', headers={'User-Agent': 'Mozilla/5.0 Drama3Bootstrap/1.0'}), timeout=60).read()\n"
                "                out_f.write(chunk); print(f'同步音色分片 {i+1}/{n_parts} ({len(chunk)//1024} KB)', flush=True); err = None; break\n"
                "            except Exception as exc: err = exc; time.sleep(2)\n"
                "        if err is not None: raise err\n"
                "with tarfile.open(bp, 'r:gz') as tf: tf.extractall('/content/drama3_voices')\n"
                "os.remove(bp)\n"
                "if os.path.isfile('/content/drama3_voices/id_ed25519'): os.chmod('/content/drama3_voices/id_ed25519', 0o600)\n"
                "print('GPU:', subprocess.check_output(['nvidia-smi','--query-gpu=name,memory.total','--format=csv,noheader'], text=True).strip(), flush=True)\n"
            )
            for code, label, to in (
                (prep_code, "[1/4] 拉取音色包并校验 GPU", 360.0),
                (code_cells[1], "[2/4] 安装引擎与拉取权重", 600.0),
                (code_cells[2], "[3/4] 生成 Drama 3 服务端", 60.0),
                (code_cells[3].replace("FOREGROUND_LOG_STREAM = True", "FOREGROUND_LOG_STREAM = False"), "[4/4] 启动 Drama 3 与隧道预热", 420.0),
            ):
                await self._run_jupyter_cell(purl, ptok, kernel_id, code, label, timeout_sec=to)

            if (health := await self._wait_tts_online(54.0, 3.0)) is not None:
                self._auto_restart_failures, self._next_auto_restart_at = 0, 0.0
                self._set_power("running", f"开机成功！{health.get('gpu_name') or 'NVIDIA L4'} 已就绪，加载 {len(health.get('voices') or [])} 个音色")
                return self._start_keepalive(purl, ptok, kernel_id, ep=ep)
            if self.power.state != "stopping":
                self._set_power("error", "Colab 笔记本执行完毕，但 Drama 3 健康检查未就绪，请检查隧道配置")
        except PermissionError as pe:
            self._set_power("needs_login", str(pe))
        except asyncio.CancelledError:
            return
        except Exception as exc:
            if self._active_endpoint:
                with suppress(Exception):
                    await self._unassign_all_runtimes()
            detail = (str(exc) or f"{type(exc).__name__}").splitlines()[0][:180]
            self._set_power("error", f"自动开机异常：{detail}")

    async def _run_start_flow(self) -> None:
        assets_dir = self._assets_dir()
        if (assets_dir / "Drama3_TTS_Distributable_Colab.ipynb").is_file() and (assets_dir / "drama3_config.json").is_file():
            return await self._run_direct_l4_start_flow(assets_dir)
        async with self._op_lock:
            try:
                page = await self._ensure_browser_page()
                if not (nb_url := str(self._config.get("notebook_url") or "")):
                    return self._set_power("error", "未配置 Colab 笔记本链接")
                self._set_power("starting", "正在家宽沙盒中加载 Drama 3 Colab 笔记本...")
                await self._goto_notebook_and_wait(page, nb_url)
                sign_in = page.locator("a:has-text('Sign in'), button:has-text('Sign in'), a:has-text('登录')")
                if await sign_in.count() > 0 and await sign_in.first.is_visible():
                    raise PermissionError("Colab 处于未登录状态，请先在沙盒 VNC 桌面登录 Google 账号")
                await self._read_quota_from_context(page=page)
                self._set_power("starting", "已进入笔记本，正在触发全部运行（Ctrl+F9）...")
                with suppress(Exception):
                    await page.mouse.click(500, 300)
                await page.keyboard.press("Control+F9")
                await asyncio.sleep(2.0)
                for _ in range(3):
                    for label in ("Run anyway", "仍然运行", "OK", "确定"):
                        btn = page.locator(f"button:has-text('{label}'), mwc-button:has-text('{label}')")
                        with suppress(Exception):
                            if await btn.count() > 0 and await btn.first.is_visible():
                                await btn.first.click(timeout=2000); await asyncio.sleep(1.5)
                start_t = time.time()

                def _tick() -> None:
                    if self._is_login_or_challenge_url(page.url):
                        raise PermissionError("Colab 运行过程中需要 Google 人工授权/验证，请在沙盒 VNC 确认")
                    self._set_power("starting", f"L4 显卡正在加载 Drama 3 模型并打通隧道（已等待 {int(time.time() - start_t)}s）...")

                if (health := await self._wait_tts_online(360.0, 5.0, _tick)) is not None:
                    self._set_power("running", f"开机成功！{health.get('gpu_name') or 'GPU'} 已就绪，加载 {len(health.get('voices') or [])} 个音色")
                    if not bool(self._config.get("keep_browser_alive", True)):
                        await self._close_browser()
                    return
                if self.power.state != "stopping":
                    self._set_power("error", "等待 Drama 3 启动超时（6 分钟），请检查 Colab 额度或 VNC 画面")
            except PermissionError as pe:
                self._set_power("needs_login", str(pe)); await self._close_browser()
            except Exception as exc:
                self._set_power("error", f"自动开机异常：{exc}")

    # MARK: - 一键关机与按需 VNC 登录

    async def shutdown_colab(self) -> dict[str, Any]:
        self._set_desired_running(False)
        self._auto_restart_failures, self._next_auto_restart_at = 0, 0.0
        self._set_power("stopping", "正在彻底销毁 Colab GPU 运行时...")
        for t in (self._auto_restart_task, self._keepalive_task, self._start_task):
            if t and not t.done():
                t.cancel()
        self._auto_restart_task = self._keepalive_task = None

        api_shutdown_ok = False
        if self.tts_base_url:
            with suppress(Exception):
                api_shutdown_ok = (await self.get_http_client().post(f"{self.tts_base_url}/v1/admin/shutdown", headers=self._tts_headers(), timeout=6.0)).status_code == 200
        try:
            unassigned = await self._unassign_all_runtimes()
        except Exception:
            unassigned = 0

        msg = (
            f"已强制释放 {unassigned} 台 Colab GPU 运行时（停止计费）" if unassigned > 0
            else ("已发送 runtime.unassign() 释放 Colab GPU" if api_shutdown_ok else "当前无运行中的 Colab GPU 实例")
        )
        self._set_power("idle", msg)
        return {"ok": True, "api_shutdown_sent": api_shutdown_ok, "unassigned_count": unassigned, "status": await self.get_status()}

    def start_login_vnc(self) -> dict[str, Any]:
        self.stop_login_vnc()
        profile_dir = str(self._config.get("profile_dir") or "/workspace/.chrome-data")
        Path(profile_dir).mkdir(parents=True, exist_ok=True)
        env = {**os.environ, "DISPLAY": ":99", "PLAYWRIGHT_BROWSERS_PATH": "/workspace/.cache/ms-playwright"}
        pw_root = Path(env["PLAYWRIGHT_BROWSERS_PATH"])
        chrome_bin = next((str(c) for pat in ("chromium-*/chrome-linux64/chrome", "chromium-*/chrome-linux/chrome") for c in sorted(pw_root.glob(pat), reverse=True) if c.is_file()), "") if pw_root.is_dir() else ""

        p_xvfb = subprocess.Popen(["Xvfb", ":99", "-screen", "0", "1280x800x24", "-nolisten", "tcp"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env)
        time.sleep(0.8)
        self._vnc_procs = [
            p_xvfb,
            subprocess.Popen(["x11vnc", "-display", ":99", "-nopw", "-forever", "-shared", "-rfbport", "5900", "-localhost"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env),
            subprocess.Popen(["websockify", "--web=/usr/share/novnc", "127.0.0.1:6080", "127.0.0.1:5900"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env),
        ]
        if chrome_bin:
            nb_url = str(self._config.get("notebook_url") or "https://colab.research.google.com/")
            self._vnc_procs.append(subprocess.Popen(
                [chrome_bin, "--no-sandbox", "--disable-dev-shm-usage", "--disable-gpu", f"--user-data-dir={profile_dir}", "--window-position=0,0", "--window-size=1280,800", "--no-first-run", "--password-store=basic", "--use-mock-keychain", "--disable-blink-features=AutomationControlled", nb_url],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env,
            ))
        return {"ok": True, "vnc_port": 6080, "chrome_launched": bool(chrome_bin)}

    def stop_login_vnc(self) -> dict[str, Any]:
        for p in self._vnc_procs:
            with suppress(Exception):
                if p.poll() is None:
                    p.terminate()
                    try:
                        p.wait(timeout=2)
                    except Exception:
                        p.kill()
        self._vnc_procs = []
        return {"ok": True}

    # MARK: - 音色工坊：扫描、提纯、离线 ASR、热重载与反向备份

    def _validate_voice_id(self, voice_id: str) -> str:
        vid = (voice_id or "").strip()
        if not _VOICE_ID_RE.match(vid):
            raise ValueError("音色 ID 仅支持 2~40 位英文字母、数字、下划线或短横线（例如 fangyuan）")
        return vid

    @staticmethod
    def _probe_wav_duration_sec(path: Path) -> float:
        with suppress(Exception):
            if path.suffix.lower() == ".wav":
                with wave.open(str(path), "rb") as wf:
                    return round(wf.getnframes() / float(wf.getframerate() or 44100), 2)
        if shutil.which("ffprobe"):
            with suppress(Exception):
                out = subprocess.check_output(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "default=noprint_wrappers=1:nokey=1", str(path)], text=True, timeout=10).strip()
                if out:
                    return round(float(out), 2)
        return 0.0

    def _cached_duration(self, path: Path, st: os.stat_result) -> float:
        key = (str(path), st.st_mtime_ns, st.st_size)
        if key not in self._dur_cache:
            self._dur_cache[key] = self._probe_wav_duration_sec(path)
        return self._dur_cache[key]

    def _voice_scan_dirs(self) -> list[tuple[Path, str]]:
        ad = self._assets_dir()
        return [(ad, "custom"), (ad / "public_hub", "public"), (ad / "drama3_fast", "builtin"), (ad / "private_voices", "private")]

    @staticmethod
    def _read_json_safe(path: Path) -> dict[str, Any]:
        with suppress(Exception):
            if path.is_file() and isinstance(data := json.loads(path.read_text(encoding="utf-8")), dict):
                return data
        return {}

    def list_custom_voices(self) -> list[dict[str, Any]]:
        """全量扫描沙盒 4 层音色目录（含 mtime+size 缓存的时长元数据，毫秒级返回）。"""
        ad = self._assets_dir()
        if not ad.is_dir():
            return []
        pub_raw = self._read_json_safe(ad / "voices_meta.json")
        pub_meta = pub_raw.get("voices") if isinstance(pub_raw.get("voices"), dict) else pub_raw
        priv_meta = self._read_json_safe(ad / "private_voices" / "private_meta.json")

        voices, seen = [], set()
        for folder, source in self._voice_scan_dirs():
            if not folder.is_dir():
                continue
            for ext in ("*.wav", "*.mp3"):
                for fp in sorted(folder.glob(ext)):
                    stem = fp.stem
                    if stem in seen:
                        continue
                    seen.add(stem)
                    tp = next((p for p in (folder / f"{stem}_transcript.txt", folder / f"{stem}.txt") if p.is_file()), None)
                    me = priv_meta.get(stem) if source == "private" else (pub_meta.get(stem) or pub_meta.get(stem.split("_")[0]) if isinstance(pub_meta, dict) else None)
                    dname = (str(me.get("display_name") or me.get("title") or me.get("name") or stem).strip() or stem) if isinstance(me, dict) else (me.strip() if isinstance(me, str) and me.strip() else stem)
                    st = fp.stat()
                    voices.append({
                        "voice_id": stem, "display_name": dname, "source": source, "filename": fp.name,
                        "transcript": tp.read_text(encoding="utf-8", errors="replace").strip() if tp else "",
                        "duration_sec": self._cached_duration(fp, st), "size_bytes": st.st_size, "updated_at": st.st_mtime,
                    })
        voices.sort(key=lambda x: (-float(x["updated_at"]), x["voice_id"]))
        return voices

    def get_custom_voice_audio_path(self, voice_id: str) -> Path | None:
        vid = self._validate_voice_id(voice_id)
        return next((cand for folder, _ in self._voice_scan_dirs() for ext in (".wav", ".mp3") if (cand := folder / f"{vid}{ext}").is_file()), None)

    def _prepare_reference_wav_ex(
        self, raw_bytes: bytes, filename: str, out_wav: Path,
        start_sec: float | None = None, end_sec: float | None = None, remove_bgm: bool = True,
    ) -> tuple[float, bool]:
        """裁剪音频、可选执行 UVR5 ONNX 提取纯干声并规范化为 44.1kHz 单声道 WAV。"""
        if not raw_bytes or len(raw_bytes) < 256:
            raise ValueError("上传的音频文件为空或已损坏")
        if not (ffmpeg := shutil.which("ffmpeg")):
            raise RuntimeError("服务端未安装 ffmpeg，无法自动处理音频")
        s_sec = max(0.0, float(start_sec)) if start_sec is not None else None
        e_sec = max(0.0, float(end_sec)) if end_sec is not None else None
        if s_sec is not None and e_sec is not None and e_sec <= s_sec:
            raise ValueError("结束秒数必须大于开始秒数")
        manual, clip_start = (s_sec is not None or e_sec is not None), (s_sec or 0.0)
        clip_dur = min(22.0, (e_sec - clip_start) if e_sec is not None else 18.0) if manual else 18.0
        if manual and clip_dur < 1.5:
            raise ValueError("截取片段过短，请至少截取 2 秒以上的清晰人声")
        suffix = (Path(filename or "voice.mp3").suffix.lower() or ".bin")[:8]

        def _ff(src_p: Path, dst_p: Path, *, ch: int, ss: float | None = None, dur: float | None = None, af: str | None = None) -> bool:
            cmd = [ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-y"]
            if ss and ss > 0:
                cmd += ["-ss", f"{ss:.3f}"]
            cmd += ["-i", str(src_p)]
            if af:
                cmd += ["-af", af]
            if dur is not None:
                cmd += ["-t", f"{dur:.3f}"]
            cmd += ["-ac", str(ch), "-ar", "44100", "-c:a", "pcm_s16le", str(dst_p)]
            return subprocess.run(cmd, capture_output=True).returncode == 0 and dst_p.is_file() and dst_p.stat().st_size > 4096

        with tempfile.TemporaryDirectory(prefix="novelagy_voice_") as tmp:
            in_path = Path(tmp) / f"input{suffix}"
            in_path.write_bytes(raw_bytes)
            src, trimmed, separated = in_path, False, False

            model_path = self._assets_dir() / "models" / "Kim_Vocal_2.onnx"
            if remove_bgm and model_path.is_file():
                clip_st, voc_st = Path(tmp) / "clip_stereo.wav", Path(tmp) / "vocals_stereo.wav"
                if _ff(in_path, clip_st, ch=2, ss=clip_start if manual else None, dur=clip_dur):
                    try:
                        from vocal_separator import separate_wav_file_isolated
                        separate_wav_file_isolated(model_path, clip_st, voc_st)
                        if voc_st.is_file() and voc_st.stat().st_size > 4096:
                            src, trimmed, separated = voc_st, True, True
                    except Exception as exc:
                        print(f"[NovelAGY] 人声分离失败，降级原音: {exc}", flush=True)

            tmp_out = Path(tmp) / "out.wav"
            ss_arg, dur_arg = (None if trimmed else (clip_start if manual else None)), (None if trimmed else clip_dur)
            ok = False
            if not manual:
                ok = _ff(src, tmp_out, ch=1, ss=ss_arg, dur=dur_arg, af="silenceremove=start_periods=1:start_silence=0.1:start_threshold=-42dB,loudnorm=I=-16:TP=-1.5:LRA=11")
                if ok and self._probe_wav_duration_sec(tmp_out) < 2.0:
                    ok = False
            if not ok:
                ok = _ff(src, tmp_out, ch=1, ss=ss_arg, dur=dur_arg, af="loudnorm=I=-16:TP=-1.5:LRA=11") or _ff(src, tmp_out, ch=1, ss=ss_arg, dur=dur_arg)
            if not ok:
                raise RuntimeError("音频解码失败，请确认上传的是有效的 MP3 / WAV / M4A 文件")
            if (dur := self._probe_wav_duration_sec(tmp_out)) < 1.5:
                raise ValueError(f"裁切后的有效音频仅 {dur:.1f} 秒，请调整起止秒数")
            out_wav.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(tmp_out, out_wav)
            return dur, separated

    def _prepare_reference_wav(self, raw_bytes: bytes, filename: str, out_wav: Path, start_sec: float | None = None, end_sec: float | None = None, remove_bgm: bool = False) -> float:
        return self._prepare_reference_wav_ex(raw_bytes, filename, out_wav, start_sec, end_sec, remove_bgm)[0]

    def _transcribe_wav_offline(self, wav_path: Path) -> str:
        if not (ffmpeg := shutil.which("ffmpeg")):
            raise RuntimeError("服务端未安装 ffmpeg，无法解码音频进行离线识别")
        cache_dir = Path("/workspace/.cache/whisper") if Path("/workspace").is_dir() else (self.config_path.parent / ".whisper_cache")
        cache_dir.mkdir(parents=True, exist_ok=True)
        worker = (
            "import json, subprocess, sys\nwav_path, cache_dir, ffmpeg = sys.argv[1:4]\n"
            "try:\n    import numpy as np; from faster_whisper import WhisperModel\n"
            "except Exception as exc:\n    print(json.dumps({'error': '未填写参考台词，且服务端暂未安装离线语音识别引擎（faster-whisper），请手动输入该片段台词', 'detail': str(exc)}, ensure_ascii=False)); sys.exit(3)\n"
            "proc = subprocess.run([ffmpeg, '-nostdin', '-hide_banner', '-loglevel', 'error', '-i', wav_path, '-ac', '1', '-ar', '16000', '-f', 'f32le', 'pipe:1'], capture_output=True, check=True)\n"
            "audio = np.frombuffer(proc.stdout, dtype=np.float32).copy()\n"
            "if audio.size < 1600: print(json.dumps({'error': '音频解码后无有效内容'}, ensure_ascii=False)); sys.exit(4)\n"
            "segs, _ = WhisperModel('small', device='cpu', compute_type='int8', cpu_threads=2, download_root=cache_dir).transcribe(audio, beam_size=3, vad_filter=True, initial_prompt='以下是清晰的人声旁白或对话，请准确输出标点符号。')\n"
            "print(json.dumps({'text': ''.join(s.text for s in segs).strip()}, ensure_ascii=False))\n"
        )
        proc = subprocess.run([sys.executable, "-c", worker, str(wav_path), str(cache_dir), ffmpeg], capture_output=True, text=True, timeout=240)
        lines = [ln.strip() for ln in (proc.stdout or "").splitlines() if ln.strip()]
        payload = {}
        with suppress(Exception):
            payload = json.loads(lines[-1]) if lines else {}
        if proc.returncode != 0:
            raise RuntimeError(str(payload.get("error") or "").strip() or f"离线识别失败 ({proc.returncode}): {(proc.stderr or proc.stdout or '')[-300:]}")
        if not (text := str(payload.get("text") or "").strip()):
            raise RuntimeError("自动识别未检测到有效人声台词，请检查裁剪区间或手动填写")
        return text

    async def _find_active_proxy(self) -> tuple[str, str] | None:
        if self._proxy_url and self._proxy_token:
            if self._active_endpoint and self._proxy_token_expires_at > 0 and time.time() >= self._proxy_token_expires_at - 300.0:
                with suppress(Exception):
                    if refreshed := await self._refresh_proxy_token(self._active_endpoint):
                        return refreshed[0], refreshed[1]
            return self._proxy_url, self._proxy_token
        async with self._op_lock:
            try:
                await self._ensure_browser_page()
                if hit := await self._find_gpu_assignment(self._pw_context, allow_any=True):
                    self._active_endpoint, self._proxy_url, self._proxy_token = hit
                    return self._proxy_url, self._proxy_token
            except Exception:
                return None
            finally:
                await self._close_browser()
        return None

    async def _hot_sync_voice_to_colab(
        self, voice_id: str, wav_path: Path | None, txt_path: Path | None,
        delete: bool = False, subdir: str = "", delete_voice_ids: list[str] | None = None, sync_meta: bool = True,
    ) -> bool:
        if await self.probe_tts_health(timeout=3.0) is None or not (proxy := await self._find_active_proxy()):
            return False
        jp, clean_sub = _JupyterProxy(self.get_http_client(), *proxy), subdir.strip().strip("/")
        with suppress(Exception):
            async def _del_everywhere(vid: str, tsub: str) -> None:
                for sb in ([tsub] if tsub else ["", "drama3_fast", "public_hub"]):
                    rdir = f"drama3_voices/{sb}" if sb else "drama3_voices"
                    for fn in (f"{vid}.wav", f"{vid}.mp3", f"{vid}_transcript.txt", f"{vid}.txt"):
                        await jp.delete(f"{rdir}/{fn}")

            priv_sub = clean_sub if clean_sub == "private_voices" else ""
            for old_vid in (delete_voice_ids or []):
                if old_vid:
                    await _del_everywhere(old_vid, priv_sub)
            if delete:
                await _del_everywhere(voice_id, priv_sub)
            else:
                dest_dir = f"drama3_voices/{clean_sub}" if clean_sub else "drama3_voices"
                await jp.mkdir("drama3_voices")
                if clean_sub:
                    await jp.mkdir(dest_dir)
                for fp in (wav_path, txt_path):
                    if fp and fp.is_file() and not await jp.put_bytes(f"{dest_dir}/{fp.name}", fp.read_bytes()):
                        return False
            if sync_meta and (meta_local := self._assets_dir() / "voices_meta.json").is_file():
                await jp.put_bytes("drama3_voices/voices_meta.json", meta_local.read_bytes())
            if self.tts_base_url:
                return (await self.get_http_client().post(f"{self.tts_base_url}/v1/voices/reload", headers=self._tts_headers(), timeout=90.0)).status_code == 200
        return False

    async def clone_voice(self, voice_id: str, filename: str, raw_bytes: bytes, transcript: str = "", start_sec: float | None = None, end_sec: float | None = None) -> dict[str, Any]:
        vid, ad = self._validate_voice_id(voice_id), self._assets_dir()
        ad.mkdir(parents=True, exist_ok=True)
        wav_path, txt_path = ad / f"{vid}.wav", ad / f"{vid}_transcript.txt"
        dur = await asyncio.to_thread(self._prepare_reference_wav, raw_bytes, filename, wav_path, start_sec, end_sec)
        final_tr, auto_tr = (transcript or "").strip(), False
        if not final_tr:
            try:
                final_tr, auto_tr = await asyncio.to_thread(self._transcribe_wav_offline, wav_path), True
            except Exception:
                wav_path.unlink(missing_ok=True)
                raise
        txt_path.write_text(final_tr + "\n", encoding="utf-8")
        hot = await self._hot_sync_voice_to_colab(vid, wav_path, txt_path, delete=False)
        st = wav_path.stat()
        msg = f"音色「{vid}」炼制成功（{dur:.1f}s）并已热加载到在线 Colab，立即可用！" if hot else f"音色「{vid}」已永久保存（{dur:.1f}s），下次 Colab 开机自动加载！"
        return {
            "ok": True, "auto_transcribed": auto_tr, "hot_reloaded": hot, "message": msg, "voices": self.list_custom_voices(),
            "voice": {"voice_id": vid, "filename": wav_path.name, "transcript": final_tr, "duration_sec": dur, "size_bytes": st.st_size, "updated_at": st.st_mtime},
        }

    async def delete_custom_voice(self, voice_id: str) -> dict[str, Any]:
        vid, deleted, del_sub = self._validate_voice_id(voice_id), False, ""
        for folder, source in self._voice_scan_dirs():
            if not folder.is_dir():
                continue
            hit = False
            for fn in (f"{vid}.wav", f"{vid}.mp3", f"{vid}_transcript.txt", f"{vid}.txt"):
                if (fp := folder / fn).is_file():
                    fp.unlink()
                    deleted = hit = True
            if hit and source == "private" and not del_sub:
                del_sub = "private_voices"
        hot = await self._hot_sync_voice_to_colab(vid, None, None, delete=True, subdir=del_sub) if deleted else False
        return {"ok": True, "deleted": deleted, "hot_reloaded": hot, "voices": self.list_custom_voices()}

    def schedule_backup_from_colab(self) -> None:
        if not self._backup_task or self._backup_task.done():
            self._backup_task = asyncio.create_task(self.backup_voice_state_from_colab())

    async def backup_voice_state_from_colab(self) -> bool:
        if not (proxy := await self._find_active_proxy()):
            return False
        jp, ad = _JupyterProxy(self.get_http_client(), *proxy), self._assets_dir()
        ad.mkdir(parents=True, exist_ok=True)
        with suppress(Exception):
            for top in ("api_keys.json", "voices_meta.json"):
                await jp.download_file(f"drama3_voices/{top}", ad / top)
            for sub in ("private_voices", "pending_voices", "drama3_fast", "public_hub"):
                local_sub = ad / sub
                local_sub.mkdir(parents=True, exist_ok=True)
                remote_names: set[str] = set()
                for it in await jp.list_dir(f"drama3_voices/{sub}"):
                    if it.get("type") == "file" and (fname := str(it.get("name") or "")):
                        remote_names.add(fname)
                        dst = local_sub / fname
                        if not (dst.is_file() and isinstance(it.get("size"), int) and dst.stat().st_size == it["size"]):
                            await jp.download_file(f"drama3_voices/{sub}/{fname}", dst)
                if sub in ("private_voices", "pending_voices"):
                    for fp in list(local_sub.iterdir()):
                        if fp.is_file() and fp.name not in remote_names:
                            fp.unlink(missing_ok=True)
            return True
        return False
