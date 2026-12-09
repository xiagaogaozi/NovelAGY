"""家宽沙盒 Colab 控制器：查询 GPU/显存/真实计算单元额度、自动开机、远程一键关机与按需 VNC 登录。"""

from __future__ import annotations

import asyncio
import base64
import hashlib
import json
import os
import re
import subprocess
import time
import uuid
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import httpx


def _strip_xssi(text: str) -> Any:
    s = (text or "").strip()
    if s.startswith(")]}'"):
        s = s[s.find("\n") + 1 :] if "\n" in s else s[4:]
    return json.loads(s.strip())


# 常见 Colab GPU 每小时参考计算单元消耗（用于实时估算本次开销）
_GPU_CU_PER_HOUR = {
    "L4": 2.33,
    "T4": 1.96,
    "V100": 5.36,
    "A100": 11.77,
    "H100": 15.0,
}

DEFAULT_COLAB_CONFIG: dict[str, Any] = {
    "notebook_url": "https://colab.research.google.com/drive/1bJbbi22RUENkHyRl6LJbO_vLQ3My92PJ",
    "tts_base_url": "https://claude.lunemys5.org/tts",
    "tts_api_key": "",
    "default_voice": "mucheng",
    "profile_dir": "/workspace/.chrome-data",
    "keep_browser_alive": True,
    "last_known_cu_balance": None,
    "last_known_tier": "",
    "last_quota_checked_at": 0.0,
}


def _estimate_cu_rate(gpu_name: str) -> float:
    upper = (gpu_name or "").upper()
    for key, rate in _GPU_CU_PER_HOUR.items():
        if key in upper:
            return rate
    return 2.33


@dataclass
class ColabPowerState:
    state: str = "idle"  # idle | starting | running | stopping | needs_login | error
    message: str = ""
    updated_at: float = 0.0


class ColabController:
    """管理家宽沙盒内的持久化 Chromium 与 Drama 3 Colab 运行时生命周期。"""

    def __init__(self, config_path: Path) -> None:
        self.config_path = config_path
        self._config: dict[str, Any] = self._load_config()
        self.power = ColabPowerState()
        self._op_lock = asyncio.Lock()
        self._start_task: asyncio.Task[Any] | None = None
        self._keepalive_task: asyncio.Task[Any] | None = None
        self._active_endpoint: str = ""
        self._active_kernel_id: str = ""
        self._proxy_url: str = ""
        self._proxy_token: str = ""
        # 保持运行期的持久化 Playwright 句柄，避免 Pro+ 关闭浏览器后断连
        self._pw_manager: Any = None
        self._pw_context: Any = None
        self._pw_page: Any = None
        self._vnc_procs: list[subprocess.Popen[Any]] = []

    def _load_config(self) -> dict[str, Any]:
        cfg = dict(DEFAULT_COLAB_CONFIG)
        if self.config_path.is_file():
            try:
                loaded = json.loads(self.config_path.read_text(encoding="utf-8"))
                if isinstance(loaded, dict):
                    cfg.update(loaded)
            except Exception:
                pass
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

    def get_public_config(self) -> dict[str, Any]:
        key = self.tts_api_key
        masked = f"{key[:4]}****{key[-4:]}" if len(key) >= 10 else ("已配置" if key else "")
        return {
            "notebook_url": self._config.get("notebook_url", ""),
            "tts_base_url": self.tts_base_url,
            "has_api_key": bool(key),
            "api_key_masked": masked,
            "default_voice": self.default_voice,
            "keep_browser_alive": bool(self._config.get("keep_browser_alive", True)),
        }

    def update_config(self, updates: dict[str, Any]) -> dict[str, Any]:
        allowed = {"notebook_url", "tts_base_url", "tts_api_key", "default_voice", "keep_browser_alive"}
        for k, v in updates.items():
            if k not in allowed or v is None:
                continue
            if k == "tts_api_key" and isinstance(v, str) and not v.strip():
                continue
            self._config[k] = v.strip() if isinstance(v, str) else v
        self._save_config()
        return self.get_public_config()

    def _set_power(self, state: str, message: str) -> None:
        self.power = ColabPowerState(state=state, message=message, updated_at=time.time())

    # MARK: - 状态查询与健康探测

    async def probe_tts_health(self, timeout: float = 4.0) -> dict[str, Any] | None:
        base = self.tts_base_url
        if not base:
            return None
        headers: dict[str, str] = {}
        if self.tts_api_key:
            headers["Authorization"] = f"Bearer {self.tts_api_key}"
        try:
            async with httpx.AsyncClient(timeout=timeout, follow_redirects=True) as client:
                resp = await client.get(f"{base}/v1/health", headers=headers)
                if resp.status_code == 200:
                    data = resp.json()
                    if isinstance(data, dict) and data.get("status") == "ok":
                        return data
        except Exception:
            return None
        return None

    async def get_status(self) -> dict[str, Any]:
        health = await self.probe_tts_health(timeout=4.0)
        online = health is not None
        gpu_name = str(health.get("gpu_name") or "") if health else ""
        uptime_sec = float(health.get("uptime_sec") or 0.0) if health else 0.0
        vram_used_mb = int(health.get("vram_used_mb") or 0) if health else 0
        vram_total_mb = int(health.get("vram_total_mb") or 0) if health else 0
        voices = list(health.get("voices") or []) if health else []

        cu_rate = _estimate_cu_rate(gpu_name or "L4")
        session_cu = round((uptime_sec / 3600.0) * cu_rate, 2) if online and uptime_sec > 0 else 0.0

        if online and self.power.state in ("idle", "starting"):
            self._set_power("running", f"Drama 3 已在线（{gpu_name or 'GPU'}）")
        elif not online and self.power.state == "running":
            self._set_power("idle", "Colab 运行时已离线")

        known_balance = self._config.get("last_known_cu_balance")
        estimated_remaining: float | None = None
        if isinstance(known_balance, (int, float)):
            estimated_remaining = round(max(0.0, float(known_balance) - session_cu), 2)

        return {
            "online": online,
            "power_state": self.power.state,
            "power_message": self.power.message,
            "gpu_name": gpu_name,
            "vram_used_mb": vram_used_mb,
            "vram_total_mb": vram_total_mb,
            "uptime_sec": uptime_sec,
            "estimated_session_cu": session_cu,
            "cu_balance": known_balance,
            "estimated_remaining_cu": estimated_remaining,
            "subscription_tier": self._config.get("last_known_tier") or "",
            "quota_checked_at": self._config.get("last_quota_checked_at") or 0.0,
            "voices": voices,
            "browser_active": self._pw_context is not None,
            "vnc_running": any(p.poll() is None for p in self._vnc_procs),
            "config": self.get_public_config(),
        }

    # MARK: - 持久化家宽浏览器管理

    async def _close_browser(self) -> None:
        try:
            if self._pw_context is not None:
                await self._pw_context.close()
        except Exception:
            pass
        try:
            if self._pw_manager is not None:
                await self._pw_manager.stop()
        except Exception:
            pass
        self._pw_page = None
        self._pw_context = None
        self._pw_manager = None

    async def _ensure_browser_page(self) -> Any:
        if self._pw_page is not None:
            try:
                _ = self._pw_page.url
                return self._pw_page
            except Exception:
                await self._close_browser()

        # 若登录用的 VNC Chrome 仍占用持久化目录，自动关闭 VNC 以无缝接管最新登录态
        if any(p.poll() is None for p in self._vnc_procs):
            self.stop_login_vnc()
            await asyncio.sleep(0.8)

        os.environ.setdefault("PLAYWRIGHT_BROWSERS_PATH", "/workspace/.cache/ms-playwright")
        from playwright.async_api import async_playwright

        profile_dir = str(self._config.get("profile_dir") or "/workspace/.chrome-data")
        Path(profile_dir).mkdir(parents=True, exist_ok=True)
        # 若没有存活的浏览器进程占用该目录，清理可能残留的锁文件
        for lock_name in ("SingletonLock", "SingletonSocket", "SingletonCookie"):
            lock_path = Path(profile_dir) / lock_name
            if lock_path.exists() or lock_path.is_symlink():
                try:
                    lock_path.unlink()
                except Exception:
                    pass

        pw = await async_playwright().start()
        ctx = await pw.chromium.launch_persistent_context(
            user_data_dir=profile_dir,
            channel="chromium",
            headless=True,
            viewport={"width": 1440, "height": 900},
            locale="en-US",
            args=[
                "--no-sandbox",
                "--disable-dev-shm-usage",
                "--disable-gpu",
                "--disable-blink-features=AutomationControlled",
                "--renderer-process-limit=4",
            ],
        )
        page = ctx.pages[0] if ctx.pages else await ctx.new_page()
        self._pw_manager = pw
        self._pw_context = ctx
        self._pw_page = page
        return page

    async def _read_quota_from_context(self, page: Any | None = None) -> dict[str, Any]:
        """直接通过已登录的浏览器会话上下文请求 Colab /tun/m/ccu-info?authuser=0 读取真实计算单元余额。"""
        result: dict[str, Any] = {}
        ctx = self._pw_context
        if ctx is not None:
            try:
                resp = await ctx.request.get(
                    "https://colab.research.google.com/tun/m/ccu-info?authuser=0",
                    headers={"X-Colab-Tunnel": "Google", "Accept": "application/json"},
                    timeout=20000,
                )
                final_url = resp.url or ""
                if self._is_login_or_challenge_url(final_url) or resp.status in (401, 403):
                    return {"needs_login": True}
                if resp.status == 200:
                    text = await resp.text()
                    if text.startswith(")]}'"):
                        text = text[text.find("\n") + 1 :] if "\n" in text else text[4:]
                    data = json.loads(text.strip())
                    if isinstance(data, dict):
                        for k in ("currentBalance", "computeUnitsBalance", "balance"):
                            val = data.get(k)
                            if isinstance(val, (int, float)):
                                result["cu_balance"] = round(float(val), 2)
                                break
                        rate = data.get("consumptionRateHourly")
                        if isinstance(rate, (int, float)):
                            result["consumption_rate_hourly"] = round(float(rate), 2)
                        tier = data.get("subscriptionTier") or data.get("tier") or ""
                        gpus = data.get("eligibleGpus")
                        if not tier and isinstance(gpus, list) and gpus:
                            tier = "可用 GPU: " + "/".join(str(g) for g in gpus[:5])
                        if tier:
                            result["tier"] = str(tier)
                    elif isinstance(data, list) and data and isinstance(data[0], (int, float)):
                        result["cu_balance"] = round(float(data[0]), 2)
            except Exception:
                pass

        # 兜底：若页面已加载，从页面可见文本抓取类似 "92.45 compute units" / "92.45 个计算单元"
        if "cu_balance" not in result and page is not None:
            try:
                body_text = await page.inner_text("body")
                m = re.search(r"(\d+(?:\.\d+)?)\s*(?:compute units|计算单元)", body_text, flags=re.I)
                if m:
                    result["cu_balance"] = round(float(m.group(1)), 2)
            except Exception:
                pass

        if "cu_balance" in result:
            self._config["last_known_cu_balance"] = result["cu_balance"]
            self._config["last_quota_checked_at"] = time.time()
            if result.get("tier"):
                self._config["last_known_tier"] = result["tier"]
            self._save_config()
        return result

    def _is_login_or_challenge_url(self, url: str) -> bool:
        low = (url or "").lower()
        return any(k in low for k in ("accounts.google.com", "servicelogin", "challenge", "sorry/index"))

    # MARK: - 仅刷新额度（不启动 GPU，零消耗，直接调 ccu-info 2 秒返回）

    async def refresh_quota(self) -> dict[str, Any]:
        async with self._op_lock:
            was_open = self._pw_context is not None
            try:
                page = await self._ensure_browser_page()
                quota = await self._read_quota_from_context(page=None)
                if quota.get("needs_login"):
                    self._set_power("needs_login", "需要人工在沙盒 VNC 桌面登录一次 Google 账号")
                    if not was_open:
                        await self._close_browser()
                    return {"ok": False, "needs_login": True, "message": self.power.message}
                if "cu_balance" not in quota:
                    nb_url = str(self._config.get("notebook_url") or "https://colab.research.google.com/")
                    await page.goto(nb_url, wait_until="commit", timeout=35000)
                    await asyncio.sleep(5.0)
                    if self._is_login_or_challenge_url(page.url):
                        self._set_power("needs_login", "需要人工在沙盒 VNC 桌面登录一次 Google 账号")
                        if not was_open:
                            await self._close_browser()
                        return {"ok": False, "needs_login": True, "message": self.power.message}
                    quota = await self._read_quota_from_context(page=page)
                if not was_open:
                    await self._close_browser()
                return {"ok": True, "quota": quota, "status": await self.get_status()}
            except Exception as exc:
                first_line = (str(exc) or "").splitlines()[0][:180]
                if not was_open:
                    await self._close_browser()
                return {"ok": False, "message": f"刷新额度失败：{first_line}"}

    # MARK: - 一键远程开机（优先走 Colab 官方 L4 直连 + Jupyter Kernel，零弹窗）

    async def start_colab(self, wait_ready: bool = False) -> dict[str, Any]:
        if await self.probe_tts_health(timeout=3.0) is not None:
            self._set_power("running", "Drama 3 已在线，无需重复开机")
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

    def _assets_dir(self) -> Path:
        return self.config_path.parent / ".drama3_assets"

    async def _assign_l4_runtime(self) -> tuple[str, str, str]:
        """使用沙盒持久化登录态，通过 Colab 官方 /tun/m/assign 两步握手分配或复用 L4 24GB 运行时。"""
        hdrs = {"X-Colab-Tunnel": "Google", "Accept": "application/json"}
        async with self._op_lock:
            await self._ensure_browser_page()
            ctx = self._pw_context
            try:
                # 1. 先检查当前账号是否已有在线 L4 实例可复用
                r_list = await ctx.request.get(
                    "https://colab.research.google.com/tun/m/assignments?authuser=0",
                    headers=hdrs,
                    timeout=20000,
                )
                if r_list.status in (401, 403) or self._is_login_or_challenge_url(r_list.url or ""):
                    raise PermissionError("Google 登录已失效，请在沙盒 VNC 桌面重新登录一次")
                if r_list.status == 200:
                    adata = _strip_xssi(await r_list.text())
                    for item in adata.get("assignments") or []:
                        acc = str(item.get("accelerator") or "").upper()
                        proxy = item.get("runtimeProxyInfo") or {}
                        if acc == "L4" and item.get("endpoint") and proxy.get("url") and proxy.get("token"):
                            await self._read_quota_from_context(page=None)
                            return str(item["endpoint"]), str(proxy["url"]).rstrip("/"), str(proxy["token"])

                # 2. 通道 A：先尝试直连 /tun/m/assign（热池 3 秒秒出）
                last_err = ""
                for attempt in range(1, 3):
                    nbh = hashlib.sha256(f"novelagy-l4-{uuid.uuid4()}".encode()).hexdigest()[:44]
                    assign_url = f"https://colab.research.google.com/tun/m/assign?nbh={nbh}&variant=GPU&accelerator=L4&authuser=0"
                    try:
                        r1 = await ctx.request.get(assign_url, headers=hdrs, timeout=25000)
                    except Exception as exc:
                        last_err = f"Colab assign 预检网络波动: {exc}"
                        await asyncio.sleep(2.0)
                        continue
                    if r1.status in (401, 403) or self._is_login_or_challenge_url(r1.url or ""):
                        raise PermissionError("Google 登录已失效，请在沙盒 VNC 桌面重新登录一次")
                    if r1.status != 200:
                        last_err = f"Colab assign 预检返回 HTTP {r1.status}"
                        await asyncio.sleep(2.0)
                        continue
                    d1 = _strip_xssi(await r1.text())
                    if d1.get("endpoint") and (d1.get("runtimeProxyInfo") or {}).get("url"):
                        proxy = d1["runtimeProxyInfo"]
                        await self._read_quota_from_context(page=None)
                        return str(d1["endpoint"]), str(proxy["url"]).rstrip("/"), str(proxy["token"])

                    xsrf = str(d1.get("token") or "")
                    if not xsrf:
                        last_err = "Colab assign 未返回 XSRF Token"
                        break

                    try:
                        r2 = await ctx.request.post(
                            assign_url,
                            headers={
                                **hdrs,
                                "X-Goog-Colab-Token": xsrf,
                                "Origin": "https://colab.research.google.com",
                                "Referer": "https://colab.research.google.com/",
                            },
                            timeout=50000,
                        )
                    except Exception as exc:
                        last_err = f"Colab assign POST 网络波动: {exc}"
                        await asyncio.sleep(2.0)
                        continue
                    if r2.status == 200:
                        d2 = _strip_xssi(await r2.text())
                        ep = str(d2.get("endpoint") or "")
                        proxy = d2.get("runtimeProxyInfo") or {}
                        purl = str(proxy.get("url") or "").rstrip("/")
                        ptok = str(proxy.get("token") or "")
                        if ep and purl and ptok:
                            await self._read_quota_from_context(page=None)
                            return ep, purl, ptok
                    last_err = f"直连分配 L4 遇到 HTTP {r2.status}"
                    if r2.status in (502, 503, 504):
                        # 命中 Google 30s 网关超时，立刻切通道 B（网页端流式分配，不受 30s 503 限制）
                        break
                    await asyncio.sleep(2.0)

                # 3. 通道 B：通过 Colab 网页前端选择 L4 并连接，轮询 /tun/m/assignments 接管新分配的 L4
                self._set_power("starting", "[1/4] L4 直连排队超时，自动切换 Colab 网页通道申请 L4...")
                nb_url = str(self._config.get("notebook_url") or "https://colab.research.google.com/")
                page = self._pw_page
                await page.goto(nb_url, wait_until="commit", timeout=45000)
                for _ in range(25):
                    await asyncio.sleep(2.0)
                    if self._is_login_or_challenge_url(page.url):
                        raise PermissionError("Google 登录已失效或触发验证，请在沙盒 VNC 桌面手动登录后重试")
                    try:
                        if await page.locator(".cell, colab-cell").count() > 0:
                            break
                    except Exception:
                        pass
                await asyncio.sleep(2.5)

                # 通过顶部菜单确认切换为 L4 GPU（保存按钮已实测为 md-dialog 内 :text-is('保存')）
                try:
                    await page.locator("#runtime-menu-button").click(timeout=5000)
                    await asyncio.sleep(0.8)
                    await page.locator(
                        ".goog-menuitem:has-text('更改运行时类型'), .goog-menuitem:has-text('Change runtime type')"
                    ).first.click(timeout=5000)
                    await asyncio.sleep(1.5)
                    await page.locator(
                        "md-dialog label:has-text('L4'), mwc-dialog label:has-text('L4'), "
                        "colab-runtime-settings-dialog label:has-text('L4'), md-radio[value*='L4'], input[value*='L4']"
                    ).first.click(timeout=5000)
                    await asyncio.sleep(0.8)
                    await page.locator(
                        "md-dialog :text-is('保存'), md-dialog :text-is('Save'), "
                        "mwc-dialog :text-is('保存'), mwc-dialog :text-is('Save')"
                    ).first.click(timeout=5000)
                    await asyncio.sleep(1.5)
                except Exception:
                    pass

                await page.locator("colab-connect-button").first.click(timeout=8000)
                self._set_power("starting", "[1/4] 已通过 Colab 网页发起 L4 排队分配，等待 Google 机房出卡...")

                for sec in range(1, 81):
                    await asyncio.sleep(3.0)
                    try:
                        rl = await ctx.request.get(
                            "https://colab.research.google.com/tun/m/assignments?authuser=0",
                            headers=hdrs,
                            timeout=15000,
                        )
                        if rl.status == 200:
                            adata = _strip_xssi(await rl.text())
                            for item in adata.get("assignments") or []:
                                acc = str(item.get("accelerator") or "").upper()
                                proxy = item.get("runtimeProxyInfo") or {}
                                if acc in ("L4", "A100", "G4", "H100") and item.get("endpoint") and proxy.get("url") and proxy.get("token"):
                                    await self._read_quota_from_context(page=None)
                                    return str(item["endpoint"]), str(proxy["url"]).rstrip("/"), str(proxy["token"])
                    except Exception:
                        pass

                    # 每 15 秒检查页面是否有 Google 弹窗提示（如 L4 缺货、验证码或连接失败）
                    if sec % 5 == 0:
                        try:
                            dlg_text = await page.evaluate(
                                """() => {
                                    const d = document.querySelector('md-dialog[open], mwc-dialog[open], [role="dialog"]');
                                    return d ? (d.innerText || '').trim().slice(0, 160) : '';
                                }"""
                            )
                            if dlg_text and ("无法连接" in dlg_text or "Cannot connect" in dlg_text or "不可用" in dlg_text or "unavailable" in dlg_text.lower() or "使用量限制" in dlg_text):
                                raise RuntimeError(f"Google Colab 提示：{dlg_text}")
                        except RuntimeError:
                            raise
                        except Exception:
                            pass
                        self._set_power("starting", f"[1/4] Google 正在分配 L4 运行时（已等待 {sec * 3}s）...")

                raise RuntimeError("等待 Google 分配 L4 GPU 超时（240s），当前时段 L4 资源池繁忙，请稍后再试")
            finally:
                # 拿到 runtimeProxyInfo 后立即关闭无头浏览器，释放沙盒内存
                await self._close_browser()

    async def _unassign_all_runtimes(self) -> int:
        """强制销毁当前账号所有活跃 Colab 运行时（即使 Drama 3 未就绪也能 1 秒停费）。"""
        hdrs = {"X-Colab-Tunnel": "Google", "Accept": "application/json"}
        unassigned = 0
        async with self._op_lock:
            try:
                await self._ensure_browser_page()
                ctx = self._pw_context
                r_list = await ctx.request.get(
                    "https://colab.research.google.com/tun/m/assignments?authuser=0",
                    headers=hdrs,
                    timeout=20000,
                )
                endpoints: list[str] = []
                if r_list.status == 200:
                    adata = _strip_xssi(await r_list.text())
                    for item in adata.get("assignments") or []:
                        ep = str(item.get("endpoint") or "")
                        if ep:
                            endpoints.append(ep)
                if self._active_endpoint and self._active_endpoint not in endpoints:
                    endpoints.append(self._active_endpoint)

                for ep in endpoints:
                    try:
                        u1 = await ctx.request.get(
                            f"https://colab.research.google.com/tun/m/unassign/{ep}?authuser=0",
                            headers=hdrs,
                            timeout=15000,
                        )
                        if u1.status == 200:
                            utok = str(_strip_xssi(await u1.text()).get("token") or "")
                            if utok:
                                u2 = await ctx.request.post(
                                    f"https://colab.research.google.com/tun/m/unassign/{ep}?authuser=0",
                                    headers={
                                        **hdrs,
                                        "X-Goog-Colab-Token": utok,
                                        "Origin": "https://colab.research.google.com",
                                        "Referer": "https://colab.research.google.com/",
                                    },
                                    timeout=15000,
                                )
                                if u2.status in (200, 204):
                                    unassigned += 1
                    except Exception:
                        pass
                await self._read_quota_from_context(page=None)
            finally:
                await self._close_browser()
        self._active_endpoint = ""
        self._proxy_url = ""
        self._proxy_token = ""
        return unassigned

    async def _upload_drama3_assets(self, client: httpx.AsyncClient, purl: str, phdrs: dict[str, str], assets_dir: Path) -> None:
        """通过 Jupyter Contents API 将私有配置、SSH 隧道密钥与自定义音色上传至 Colab /content/ 目录。"""
        # 探测 Jupyter Contents API 根目录是否为 "/"（若是则目标前缀为 "content/"）
        prefix = ""
        try:
            r_root = await client.get(f"{purl}/api/contents", headers=phdrs)
            if r_root.status_code == 200:
                names = {item.get("name") for item in (r_root.json().get("content") or []) if isinstance(item, dict)}
                if "content" in names:
                    prefix = "content/"
        except Exception:
            pass

        # 创建 /content/drama3_voices 目录
        await client.put(f"{purl}/api/contents/{prefix}drama3_voices", headers=phdrs, json={"type": "directory"})

        # 上传除 .ipynb / drama3_config.json 外的所有资产（SSH 私钥、mucheng.wav 等）
        for fp in sorted(assets_dir.iterdir()):
            if not fp.is_file():
                continue
            if fp.suffix.lower() == ".ipynb" or fp.name == "drama3_config.json":
                continue
            b64 = base64.b64encode(fp.read_bytes()).decode("ascii")
            resp = await client.put(
                f"{purl}/api/contents/{prefix}drama3_voices/{fp.name}",
                headers=phdrs,
                json={"type": "file", "format": "base64", "content": b64},
            )
            if resp.status_code not in (200, 201):
                raise RuntimeError(f"上传资产 {fp.name} 失败 (HTTP {resp.status_code})")

        # 生成并上传 /content/drama3_runtime_cfg.json（免 Drive 弹窗模式，本地盘运行）
        cfg = json.loads((assets_dir / "drama3_config.json").read_text(encoding="utf-8"))
        runtime_cfg = dict(cfg)
        runtime_cfg["voice_dir"] = "/content/drama3_voices"
        runtime_cfg["no_drive_mode"] = True
        runtime_cfg["vps_ssh_key_or_pass"] = "/content/drama3_voices/id_ed25519"
        if str(runtime_cfg.get("tunnel_mode") or "auto") in ("auto", "vps_ssh"):
            runtime_cfg["tunnel_mode"] = "vps_ssh"
            runtime_cfg["resolved_tunnel"] = "vps_ssh"
        else:
            runtime_cfg["resolved_tunnel"] = runtime_cfg.get("tunnel_mode")
        cfg_b64 = base64.b64encode(json.dumps(runtime_cfg, ensure_ascii=False, indent=2).encode("utf-8")).decode("ascii")
        r_cfg = await client.put(
            f"{purl}/api/contents/{prefix}drama3_runtime_cfg.json",
            headers=phdrs,
            json={"type": "file", "format": "base64", "content": cfg_b64},
        )
        if r_cfg.status_code not in (200, 201):
            raise RuntimeError(f"上传 drama3_runtime_cfg.json 失败 (HTTP {r_cfg.status_code})")

    async def _run_jupyter_cell(
        self,
        purl: str,
        ptok: str,
        kernel_id: str,
        code: str,
        stage_label: str,
        timeout_sec: float = 480.0,
    ) -> str:
        """通过标准 Jupyter WebSocket 执行一个单元格代码并实时更新开机进度文案。"""
        import websockets

        ws_base = purl.replace("https://", "wss://").replace("http://", "ws://")
        session_id = uuid.uuid4().hex
        ws_url = f"{ws_base}/api/kernels/{kernel_id}/channels?session_id={session_id}"
        msg_id = uuid.uuid4().hex
        exec_msg = {
            "header": {
                "msg_id": msg_id,
                "username": "novelagy",
                "session": session_id,
                "msg_type": "execute_request",
                "version": "5.3",
            },
            "parent_header": {},
            "metadata": {},
            "content": {
                "code": code,
                "silent": False,
                "store_history": False,
                "user_expressions": {},
                "allow_stdin": False,
                "stop_on_error": True,
            },
            "channel": "shell",
        }
        headers = {
            "X-Colab-Runtime-Proxy-Token": ptok,
            "X-Colab-Client-Agent": "vscode",
        }
        output_tail: list[str] = []
        deadline = time.time() + timeout_sec

        async with websockets.connect(
            ws_url,
            additional_headers=headers,
            origin="https://colab.research.google.com",
            open_timeout=35,
            close_timeout=10,
            max_size=8 * 1024 * 1024,
            ping_interval=25,
        ) as ws:
            await ws.send(json.dumps(exec_msg))
            while True:
                if self.power.state == "stopping":
                    raise asyncio.CancelledError("用户取消开机")
                rem = deadline - time.time()
                if rem <= 0:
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
                parent = msg.get("parent_header") or {}
                if parent.get("msg_id") != msg_id:
                    continue
                mtype = msg.get("msg_type")
                content = msg.get("content") or {}
                if mtype == "stream":
                    text = str(content.get("text") or "")
                    for line in text.splitlines():
                        clean = line.strip()
                        if clean:
                            output_tail.append(clean)
                            if len(output_tail) > 40:
                                output_tail.pop(0)
                            # 过滤刷屏百分比进度条，仅把关键步骤推到手机状态栏
                            if not clean.startswith(("\r", "%")) and len(clean) >= 4:
                                self._set_power("starting", f"{stage_label} | {clean[:72]}")
                elif mtype == "error":
                    ename = content.get("ename") or "Error"
                    evalue = content.get("evalue") or ""
                    raise RuntimeError(f"{stage_label} 报错: {ename}: {evalue}")
                elif mtype == "status" and content.get("execution_state") == "idle":
                    break
        return "\n".join(output_tail[-12:])

    async def _keepalive_loop(self, purl: str, ptok: str, kernel_id: str) -> None:
        """每 45 秒发一次 /api/status，且每 3 分钟在 Kernel 执行极轻量心跳防止 Colab 20 分钟空闲回收。"""
        phdrs = {"X-Colab-Runtime-Proxy-Token": ptok, "X-Colab-Client-Agent": "vscode"}
        ticks = 0
        while self._proxy_url == purl and self.power.state not in ("stopping", "idle"):
            await asyncio.sleep(45.0)
            ticks += 1
            try:
                async with httpx.AsyncClient(timeout=12.0) as client:
                    await client.get(f"{purl}/api/status", headers=phdrs)
            except Exception:
                pass
            if kernel_id and ticks % 4 == 0:
                try:
                    await self._run_jupyter_cell(
                        purl, ptok, kernel_id, "_novelagy_ka = 1", "保活心跳", timeout_sec=20.0
                    )
                except Exception:
                    pass

    async def _run_direct_l4_start_flow(self, assets_dir: Path) -> None:
        """Colab 官方 L4 直连 + Jupyter Kernel 全自动开机（零弹窗、100% L4 显卡）。"""
        try:
            self._set_power("starting", "[1/4] 正在通过家宽沙盒申请 Colab L4 (24GB) GPU...")
            ep, purl, ptok = await self._assign_l4_runtime()
            self._active_endpoint = ep
            self._proxy_url = purl
            self._proxy_token = ptok

            # 若复用了已有 L4 且 Drama 3 本就在线，直接秒通
            health = await self.probe_tts_health(timeout=4.0)
            if health is not None:
                gpu = health.get("gpu_name") or "NVIDIA L4"
                self._set_power("running", f"开机成功！{gpu} 已就绪，加载 {len(health.get('voices') or [])} 个音色")
                self._start_keepalive(purl, ptok, self._active_kernel_id)
                return

            phdrs = {"X-Colab-Runtime-Proxy-Token": ptok, "X-Colab-Client-Agent": "vscode"}
            async with httpx.AsyncClient(timeout=60.0) as client:
                self._set_power("starting", "[1/4] L4 已就绪，正在同步私有配置、SSH 密钥与音色...")
                await self._upload_drama3_assets(client, purl, phdrs, assets_dir)

                rk = await client.post(f"{purl}/api/kernels", headers=phdrs, json={"name": "python3"})
                if rk.status_code not in (200, 201):
                    raise RuntimeError(f"创建 Colab Python Kernel 失败 (HTTP {rk.status_code})")
                kernel_id = str(rk.json()["id"])
                self._active_kernel_id = kernel_id

            # 等待 Kernel 就绪
            await asyncio.sleep(1.5)

            # 读取本地权威笔记本，提取 Cell 2 / Cell 3 / Cell 4 源码（跳过需要弹窗挂载 Drive 的 Cell 1）
            nb = json.loads((assets_dir / "Drama3_TTS_Distributable_Colab.ipynb").read_text(encoding="utf-8"))
            code_cells = [
                "".join(c.get("source") or [])
                for c in (nb.get("cells") or [])
                if c.get("cell_type") == "code"
            ]
            if len(code_cells) < 4:
                raise RuntimeError("Drama3 笔记本代码单元数量不足")

            prep_code = (
                "import os, shutil, subprocess\n"
                "for cand in ('/drama3_voices', os.path.join(os.getcwd(), 'drama3_voices')):\n"
                "    if cand != '/content/drama3_voices' and os.path.isdir(cand) and not os.path.exists('/content/drama3_voices/id_ed25519'):\n"
                "        shutil.copytree(cand, '/content/drama3_voices', dirs_exist_ok=True)\n"
                "for cand in ('/drama3_runtime_cfg.json', os.path.join(os.getcwd(), 'drama3_runtime_cfg.json')):\n"
                "    if cand != '/content/drama3_runtime_cfg.json' and os.path.isfile(cand) and not os.path.isfile('/content/drama3_runtime_cfg.json'):\n"
                "        shutil.copy2(cand, '/content/drama3_runtime_cfg.json')\n"
                "os.chmod('/content/drama3_voices/id_ed25519', 0o600)\n"
                "print('GPU:', subprocess.check_output(['nvidia-smi','--query-gpu=name,memory.total','--format=csv,noheader'], text=True).strip())\n"
            )
            await self._run_jupyter_cell(purl, ptok, kernel_id, prep_code, "[1/4] 校验 L4 硬件", timeout_sec=60.0)

            cell2_code = code_cells[1]
            cell3_code = code_cells[2]
            # 将 Cell 4 改为非阻塞后台模式（由沙盒保活协程保持连接，且 /v1/admin/shutdown + /tun/m/unassign 双保险关机）
            cell4_code = code_cells[3].replace(
                "FOREGROUND_LOG_STREAM = True",
                "FOREGROUND_LOG_STREAM = False",
            )

            await self._run_jupyter_cell(purl, ptok, kernel_id, cell2_code, "[2/4] 安装引擎与拉取权重", timeout_sec=600.0)
            await self._run_jupyter_cell(purl, ptok, kernel_id, cell3_code, "[3/4] 生成 Drama 3 服务端", timeout_sec=60.0)
            await self._run_jupyter_cell(purl, ptok, kernel_id, cell4_code, "[4/4] 启动 Drama 3 与隧道预热", timeout_sec=420.0)

            # 校验内网直连 /v1/health 变绿
            for _ in range(18):
                if self.power.state == "stopping":
                    return
                health = await self.probe_tts_health(timeout=4.0)
                if health is not None:
                    gpu = health.get("gpu_name") or "NVIDIA L4"
                    voices_cnt = len(health.get("voices") or [])
                    self._set_power("running", f"开机成功！{gpu} 已就绪，加载 {voices_cnt} 个音色")
                    self._start_keepalive(purl, ptok, kernel_id)
                    return
                await asyncio.sleep(3.0)

            self._set_power("error", "Colab 笔记本执行完毕，但 Drama 3 健康检查未就绪，请检查隧道配置")
        except PermissionError as pe:
            self._set_power("needs_login", str(pe))
        except asyncio.CancelledError:
            return
        except Exception as exc:
            first_line = (str(exc) or "").splitlines()[0][:180]
            self._set_power("error", f"自动开机异常：{first_line}")

    def _start_keepalive(self, purl: str, ptok: str, kernel_id: str = "") -> None:
        if self._keepalive_task and not self._keepalive_task.done():
            self._keepalive_task.cancel()
        self._keepalive_task = asyncio.create_task(self._keepalive_loop(purl, ptok, kernel_id))

    async def _run_start_flow(self) -> None:
        assets_dir = self._assets_dir()
        if (assets_dir / "Drama3_TTS_Distributable_Colab.ipynb").is_file() and (assets_dir / "drama3_config.json").is_file():
            await self._run_direct_l4_start_flow(assets_dir)
            return

        async with self._op_lock:
            try:
                page = await self._ensure_browser_page()
                nb_url = str(self._config.get("notebook_url") or "")
                if not nb_url:
                    self._set_power("error", "未配置 Colab 笔记本链接")
                    return

                self._set_power("starting", "正在家宽沙盒中加载 Drama 3 Colab 笔记本...")
                await page.goto(nb_url, wait_until="commit", timeout=45000)
                for _ in range(25):
                    await asyncio.sleep(2.0)
                    if self._is_login_or_challenge_url(page.url):
                        self._set_power("needs_login", "Google 登录已失效或触发验证，请在沙盒 VNC 桌面手动登录后重试")
                        await self._close_browser()
                        return
                    try:
                        if await page.locator(".cell, colab-cell").count() > 0:
                            break
                    except Exception:
                        pass
                await asyncio.sleep(3.0)

                if self._is_login_or_challenge_url(page.url):
                    self._set_power("needs_login", "Google 登录已失效或触发验证，请在沙盒 VNC 桌面手动登录后重试")
                    await self._close_browser()
                    return

                sign_in_btn = page.locator("a:has-text('Sign in'), button:has-text('Sign in'), a:has-text('登录')")
                if await sign_in_btn.count() > 0 and await sign_in_btn.first.is_visible():
                    self._set_power("needs_login", "Colab 处于未登录状态，请先在沙盒 VNC 桌面登录 Google 账号")
                    await self._close_browser()
                    return

                await self._read_quota_from_context(page=page)

                self._set_power("starting", "已进入笔记本，正在触发全部运行（Ctrl+F9）...")
                try:
                    await page.mouse.click(500, 300)
                except Exception:
                    pass
                await page.keyboard.press("Control+F9")
                await asyncio.sleep(2.0)

                for _ in range(3):
                    for label in ("Run anyway", "仍然运行", "OK", "确定"):
                        btn = page.locator(f"button:has-text('{label}'), mwc-button:has-text('{label}')")
                        if await btn.count() > 0:
                            try:
                                if await btn.first.is_visible():
                                    await btn.first.click(timeout=2000)
                                    await asyncio.sleep(1.5)
                            except Exception:
                                pass

                deadline = time.time() + 360.0
                while time.time() < deadline:
                    if self.power.state == "stopping":
                        return
                    health = await self.probe_tts_health(timeout=4.0)
                    if health is not None:
                        gpu = health.get("gpu_name") or "GPU"
                        voices_cnt = len(health.get("voices") or [])
                        self._set_power("running", f"开机成功！{gpu} 已就绪，加载 {voices_cnt} 个音色")
                        if not bool(self._config.get("keep_browser_alive", True)):
                            await self._close_browser()
                        return
                    if self._is_login_or_challenge_url(page.url):
                        self._set_power("needs_login", "Colab 运行过程中需要 Google 人工授权/验证，请在沙盒 VNC 确认")
                        return
                    elapsed = int(time.time() - (deadline - 360.0))
                    self._set_power("starting", f"L4 显卡正在加载 Drama 3 模型并打通隧道（已等待 {elapsed}s）...")
                    await asyncio.sleep(5.0)

                self._set_power("error", "等待 Drama 3 启动超时（6 分钟），请检查 Colab 额度或 VNC 画面")
            except Exception as exc:
                self._set_power("error", f"自动开机异常：{exc}")

    # MARK: - 一键关机并彻底释放 Colab GPU

    async def shutdown_colab(self) -> dict[str, Any]:
        self._set_power("stopping", "正在彻底销毁 Colab GPU 运行时...")
        if self._keepalive_task and not self._keepalive_task.done():
            self._keepalive_task.cancel()
            self._keepalive_task = None
        if self._start_task and not self._start_task.done():
            self._start_task.cancel()

        api_shutdown_ok = False
        base = self.tts_base_url
        if base:
            headers: dict[str, str] = {}
            if self.tts_api_key:
                headers["Authorization"] = f"Bearer {self.tts_api_key}"
            try:
                async with httpx.AsyncClient(timeout=6.0, follow_redirects=True) as client:
                    resp = await client.post(f"{base}/v1/admin/shutdown", headers=headers)
                    if resp.status_code == 200:
                        api_shutdown_ok = True
            except Exception:
                pass

        # 始终调用 Colab 官方 /tun/m/unassign/{endpoint} 确保 1 秒彻底销毁所有云端 GPU 实例
        unassigned_count = 0
        try:
            unassigned_count = await self._unassign_all_runtimes()
        except Exception:
            pass

        if unassigned_count > 0:
            msg = f"已强制释放 {unassigned_count} 台 Colab GPU 运行时（停止计费）"
        elif api_shutdown_ok:
            msg = "已发送 runtime.unassign() 释放 Colab GPU"
        else:
            msg = "当前无运行中的 Colab GPU 实例"

        self._set_power("idle", msg)
        return {
            "ok": True,
            "api_shutdown_sent": api_shutdown_ok,
            "unassigned_count": unassigned_count,
            "status": await self.get_status(),
        }

    # MARK: - 按需启停沙盒 VNC 桌面（用于首次人工登录 Google）

    def start_login_vnc(self) -> dict[str, Any]:
        self.stop_login_vnc()
        profile_dir = str(self._config.get("profile_dir") or "/workspace/.chrome-data")
        Path(profile_dir).mkdir(parents=True, exist_ok=True)
        env = os.environ.copy()
        env["DISPLAY"] = ":99"
        env["PLAYWRIGHT_BROWSERS_PATH"] = "/workspace/.cache/ms-playwright"

        # 寻找 Playwright 下载的 chromium 可执行文件（兼容 chrome-linux64 与旧版 chrome-linux）
        chrome_bin = ""
        pw_root = Path(env["PLAYWRIGHT_BROWSERS_PATH"])
        if pw_root.is_dir():
            for pattern in ("chromium-*/chrome-linux64/chrome", "chromium-*/chrome-linux/chrome"):
                for cand in sorted(pw_root.glob(pattern), reverse=True):
                    if cand.is_file():
                        chrome_bin = str(cand)
                        break
                if chrome_bin:
                    break

        p_xvfb = subprocess.Popen(
            ["Xvfb", ":99", "-screen", "0", "1280x800x24", "-nolisten", "tcp"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            env=env,
        )
        time.sleep(0.8)
        p_vnc = subprocess.Popen(
            ["x11vnc", "-display", ":99", "-nopw", "-forever", "-shared", "-rfbport", "5900", "-localhost"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            env=env,
        )
        p_novnc = subprocess.Popen(
            ["websockify", "--web=/usr/share/novnc", "127.0.0.1:6080", "127.0.0.1:5900"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            env=env,
        )
        self._vnc_procs = [p_xvfb, p_vnc, p_novnc]

        if chrome_bin:
            nb_url = str(self._config.get("notebook_url") or "https://colab.research.google.com/")
            p_chrome = subprocess.Popen(
                [
                    chrome_bin,
                    "--no-sandbox",
                    "--disable-dev-shm-usage",
                    "--disable-gpu",
                    f"--user-data-dir={profile_dir}",
                    "--window-position=0,0",
                    "--window-size=1280,800",
                    "--no-first-run",
                    "--password-store=basic",
                    "--use-mock-keychain",
                    "--disable-blink-features=AutomationControlled",
                    nb_url,
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                env=env,
            )
            self._vnc_procs.append(p_chrome)
        return {"ok": True, "vnc_port": 6080, "chrome_launched": bool(chrome_bin)}

    def stop_login_vnc(self) -> dict[str, Any]:
        for p in self._vnc_procs:
            try:
                if p.poll() is None:
                    p.terminate()
                    p.wait(timeout=2)
            except Exception:
                try:
                    p.kill()
                except Exception:
                    pass
        self._vnc_procs = []
        return {"ok": True}
