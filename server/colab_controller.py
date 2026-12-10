"""家宽沙盒 Colab 控制器：查询 GPU/显存/真实计算单元额度、自动开机、远程一键关机与按需 VNC 登录。"""

from __future__ import annotations

import asyncio
import base64
import hashlib
import io
import json
import os
import re
import secrets
import shutil
import subprocess
import tarfile
import tempfile
import time
import uuid
import wave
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
        self._backup_task: asyncio.Task[Any] | None = None
        self._one_time_bundles: dict[str, tuple[float, list[bytes]]] = {}
        self._active_endpoint: str = ""
        self._active_kernel_id: str = ""
        self._proxy_url: str = ""
        self._proxy_token: str = ""
        # 保持运行期的持久化 Playwright 句柄，避免 Pro+ 关闭浏览器后断连
        self._pw_manager: Any = None
        self._pw_context: Any = None
        self._pw_page: Any = None
        self._vnc_procs: list[subprocess.Popen[Any]] = []
        self._whisper_model: Any = None
        # 健康探测防抖缓存：防止跨洲单次网络抖动导致前端在线试听卡片闪烁消失
        self._last_health: dict[str, Any] | None = None
        self._last_health_at: float = 0.0
        self._health_fail_streak: int = 0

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
        health = await self.probe_tts_health(timeout=6.0)
        now = time.time()
        if health is not None:
            self._last_health = dict(health)
            self._last_health_at = now
            self._health_fail_streak = 0
        else:
            if self.power.state == "stopping":
                self._last_health = None
                self._health_fail_streak = 3
            else:
                self._health_fail_streak += 1
                # 防抖：连续失败未满 3 次且 45 秒内曾在线时，沿用上次健康快照，避免试听模块偶发消失
                if (
                    self._last_health is not None
                    and self._health_fail_streak < 3
                    and (now - self._last_health_at) < 45.0
                ):
                    cached = dict(self._last_health)
                    cached["uptime_sec"] = float(cached.get("uptime_sec") or 0.0) + max(0.0, now - self._last_health_at)
                    health = cached
                else:
                    self._last_health = None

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
                        if acc in ("L4", "G4", "A100", "H100") and item.get("endpoint") and proxy.get("url") and proxy.get("token"):
                            await self._read_quota_from_context(page=None)
                            return str(item["endpoint"]), str(proxy["url"]).rstrip("/"), str(proxy["token"])

                # 2. 通道 A：按性价比顺位直连申请 L4 -> G4 -> A100（L4 区域满载时自动切备用高显存卡，免傻等 240s）
                last_err = ""
                for idx, target_gpu in enumerate(("L4", "G4", "A100")):
                    if idx == 0:
                        self._set_power("starting", f"[1/4] 正在向 Google 申请 {target_gpu} GPU...")
                    else:
                        prev_gpu = ("L4", "G4", "A100")[idx - 1]
                        self._set_power("starting", f"[1/4] {prev_gpu} 暂不可用（{last_err}），自动切换申请 {target_gpu} GPU...")
                    nbh = hashlib.sha256(f"novelagy-{target_gpu.lower()}-{uuid.uuid4()}".encode()).hexdigest()[:44]
                    assign_url = f"https://colab.research.google.com/tun/m/assign?nbh={nbh}&variant=GPU&accelerator={target_gpu}&authuser=0"
                    try:
                        r1 = await ctx.request.get(assign_url, headers=hdrs, timeout=22000)
                    except Exception as exc:
                        last_err = f"{target_gpu} 预检波动"
                        continue
                    if r1.status in (401, 403) or self._is_login_or_challenge_url(r1.url or ""):
                        raise PermissionError("Google 登录已失效，请在沙盒 VNC 桌面重新登录一次")
                    if r1.status != 200:
                        last_err = f"HTTP {r1.status}"
                        continue
                    d1 = _strip_xssi(await r1.text())
                    if d1.get("endpoint") and (d1.get("runtimeProxyInfo") or {}).get("url"):
                        proxy = d1["runtimeProxyInfo"]
                        await self._read_quota_from_context(page=None)
                        return str(d1["endpoint"]), str(proxy["url"]).rstrip("/"), str(proxy["token"])

                    xsrf = str(d1.get("token") or "")
                    if not xsrf:
                        last_err = "无 XSRF Token"
                        continue

                    try:
                        r2 = await ctx.request.post(
                            assign_url,
                            headers={
                                **hdrs,
                                "X-Goog-Colab-Token": xsrf,
                                "Origin": "https://colab.research.google.com",
                                "Referer": "https://colab.research.google.com/",
                            },
                            timeout=38000,
                        )
                    except Exception as exc:
                        last_err = f"{target_gpu} 分配超时"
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
                    last_err = f"HTTP {r2.status}"
                    await asyncio.sleep(0.8)

                # 3. 通道 B：通过 Colab 网页前端选择 L4 并连接，轮询 /tun/m/assignments 接管新分配的高显存 GPU
                self._set_power("starting", "[1/4] L4/G4/A100 直连均繁忙，自动切换 Colab 网页通道申请 L4...")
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
                                ep = str(item.get("endpoint") or "")
                                if acc in ("L4", "A100", "G4", "H100") and ep and proxy.get("url") and proxy.get("token"):
                                    await self._read_quota_from_context(page=None)
                                    return ep, str(proxy["url"]).rstrip("/"), str(proxy["token"])
                                # 若网页误分配了无法运行 Drama 3 的 T4，立即释放防止僵尸扣费
                                if acc == "T4" and ep:
                                    try:
                                        u1 = await ctx.request.get(
                                            f"https://colab.research.google.com/tun/m/unassign/{ep}?authuser=0",
                                            headers=hdrs,
                                            timeout=12000,
                                        )
                                        if u1.status == 200:
                                            utok = str(_strip_xssi(await u1.text()).get("token") or "")
                                            if utok:
                                                await ctx.request.post(
                                                    f"https://colab.research.google.com/tun/m/unassign/{ep}?authuser=0",
                                                    headers={**hdrs, "X-Goog-Colab-Token": utok},
                                                    timeout=12000,
                                                )
                                    except Exception:
                                        pass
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

    def create_one_time_assets_bundle(self, assets_dir: Path, ttl_sec: float = 600.0) -> tuple[str, int]:
        """将全部音色与协作目录打包为内存 tar.gz 并按 4MB 切片，签发 256-bit 临时下载令牌（彻底规避 Cloudflare 100s 单请求限制）。"""
        now = time.time()
        for k in [k for k, (exp, _) in self._one_time_bundles.items() if exp < now]:
            self._one_time_bundles.pop(k, None)
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w:gz", compresslevel=1) as tf:
            for root, dirs, files in os.walk(assets_dir):
                rel_root = Path(root).relative_to(assets_dir)
                # 排除隐藏目录（如 .refine_cache）与沙盒本地 CPU 模型目录（如 models/Kim_Vocal_2.onnx）
                dirs[:] = [d for d in dirs if not d.startswith(".") and d != "models"]
                if any(part.startswith(".") or part == "models" for part in rel_root.parts):
                    continue
                for fname in sorted(files):
                    fp = Path(root) / fname
                    rel_fp = fp.relative_to(assets_dir)
                    if fp.suffix.lower() == ".onnx":
                        continue
                    if rel_root == Path(".") and (fp.suffix.lower() == ".ipynb" or fname == "drama3_config.json"):
                        continue
                    tf.add(fp, arcname=rel_fp.as_posix())
        raw = buf.getvalue()
        part_sz = 4 * 1024 * 1024
        parts = [raw[i : i + part_sz] for i in range(0, len(raw), part_sz)] or [b""]
        tok = secrets.token_urlsafe(32)
        self._one_time_bundles[tok] = (now + ttl_sec, parts)
        return tok, len(parts)

    def get_one_time_bundle_part(self, token: str, part_idx: int) -> bytes | None:
        now = time.time()
        item = self._one_time_bundles.get(token)
        if not item:
            return None
        exp, parts = item
        if exp < now:
            self._one_time_bundles.pop(token, None)
            return None
        if not isinstance(parts, list) or part_idx < 0 or part_idx >= len(parts):
            return None
        data = parts[part_idx]
        if part_idx == len(parts) - 1:
            self._one_time_bundles.pop(token, None)
        return data

    async def _upload_drama3_assets(self, purl: str, phdrs: dict[str, str], assets_dir: Path) -> tuple[str, int]:
        """通过 Jupyter Contents API 仅上传 1KB 配置与私钥，并签发 4MB 分片直链供 Colab 高速拉取全部 42+ 音色。"""
        upload_timeout = httpx.Timeout(connect=15.0, read=45.0, write=45.0, pool=15.0)
        upload_limits = httpx.Limits(max_keepalive_connections=0, max_connections=4)
        bundle_tok, part_count = await asyncio.to_thread(self.create_one_time_assets_bundle, assets_dir)

        async with httpx.AsyncClient(timeout=upload_timeout, limits=upload_limits) as client:
            prefix = ""
            try:
                r_root = await client.get(f"{purl}/api/contents", headers=phdrs)
                if r_root.status_code == 200:
                    names = {item.get("name") for item in (r_root.json().get("content") or []) if isinstance(item, dict)}
                    if "content" in names:
                        prefix = "content/"
            except Exception:
                pass

            await client.put(f"{purl}/api/contents/{prefix}drama3_voices", headers=phdrs, json={"type": "directory"})

            async def _put_small(rel_path: str, payload_bytes: bytes, label: str) -> None:
                b64 = base64.b64encode(payload_bytes).decode("ascii")
                last_exc: Exception | None = None
                for attempt in range(1, 4):
                    self._set_power("starting", f"[1/4] 正在同步 {label}...")
                    try:
                        resp = await client.put(
                            f"{purl}/api/contents/{prefix}{rel_path}",
                            headers=phdrs,
                            json={"type": "file", "format": "base64", "content": b64},
                        )
                        if resp.status_code in (200, 201):
                            return
                        last_exc = RuntimeError(f"HTTP {resp.status_code}")
                    except Exception as exc:
                        last_exc = exc
                    await asyncio.sleep(1.2 * attempt)
                raise RuntimeError(f"上传 {label} 失败: {last_exc}")

            id_key = assets_dir / "id_ed25519"
            if id_key.is_file():
                await _put_small("drama3_voices/id_ed25519", id_key.read_bytes(), "SSH 隧道密钥")

            cfg = json.loads((assets_dir / "drama3_config.json").read_text(encoding="utf-8"))
            runtime_cfg = dict(cfg)
            runtime_cfg["voice_dir"] = "/content/drama3_voices"
            runtime_cfg["no_drive_mode"] = True
            runtime_cfg["vps_ssh_key_or_pass"] = "/content/drama3_voices/id_ed25519"
            tmode = str(runtime_cfg.get("tunnel_mode") or "auto").strip()
            if tmode == "cf_tunnel" and str(runtime_cfg.get("cf_tunnel_token") or "").strip():
                runtime_cfg["tunnel_mode"] = "cf_tunnel"
                runtime_cfg["resolved_tunnel"] = "cf_tunnel"
            elif tmode in ("auto", "vps_ssh"):
                runtime_cfg["tunnel_mode"] = "vps_ssh"
                runtime_cfg["resolved_tunnel"] = "vps_ssh"
            else:
                runtime_cfg["resolved_tunnel"] = tmode
            cfg_bytes = json.dumps(runtime_cfg, ensure_ascii=False, indent=2).encode("utf-8")
            await _put_small("drama3_runtime_cfg.json", cfg_bytes, "drama3_runtime_cfg.json")
        return bundle_tok, part_count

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

        ws = None
        last_conn_exc: Exception | None = None
        for attempt in range(1, 4):
            try:
                ws = await websockets.connect(
                    ws_url,
                    additional_headers=headers,
                    origin="https://colab.research.google.com",
                    open_timeout=45,
                    close_timeout=10,
                    max_size=8 * 1024 * 1024,
                    ping_interval=25,
                )
                break
            except Exception as exc:
                last_conn_exc = exc
                if attempt < 3:
                    self._set_power("starting", f"{stage_label} | 通道握手波动，正在重试 ({attempt + 1}/3)...")
                    await asyncio.sleep(2.0 * attempt)
        if ws is None:
            raise RuntimeError(f"{stage_label} 通道握手失败（已重试 3 次）: {last_conn_exc}")

        try:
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
        finally:
            try:
                await ws.close()
            except Exception:
                pass
        return "\n".join(output_tail[-12:])

    def _build_keepalive_cell_code(self) -> str:
        """构建在 Colab 同一个单元格内持续循环运行的保活与隧道自愈代码（永不空闲，收到关机信号优雅退出）。"""
        return (
            "import json, os, subprocess, time, urllib.request, uuid\n"
            "PORT = 18080\n"
            "TOKEN_FILE = '/tmp/drama3_keepalive_loop.token'\n"
            "MY_TOKEN = uuid.uuid4().hex\n"
            "with open(TOKEN_FILE, 'w', encoding='utf-8') as _tf:\n"
            "    _tf.write(MY_TOKEN)\n"
            "print(f'🔄 启动常驻单单元格循环保活 (token={MY_TOKEN[:8]})，每 15 秒巡检服务与隧道，每 60 秒输出心跳...', flush=True)\n"
            "_fail_health = 0\n"
            "_last_beat = 0.0\n"
            "while True:\n"
            "    try:\n"
            "        if os.path.isfile('/tmp/drama3_shutdown_requested'):\n"
            "            try:\n"
            "                os.remove('/tmp/drama3_shutdown_requested')\n"
            "            except Exception:\n"
            "                pass\n"
            "            print('🛑 收到关机指令，退出常驻保活循环并释放运行时...', flush=True)\n"
            "            try:\n"
            "                from google.colab import runtime as _rt\n"
            "                _rt.unassign()\n"
            "            except Exception:\n"
            "                pass\n"
            "            break\n"
            "        if os.path.isfile(TOKEN_FILE):\n"
            "            with open(TOKEN_FILE, 'r', encoding='utf-8') as _rf:\n"
            "                if _rf.read().strip() != MY_TOKEN:\n"
            "                    print('ℹ️ 检测到新保活循环接管，当前循环退出。', flush=True)\n"
            "                    break\n"
            "        # 1. 巡检本地 Drama 3 服务\n"
            "        _h_ok = False\n"
            "        _voices_cnt = 0\n"
            "        try:\n"
            "            with urllib.request.urlopen(f'http://127.0.0.1:{PORT}/v1/health', timeout=4) as _r:\n"
            "                if _r.status == 200:\n"
            "                    _hd = json.loads(_r.read().decode('utf-8'))\n"
            "                    _h_ok = True\n"
            "                    _voices_cnt = len(_hd.get('voices') or [])\n"
            "                    _fail_health = 0\n"
            "        except Exception:\n"
            "            _fail_health += 1\n"
            "        if not _h_ok and _fail_health >= 3:\n"
            "            _srv_alive = subprocess.run(['pgrep', '-f', 'drama3_api_server.py'], capture_output=True).returncode == 0\n"
            "            if not _srv_alive and os.path.isfile('/content/drama3_api_server.py'):\n"
            "                print('⚠️ 检测到 drama3_api_server.py 退出，正在单元格内自动拉起...', flush=True)\n"
            "                _lf = open('/content/drama3_server.log', 'a', encoding='utf-8')\n"
            "                subprocess.Popen(\n"
            "                    ['python3', '-u', '/content/drama3_api_server.py', '--config', '/content/drama3_runtime_cfg.json', '--port', str(PORT)],\n"
            "                    stdout=_lf, stderr=subprocess.STDOUT,\n"
            "                )\n"
            "                _fail_health = 0\n"
            "        # 2. 巡检并自愈公网穿透隧道（支持 cf_tunnel 直连与 vps_ssh）\n"
            "        _tunnel_state = 'skip'\n"
            "        try:\n"
            "            with open('/content/drama3_runtime_cfg.json', 'r', encoding='utf-8') as _cf:\n"
            "                _rcfg = json.load(_cf)\n"
            "            _tmode = str(_rcfg.get('resolved_tunnel') or _rcfg.get('tunnel_mode') or '').strip()\n"
            "            if _tmode == 'cf_tunnel':\n"
            "                _cftok = str(_rcfg.get('cf_tunnel_token') or '').strip().split()[-1]\n"
            "                _cf_alive = subprocess.run(['pgrep', '-f', 'cloudflared tunnel'], capture_output=True).returncode == 0\n"
            "                if _cf_alive:\n"
            "                    _tunnel_state = 'cf_ok'\n"
            "                elif _cftok:\n"
            "                    _tl = open('/content/tunnel.log', 'a', encoding='utf-8')\n"
            "                    subprocess.Popen(\n"
            "                        ['cloudflared', 'tunnel', '--no-autoupdate', 'run', '--token', _cftok],\n"
            "                        stdout=_tl, stderr=subprocess.STDOUT,\n"
            "                    )\n"
            "                    _tunnel_state = 'cf_restarted'\n"
            "                    print(f'[{time.strftime(\"%H:%M:%S\")}] 🔁 检测到 cloudflared 断开，已自动重建 CF 隧道', flush=True)\n"
            "            elif _tmode == 'vps_ssh':\n"
            "                _vh = str(_rcfg.get('vps_host') or '').strip()\n"
            "                _vp = int(_rcfg.get('vps_port') or 22)\n"
            "                _vu = str(_rcfg.get('vps_user') or 'root').strip()\n"
            "                _vrp = int(_rcfg.get('vps_remote_port') or PORT)\n"
            "                _vk = str(_rcfg.get('vps_ssh_key_or_pass') or '/content/drama3_voices/id_ed25519').strip()\n"
            "                _fwd_spec = f'127.0.0.1:{_vrp}:127.0.0.1:{PORT}'\n"
            "                _tun_alive = subprocess.run(['pgrep', '-f', f'{_vrp}:127.0.0.1:{PORT}'], capture_output=True).returncode == 0\n"
            "                if _tun_alive:\n"
            "                    _tunnel_state = 'ssh_ok'\n"
            "                elif _vh and os.path.isfile(_vk):\n"
            "                    os.chmod(_vk, 0o600)\n"
            "                    _tl = open('/content/tunnel.log', 'a', encoding='utf-8')\n"
            "                    subprocess.Popen(\n"
            "                        [\n"
            "                            'ssh', '-N', '-o', 'StrictHostKeyChecking=no', '-o', 'UserKnownHostsFile=/dev/null',\n"
            "                            '-o', 'ServerAliveInterval=15', '-o', 'ServerAliveCountMax=3',\n"
            "                            '-o', 'ExitOnForwardFailure=yes', '-o', 'TCPKeepAlive=yes',\n"
            "                            '-i', _vk, '-p', str(_vp), '-R', _fwd_spec, f'{_vu}@{_vh}',\n"
            "                        ],\n"
            "                        stdout=_tl, stderr=subprocess.STDOUT,\n"
            "                    )\n"
            "                    _tunnel_state = 'ssh_restarted'\n"
            "                    print(f'[{time.strftime(\"%H:%M:%S\")}] 🔁 检测到 SSH 隧道断开，已自动重建 {_fwd_spec}', flush=True)\n"
            "        except Exception as _te:\n"
            "            _tunnel_state = f'err:{_te}'\n"
            "        # 3. 每 60 秒打印轻量心跳，保持单元格持续活跃输出\n"
            "        _now = time.time()\n"
            "        if _now - _last_beat >= 60.0:\n"
            "            _last_beat = _now\n"
            "            _vram = ''\n"
            "            try:\n"
            "                _vram = subprocess.check_output(\n"
            "                    ['nvidia-smi', '--query-gpu=memory.used,memory.total', '--format=csv,noheader'],\n"
            "                    text=True, timeout=5,\n"
            "                ).strip()\n"
            "            except Exception:\n"
            "                pass\n"
            "            print(\n"
            "                f'[{time.strftime(\"%H:%M:%S\")}] 💓 cell-loop alive | health={\"ok\" if _h_ok else \"wait\"} | voices={_voices_cnt} | tunnel={_tunnel_state} | VRAM={_vram}',\n"
            "                flush=True,\n"
            "            )\n"
            "    except KeyboardInterrupt:\n"
            "        break\n"
            "    except Exception as _e:\n"
            "        print(f'⚠️ keepalive loop error: {_e}', flush=True)\n"
            "    time.sleep(15.0)\n"
        )

    async def _keepalive_loop(self, purl: str, ptok: str, kernel_id: str) -> None:
        """在 Colab 同一个 Kernel 上持续运行常驻循环单元格保活，并维持代理心跳（不做外部重启拉起）。"""
        import websockets

        phdrs = {"X-Colab-Runtime-Proxy-Token": ptok, "X-Colab-Client-Agent": "vscode"}
        ws_base = purl.replace("https://", "wss://").replace("http://", "ws://")

        async def _check_kernel_state(kid: str) -> str | None:
            try:
                async with httpx.AsyncClient(timeout=12.0) as client:
                    await client.get(f"{purl}/api/status", headers=phdrs)
                    rk = await client.get(f"{purl}/api/kernels/{kid}", headers=phdrs)
                    if rk.status_code == 200:
                        return str(rk.json().get("execution_state") or "idle")
                    if rk.status_code in (401, 403, 404):
                        return "gone"
            except Exception:
                return None
            return None

        while self._proxy_url == purl and self.power.state not in ("stopping", "idle"):
            if not kernel_id:
                try:
                    async with httpx.AsyncClient(timeout=15.0) as client:
                        rks = await client.get(f"{purl}/api/kernels", headers=phdrs)
                        if rks.status_code == 200 and isinstance(rks.json(), list) and rks.json():
                            kernel_id = str(rks.json()[0].get("id") or "")
                        elif rks.status_code == 200:
                            rc = await client.post(f"{purl}/api/kernels", headers=phdrs, json={"name": "python3"})
                            if rc.status_code in (200, 201):
                                kernel_id = str(rc.json().get("id") or "")
                        self._active_kernel_id = kernel_id
                except Exception:
                    await asyncio.sleep(15.0)
                    continue
                if not kernel_id:
                    await asyncio.sleep(15.0)
                    continue

            kstate = await _check_kernel_state(kernel_id)
            if kstate == "gone":
                # 运行时或 Kernel 已不在，直接结束保活协程（不触发自动重开）
                break

            session_id = uuid.uuid4().hex
            ws_url = f"{ws_base}/api/kernels/{kernel_id}/channels?session_id={session_id}"
            ws = None
            try:
                ws = await websockets.connect(
                    ws_url,
                    additional_headers=phdrs,
                    origin="https://colab.research.google.com",
                    open_timeout=35,
                    close_timeout=10,
                    max_size=4 * 1024 * 1024,
                    ping_interval=25,
                )
                # 若 Kernel 尚未在跑常驻循环（非 busy），提交常驻单单元格循环代码
                if kstate != "busy":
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
                            "code": self._build_keepalive_cell_code(),
                            "silent": False,
                            "store_history": False,
                            "user_expressions": {},
                            "allow_stdin": False,
                            "stop_on_error": False,
                        },
                        "channel": "shell",
                    }
                    await ws.send(json.dumps(exec_msg))

                last_status_ping = time.time()
                while self._proxy_url == purl and self.power.state not in ("stopping", "idle"):
                    try:
                        raw = await asyncio.wait_for(ws.recv(), timeout=35.0)
                        if isinstance(raw, str):
                            try:
                                msg = json.loads(raw)
                                if msg.get("msg_type") == "status" and (msg.get("content") or {}).get("execution_state") == "idle":
                                    # 循环意外结束，跳出内层重检
                                    break
                            except Exception:
                                pass
                    except asyncio.TimeoutError:
                        pass
                    if time.time() - last_status_ping >= 45.0:
                        last_status_ping = time.time()
                        st_now = await _check_kernel_state(kernel_id)
                        if st_now == "gone":
                            return
            except asyncio.CancelledError:
                raise
            except Exception:
                pass
            finally:
                if ws is not None:
                    try:
                        await ws.close()
                    except Exception:
                        pass
            await asyncio.sleep(10.0)

    async def ensure_keepalive_cell_attached(self) -> dict[str, Any]:
        """若当前已有在线 Colab 实例，直接附着并运行单单元格循环保活（无需关机重启）。"""
        health = await self.probe_tts_health(timeout=4.0)
        if health is None:
            return {"ok": False, "reason": "colab_offline"}
        proxy = await self._find_active_proxy()
        if proxy is None:
            return {"ok": False, "reason": "no_active_proxy"}
        purl, ptok = proxy
        phdrs = {"X-Colab-Runtime-Proxy-Token": ptok, "X-Colab-Client-Agent": "vscode"}
        kernel_id = self._active_kernel_id
        try:
            async with httpx.AsyncClient(timeout=15.0) as client:
                rks = await client.get(f"{purl}/api/kernels", headers=phdrs)
                if rks.status_code == 200 and isinstance(rks.json(), list):
                    kernels = rks.json()
                    if kernel_id and not any(str(k.get("id")) == kernel_id for k in kernels):
                        kernel_id = ""
                    if not kernel_id and kernels:
                        kernel_id = str(kernels[0].get("id") or "")
                    if not kernel_id:
                        rc = await client.post(f"{purl}/api/kernels", headers=phdrs, json={"name": "python3"})
                        if rc.status_code in (200, 201):
                            kernel_id = str(rc.json().get("id") or "")
        except Exception as exc:
            return {"ok": False, "reason": f"kernel_lookup_failed: {exc}"}

        self._active_kernel_id = kernel_id
        gpu = health.get("gpu_name") or "NVIDIA L4"
        voices_cnt = len(health.get("voices") or [])
        self._set_power("running", f"Drama 3 已在线（{gpu}，{voices_cnt} 个音色，单单元格循环保活运行中）")
        self._start_keepalive(purl, ptok, kernel_id)
        return {"ok": True, "kernel_id": kernel_id, "proxy_url": purl, "voices_count": voices_cnt}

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
            self._set_power("starting", "[1/4] L4 已就绪，正在同步配置并准备分片音色包...")
            bundle_tok, part_count = await asyncio.wait_for(self._upload_drama3_assets(purl, phdrs, assets_dir), timeout=90.0)

            async with httpx.AsyncClient(
                timeout=httpx.Timeout(connect=15.0, read=35.0, write=35.0, pool=15.0),
                limits=httpx.Limits(max_keepalive_connections=0, max_connections=4),
            ) as client:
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

            bundle_domain = (os.environ.get("NOVELAGY_PANEL_BUNDLE_URL") or "https://claude.lunemys5.org/tts-panel").rstrip("/")
            bundle_bases = [f"{bundle_domain}/internal-bundle/{bundle_tok}"]
            if "118.89.172.171" not in bundle_domain:
                bundle_bases.append(f"https://118.89.172.171/tts-panel/internal-bundle/{bundle_tok}")
            prep_code = (
                "import os, shutil, subprocess, tarfile, time, urllib.request\n"
                "os.makedirs('/content/drama3_voices', exist_ok=True)\n"
                "for sub in ('drama3_fast', 'private_voices', 'pending_voices', 'public_hub'):\n"
                "    os.makedirs(os.path.join('/content/drama3_voices', sub), exist_ok=True)\n"
                "for cand in ('/drama3_voices', os.path.join(os.getcwd(), 'drama3_voices')):\n"
                "    if cand != '/content/drama3_voices' and os.path.isdir(cand) and not os.path.exists('/content/drama3_voices/id_ed25519'):\n"
                "        shutil.copytree(cand, '/content/drama3_voices', dirs_exist_ok=True)\n"
                "for cand in ('/drama3_runtime_cfg.json', os.path.join(os.getcwd(), 'drama3_runtime_cfg.json')):\n"
                "    if cand != '/content/drama3_runtime_cfg.json' and os.path.isfile(cand) and not os.path.isfile('/content/drama3_runtime_cfg.json'):\n"
                "        shutil.copy2(cand, '/content/drama3_runtime_cfg.json')\n"
                "if not shutil.which('cloudflared'):\n"
                "    print('正在安装 cloudflared（供 CF 直连加速）...', flush=True)\n"
                "    urllib.request.urlretrieve('https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64', '/usr/local/bin/cloudflared')\n"
                "    os.chmod('/usr/local/bin/cloudflared', 0o755)\n"
                "bundle_path = '/tmp/drama3_assets_bundle.tar.gz'\n"
                f"bundle_bases = {bundle_bases!r}\n"
                f"n_parts = {part_count}\n"
                "with open(bundle_path, 'wb') as out_f:\n"
                "    for i in range(n_parts):\n"
                "        last_err = None\n"
                "        for att in range(4):\n"
                "            base_u = bundle_bases[att % len(bundle_bases)]\n"
                "            u = f'{base_u}/{i}'\n"
                "            try:\n"
                "                req = urllib.request.Request(u, headers={'User-Agent': 'Mozilla/5.0 (X11; Linux x86_64) Drama3Bootstrap/1.0'})\n"
                "                with urllib.request.urlopen(req, timeout=60) as resp:\n"
                "                    chunk = resp.read()\n"
                "                out_f.write(chunk)\n"
                "                print(f'同步音色分片 {i+1}/{n_parts} ({len(chunk)//1024} KB)', flush=True)\n"
                "                last_err = None\n"
                "                break\n"
                "            except Exception as exc:\n"
                "                last_err = exc\n"
                "                time.sleep(2)\n"
                "        if last_err is not None:\n"
                "            raise last_err\n"
                "with tarfile.open(bundle_path, 'r:gz') as tf:\n"
                "    tf.extractall('/content/drama3_voices')\n"
                "os.remove(bundle_path)\n"
                "if os.path.isfile('/content/drama3_voices/id_ed25519'):\n"
                "    os.chmod('/content/drama3_voices/id_ed25519', 0o600)\n"
                "print('VOICE_SYNC_OK', len(os.listdir('/content/drama3_voices/drama3_fast')), 'fast files', flush=True)\n"
                "print('GPU:', subprocess.check_output(['nvidia-smi','--query-gpu=name,memory.total','--format=csv,noheader'], text=True).strip(), flush=True)\n"
            )
            await self._run_jupyter_cell(purl, ptok, kernel_id, prep_code, "[1/4] 拉取 42 音色包并校验 GPU", timeout_sec=360.0)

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
            first_line = (str(exc) or repr(exc)).splitlines()[0][:180]
            # 若本次开机中途异常且已分配了新 GPU，自动释放防止空转扣费
            if self._active_endpoint:
                try:
                    await self._unassign_all_runtimes()
                except Exception:
                    pass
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

    # MARK: - 音色工坊：上传任意音频（MP3/WAV/M4A）自动裁剪提纯、离线 ASR 转写、永久保存与在线热重载

    _VOICE_ID_RE = re.compile(r"^[A-Za-z0-9_-]{2,40}$")

    def _validate_voice_id(self, voice_id: str) -> str:
        vid = (voice_id or "").strip()
        if not self._VOICE_ID_RE.match(vid):
            raise ValueError("音色 ID 仅支持 2~40 位英文字母、数字、下划线或短横线（例如 fangyuan）")
        return vid

    @staticmethod
    def _probe_wav_duration_sec(path: Path) -> float:
        try:
            if path.suffix.lower() == ".wav":
                with wave.open(str(path), "rb") as wf:
                    fr = wf.getframerate() or 44100
                    return round(wf.getnframes() / float(fr), 2)
        except Exception:
            pass
        if shutil.which("ffprobe"):
            try:
                out = subprocess.check_output(
                    [
                        "ffprobe",
                        "-v",
                        "error",
                        "-show_entries",
                        "format=duration",
                        "-of",
                        "default=noprint_wrappers=1:nokey=1",
                        str(path),
                    ],
                    text=True,
                    timeout=10,
                ).strip()
                if out:
                    return round(float(out), 2)
            except Exception:
                pass
        return 0.0

    def _voice_scan_dirs(self) -> list[tuple[Path, str]]:
        """返回沙盒所有音色目录及来源标签（优先级：自建根目录 > 公共库 > 内置快库 > 私有库）。"""
        assets_dir = self._assets_dir()
        return [
            (assets_dir, "custom"),
            (assets_dir / "public_hub", "public"),
            (assets_dir / "drama3_fast", "builtin"),
            (assets_dir / "private_voices", "private"),
        ]

    @staticmethod
    def _read_json_safe(path: Path) -> dict[str, Any]:
        if not path.is_file():
            return {}
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
            return data if isinstance(data, dict) else {}
        except Exception:
            return {}

    def list_custom_voices(self) -> list[dict[str, Any]]:
        """全量列出沙盒 .drama3_assets（根目录 + public_hub + drama3_fast + private_voices）中保存的全部音色。"""
        assets_dir = self._assets_dir()
        if not assets_dir.is_dir():
            return []

        pub_meta_raw = self._read_json_safe(assets_dir / "voices_meta.json")
        pub_meta = pub_meta_raw.get("voices") if isinstance(pub_meta_raw.get("voices"), dict) else pub_meta_raw
        priv_meta = self._read_json_safe(assets_dir / "private_voices" / "private_meta.json")

        voices: list[dict[str, Any]] = []
        seen: set[str] = set()
        for folder, source in self._voice_scan_dirs():
            if not folder.is_dir():
                continue
            for ext in ("*.wav", "*.mp3"):
                for fp in sorted(folder.glob(ext)):
                    stem = fp.stem
                    if stem in seen:
                        continue
                    seen.add(stem)
                    tp = folder / f"{stem}_transcript.txt"
                    if not tp.is_file():
                        tp = folder / f"{stem}.txt"
                    transcript = ""
                    if tp.is_file():
                        try:
                            transcript = tp.read_text(encoding="utf-8", errors="replace").strip()
                        except Exception:
                            pass

                    display_name = stem
                    meta_entry: Any = None
                    if source == "private" and isinstance(priv_meta, dict):
                        meta_entry = priv_meta.get(stem)
                    if meta_entry is None and isinstance(pub_meta, dict):
                        meta_entry = pub_meta.get(stem) or pub_meta.get(stem.split("_")[0])
                    if isinstance(meta_entry, dict):
                        display_name = str(
                            meta_entry.get("display_name")
                            or meta_entry.get("title")
                            or meta_entry.get("name")
                            or stem
                        ).strip() or stem
                    elif isinstance(meta_entry, str) and meta_entry.strip():
                        display_name = meta_entry.strip()

                    st = fp.stat()
                    voices.append(
                        {
                            "voice_id": stem,
                            "display_name": display_name,
                            "source": source,
                            "filename": fp.name,
                            "transcript": transcript,
                            "duration_sec": self._probe_wav_duration_sec(fp),
                            "size_bytes": st.st_size,
                            "updated_at": st.st_mtime,
                        }
                    )
        voices.sort(key=lambda x: (-float(x["updated_at"]), x["voice_id"]))
        return voices

    def get_custom_voice_audio_path(self, voice_id: str) -> Path | None:
        vid = self._validate_voice_id(voice_id)
        for folder, _source in self._voice_scan_dirs():
            if not folder.is_dir():
                continue
            for ext in (".wav", ".mp3"):
                cand = folder / f"{vid}{ext}"
                if cand.is_file():
                    return cand
        return None

    def _vocal_model_path(self) -> Path:
        return self._assets_dir() / "models" / "Kim_Vocal_2.onnx"

    def _prepare_reference_wav_ex(
        self,
        raw_bytes: bytes,
        filename: str,
        out_wav: Path,
        start_sec: float | None = None,
        end_sec: float | None = None,
        remove_bgm: bool = True,
    ) -> tuple[float, bool]:
        """裁剪音频、可选执行 UVR5 MDX-Net (ONNX) 去除背景音提取纯干声，并规范化为 44.1kHz 单声道 WAV。

        返回 (duration_sec, vocal_separated)。
        """
        if not raw_bytes or len(raw_bytes) < 256:
            raise ValueError("上传的音频文件为空或已损坏")
        ffmpeg_bin = shutil.which("ffmpeg")
        if not ffmpeg_bin:
            raise RuntimeError("服务端未安装 ffmpeg，无法自动处理音频")

        s_sec: float | None = None
        e_sec: float | None = None
        if start_sec is not None:
            s_sec = max(0.0, float(start_sec))
        if end_sec is not None:
            e_sec = max(0.0, float(end_sec))
        if s_sec is not None and e_sec is not None and e_sec <= s_sec:
            raise ValueError("结束秒数必须大于开始秒数")

        # Drama 3 黄金参考时长为 12~20 秒，单段严格限制不超过 22 秒避免超出 prompt 上限
        max_clip_sec = 22.0
        default_clip_sec = 18.0
        if s_sec is not None or e_sec is not None:
            clip_start = s_sec if s_sec is not None else 0.0
            clip_dur = min(max_clip_sec, (e_sec - clip_start) if e_sec is not None else default_clip_sec)
            if clip_dur < 1.5:
                raise ValueError("截取片段过短，请至少截取 2 秒以上的清晰人声")
            use_manual_trim = True
        else:
            clip_start = 0.0
            clip_dur = default_clip_sec
            use_manual_trim = False

        suffix = Path(filename or "voice.mp3").suffix.lower()
        if not suffix or len(suffix) > 8:
            suffix = ".bin"

        with tempfile.TemporaryDirectory(prefix="novelagy_voice_") as tmp:
            in_path = Path(tmp) / f"input{suffix}"
            in_path.write_bytes(raw_bytes)
            source_for_norm = in_path
            source_already_trimmed = False
            vocal_separated = False

            # 若启用自动去背景音且 ONNX 模型已就绪：先裁切为 44.1kHz 立体声，再执行 MDX-Net 人声分离
            model_path = self._vocal_model_path()
            if remove_bgm and model_path.is_file():
                clip_stereo = Path(tmp) / "clip_stereo.wav"
                vocals_stereo = Path(tmp) / "vocals_stereo.wav"
                clip_cmd = [ffmpeg_bin, "-nostdin", "-hide_banner", "-loglevel", "error", "-y"]
                if use_manual_trim and clip_start > 0:
                    clip_cmd += ["-ss", f"{clip_start:.3f}"]
                clip_cmd += [
                    "-i", str(in_path),
                    "-t", f"{clip_dur:.3f}",
                    "-ac", "2",
                    "-ar", "44100",
                    "-c:a", "pcm_s16le",
                    str(clip_stereo),
                ]
                cproc = subprocess.run(clip_cmd, capture_output=True)
                if cproc.returncode == 0 and clip_stereo.is_file() and clip_stereo.stat().st_size > 4096:
                    try:
                        from vocal_separator import get_vocal_separator

                        sep = get_vocal_separator(model_path)
                        sep.separate_wav_file(clip_stereo, vocals_stereo)
                        if vocals_stereo.is_file() and vocals_stereo.stat().st_size > 4096:
                            source_for_norm = vocals_stereo
                            source_already_trimmed = True
                            vocal_separated = True
                    except Exception as exc:
                        print(f"[NovelAGY] 人声分离失败，已降级为原音处理: {exc}", flush=True)

            tmp_out = Path(tmp) / "out.wav"

            def _run_ffmpeg(af_filter: str | None) -> bool:
                cmd = [ffmpeg_bin, "-nostdin", "-hide_banner", "-loglevel", "error", "-y"]
                if not source_already_trimmed and use_manual_trim and clip_start > 0:
                    cmd += ["-ss", f"{clip_start:.3f}"]
                cmd += ["-i", str(source_for_norm)]
                if af_filter:
                    cmd += ["-af", af_filter]
                if not source_already_trimmed:
                    cmd += ["-t", f"{clip_dur:.3f}"]
                cmd += [
                    "-ac",
                    "1",
                    "-ar",
                    "44100",
                    "-c:a",
                    "pcm_s16le",
                    str(tmp_out),
                ]
                proc = subprocess.run(cmd, capture_output=True)
                return proc.returncode == 0 and tmp_out.is_file() and tmp_out.stat().st_size > 4096

            ok = False
            if not use_manual_trim:
                ok = _run_ffmpeg("silenceremove=start_periods=1:start_silence=0.1:start_threshold=-42dB,loudnorm=I=-16:TP=-1.5:LRA=11")
                if ok and self._probe_wav_duration_sec(tmp_out) < 2.0:
                    ok = False
            if not ok:
                ok = _run_ffmpeg("loudnorm=I=-16:TP=-1.5:LRA=11")
            if not ok:
                ok = _run_ffmpeg(None)
            if not ok:
                raise RuntimeError("音频解码失败，请确认上传的是有效的 MP3 / WAV / M4A 文件")

            dur = self._probe_wav_duration_sec(tmp_out)
            if dur < 1.5:
                raise ValueError(f"裁切后的有效音频仅 {dur:.1f} 秒，请调整起止秒数或换一段更长的人声")
            out_wav.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(tmp_out, out_wav)
            return dur, vocal_separated

    def _prepare_reference_wav(
        self,
        raw_bytes: bytes,
        filename: str,
        out_wav: Path,
        start_sec: float | None = None,
        end_sec: float | None = None,
        remove_bgm: bool = False,
    ) -> float:
        """向后兼容封装：返回裁剪并规范化后的 WAV 时长（秒）。"""
        dur, _ = self._prepare_reference_wav_ex(
            raw_bytes,
            filename,
            out_wav,
            start_sec=start_sec,
            end_sec=end_sec,
            remove_bgm=remove_bgm,
        )
        return dur

    def _transcribe_wav_offline(self, wav_path: Path) -> str:
        """在沙盒 CPU 上使用 faster-whisper 离线自动转写参考音频台词（通过 ffmpeg 解码 16k PCM 绕过 PyAV 版本差异）。"""
        try:
            import numpy as np
            from faster_whisper import WhisperModel
        except Exception as exc:
            raise RuntimeError(
                "未填写参考台词，且服务端暂未安装离线语音识别引擎（faster-whisper），请手动输入该片段台词"
            ) from exc

        ffmpeg_bin = shutil.which("ffmpeg")
        if not ffmpeg_bin:
            raise RuntimeError("服务端未安装 ffmpeg，无法解码音频进行离线识别")
        proc = subprocess.run(
            [
                ffmpeg_bin,
                "-nostdin",
                "-hide_banner",
                "-loglevel",
                "error",
                "-i",
                str(wav_path),
                "-ac",
                "1",
                "-ar",
                "16000",
                "-f",
                "f32le",
                "pipe:1",
            ],
            capture_output=True,
            check=True,
        )
        audio_np = np.frombuffer(proc.stdout, dtype=np.float32).copy()
        if audio_np.size < 1600:
            raise RuntimeError("音频解码后无有效内容，请检查裁剪区间")

        if self._whisper_model is None:
            cache_dir = Path("/workspace/.cache/whisper") if Path("/workspace").is_dir() else (self.config_path.parent / ".whisper_cache")
            cache_dir.mkdir(parents=True, exist_ok=True)
            self._whisper_model = WhisperModel(
                "small",
                device="cpu",
                compute_type="int8",
                download_root=str(cache_dir),
            )
        segs, _info = self._whisper_model.transcribe(
            audio_np,
            beam_size=3,
            vad_filter=True,
            initial_prompt="以下是清晰的人声旁白或对话，请准确输出标点符号。",
        )
        text = "".join(s.text for s in segs).strip()
        if not text:
            raise RuntimeError("自动识别未检测到有效人声台词，请检查裁剪区间或手动填写参考台词")
        return text

    async def _find_active_proxy(self) -> tuple[str, str] | None:
        """获取当前在线 Colab 运行时的 Jupyter proxy URL 与 token（优先内存缓存，兜底查 assignments）。"""
        if self._proxy_url and self._proxy_token:
            return self._proxy_url, self._proxy_token
        hdrs = {"X-Colab-Tunnel": "Google", "Accept": "application/json"}
        async with self._op_lock:
            try:
                await self._ensure_browser_page()
                ctx = self._pw_context
                rl = await ctx.request.get(
                    "https://colab.research.google.com/tun/m/assignments?authuser=0",
                    headers=hdrs,
                    timeout=15000,
                )
                if rl.status == 200:
                    adata = _strip_xssi(await rl.text())
                    for item in adata.get("assignments") or []:
                        proxy = item.get("runtimeProxyInfo") or {}
                        if proxy.get("url") and proxy.get("token"):
                            self._active_endpoint = str(item.get("endpoint") or "")
                            self._proxy_url = str(proxy["url"]).rstrip("/")
                            self._proxy_token = str(proxy["token"])
                            return self._proxy_url, self._proxy_token
            except Exception:
                return None
            finally:
                await self._close_browser()
        return None

    async def _hot_sync_voice_to_colab(
        self,
        voice_id: str,
        wav_path: Path | None,
        txt_path: Path | None,
        delete: bool = False,
        subdir: str = "",
        delete_voice_ids: list[str] | None = None,
        sync_meta: bool = True,
    ) -> bool:
        """若 Colab Drama 3 正在线，将音色文件与 voices_meta.json 即时同步（或删除/重命名）并触发免重启热重载。"""
        health = await self.probe_tts_health(timeout=3.0)
        if health is None:
            return False
        proxy = await self._find_active_proxy()
        if proxy is None:
            return False
        purl, ptok = proxy
        phdrs = {"X-Colab-Runtime-Proxy-Token": ptok, "X-Colab-Client-Agent": "vscode"}
        clean_sub = subdir.strip().strip("/")
        try:
            async with httpx.AsyncClient(
                timeout=httpx.Timeout(connect=15.0, read=45.0, write=45.0, pool=15.0),
                limits=httpx.Limits(max_keepalive_connections=0, max_connections=4),
            ) as client:
                prefix = ""
                r_root = await client.get(f"{purl}/api/contents", headers=phdrs)
                if r_root.status_code == 200:
                    names = {item.get("name") for item in (r_root.json().get("content") or []) if isinstance(item, dict)}
                    if "content" in names:
                        prefix = "content/"

                async def _delete_id_everywhere(vid_del: str, target_sub: str = "") -> None:
                    sub_list = [target_sub] if target_sub else ["", "drama3_fast", "public_hub"]
                    for sb in sub_list:
                        rel_dir = f"{prefix}drama3_voices/{sb}" if sb else f"{prefix}drama3_voices"
                        for name in (f"{vid_del}.wav", f"{vid_del}.mp3", f"{vid_del}_transcript.txt", f"{vid_del}.txt"):
                            await client.delete(f"{purl}/api/contents/{rel_dir}/{name}", headers=phdrs)

                if delete_voice_ids:
                    for old_vid in delete_voice_ids:
                        if old_vid:
                            await _delete_id_everywhere(old_vid, clean_sub if clean_sub == "private_voices" else "")

                if delete:
                    await _delete_id_everywhere(voice_id, clean_sub if clean_sub == "private_voices" else "")
                else:
                    await client.put(f"{purl}/api/contents/{prefix}drama3_voices", headers=phdrs, json={"type": "directory"})
                    dest_dir = f"{prefix}drama3_voices"
                    if clean_sub:
                        dest_dir = f"{prefix}drama3_voices/{clean_sub}"
                        await client.put(f"{purl}/api/contents/{dest_dir}", headers=phdrs, json={"type": "directory"})
                    for fp in (wav_path, txt_path):
                        if fp and fp.is_file():
                            b64 = base64.b64encode(fp.read_bytes()).decode("ascii")
                            r_up = await client.put(
                                f"{purl}/api/contents/{dest_dir}/{fp.name}",
                                headers=phdrs,
                                json={"type": "file", "format": "base64", "content": b64},
                            )
                            if r_up.status_code not in (200, 201):
                                return False

                if sync_meta:
                    meta_local = self._assets_dir() / "voices_meta.json"
                    if meta_local.is_file():
                        b64_meta = base64.b64encode(meta_local.read_bytes()).decode("ascii")
                        await client.put(
                            f"{purl}/api/contents/{prefix}drama3_voices/voices_meta.json",
                            headers=phdrs,
                            json={"type": "file", "format": "base64", "content": b64_meta},
                        )

                # 触发 Drama 3 免重启热重载音色缓存
                base = self.tts_base_url
                if base:
                    thdrs = {"Authorization": f"Bearer {self.tts_api_key}"} if self.tts_api_key else {}
                    rr = await client.post(f"{base}/v1/voices/reload", headers=thdrs, timeout=90.0)
                    return rr.status_code == 200
        except Exception:
            return False
        return False

    async def clone_voice(
        self,
        voice_id: str,
        filename: str,
        raw_bytes: bytes,
        transcript: str = "",
        start_sec: float | None = None,
        end_sec: float | None = None,
    ) -> dict[str, Any]:
        """上传 MP3/WAV/M4A 一键炼制专属音色：裁剪提纯 -> 自动/手动台词 -> 永久落盘 -> 在线热重载。"""
        vid = self._validate_voice_id(voice_id)
        assets_dir = self._assets_dir()
        assets_dir.mkdir(parents=True, exist_ok=True)
        wav_path = assets_dir / f"{vid}.wav"
        txt_path = assets_dir / f"{vid}_transcript.txt"

        # 1. 音频裁剪与提纯（线程池执行避免阻塞主事件循环）
        duration_sec = await asyncio.to_thread(
            self._prepare_reference_wav,
            raw_bytes,
            filename,
            wav_path,
            start_sec,
            end_sec,
        )

        # 2. 参考台词：优先用户手填，留空则走离线 faster-whisper 自动识别
        final_transcript = (transcript or "").strip()
        auto_transcribed = False
        if not final_transcript:
            try:
                final_transcript = await asyncio.to_thread(self._transcribe_wav_offline, wav_path)
                auto_transcribed = True
            except Exception:
                # 转写失败时清理未完成的 wav，避免产生无字幕的残缺音色
                wav_path.unlink(missing_ok=True)
                raise

        txt_path.write_text(final_transcript + "\n", encoding="utf-8")

        # 3. 若 Colab L4 当前在线，自动热推送并热重载
        hot_reloaded = await self._hot_sync_voice_to_colab(vid, wav_path, txt_path, delete=False)

        voice_info = {
            "voice_id": vid,
            "filename": wav_path.name,
            "transcript": final_transcript,
            "duration_sec": duration_sec,
            "size_bytes": wav_path.stat().st_size,
            "updated_at": wav_path.stat().st_mtime,
        }
        msg = (
            f"音色「{vid}」炼制成功（{duration_sec:.1f}s）并已热加载到在线 Colab，立即可用！"
            if hot_reloaded
            else f"音色「{vid}」已永久保存（{duration_sec:.1f}s），下次 Colab 开机自动加载！"
        )
        return {
            "ok": True,
            "voice": voice_info,
            "auto_transcribed": auto_transcribed,
            "hot_reloaded": hot_reloaded,
            "message": msg,
            "voices": self.list_custom_voices(),
        }

    async def delete_custom_voice(self, voice_id: str) -> dict[str, Any]:
        vid = self._validate_voice_id(voice_id)
        deleted = False
        deleted_subdir = ""
        for folder, source in self._voice_scan_dirs():
            if not folder.is_dir():
                continue
            hit_here = False
            for name in (f"{vid}.wav", f"{vid}.mp3", f"{vid}_transcript.txt", f"{vid}.txt"):
                fp = folder / name
                if fp.is_file():
                    fp.unlink()
                    deleted = True
                    hit_here = True
            if hit_here and source == "private" and not deleted_subdir:
                deleted_subdir = "private_voices"
        hot_reloaded = (
            await self._hot_sync_voice_to_colab(vid, None, None, delete=True, subdir=deleted_subdir)
            if deleted
            else False
        )
        return {
            "ok": True,
            "deleted": deleted,
            "hot_reloaded": hot_reloaded,
            "voices": self.list_custom_voices(),
        }

    def schedule_backup_from_colab(self) -> None:
        """异步防抖回写：将 Colab 内修改的 api_keys.json 与三层声音库持久化回沙盒，避免重启丢失。"""
        if self._backup_task and not self._backup_task.done():
            return
        self._backup_task = asyncio.create_task(self.backup_voice_state_from_colab())

    async def backup_voice_state_from_colab(self) -> bool:
        """从在线 Colab 反向拉取 api_keys.json / voices_meta.json 与协作声音目录到沙盒持久化目录。"""
        proxy = await self._find_active_proxy()
        if proxy is None:
            return False
        purl, ptok = proxy
        phdrs = {"X-Colab-Runtime-Proxy-Token": ptok, "X-Colab-Client-Agent": "vscode"}
        assets_dir = self._assets_dir()
        assets_dir.mkdir(parents=True, exist_ok=True)
        try:
            async with httpx.AsyncClient(
                timeout=httpx.Timeout(connect=15.0, read=45.0, write=30.0, pool=15.0),
                limits=httpx.Limits(max_keepalive_connections=0, max_connections=4),
            ) as client:
                prefix = ""
                r_root = await client.get(f"{purl}/api/contents", headers=phdrs)
                if r_root.status_code == 200:
                    names = {item.get("name") for item in (r_root.json().get("content") or []) if isinstance(item, dict)}
                    if "content" in names:
                        prefix = "content/"

                async def _download_file(remote_rel: str, local_dst: Path) -> None:
                    r = await client.get(f"{purl}/api/contents/{prefix}drama3_voices/{remote_rel}", headers=phdrs)
                    if r.status_code != 200:
                        return
                    obj = r.json()
                    content = obj.get("content")
                    fmt = obj.get("format")
                    if content is None:
                        return
                    local_dst.parent.mkdir(parents=True, exist_ok=True)
                    if fmt == "base64":
                        local_dst.write_bytes(base64.b64decode(content))
                    elif isinstance(content, str):
                        local_dst.write_text(content, encoding="utf-8")

                for top_file in ("api_keys.json", "voices_meta.json"):
                    await _download_file(top_file, assets_dir / top_file)

                for sub in ("private_voices", "pending_voices", "drama3_fast", "public_hub"):
                    r_dir = await client.get(f"{purl}/api/contents/{prefix}drama3_voices/{sub}", headers=phdrs)
                    if r_dir.status_code != 200:
                        continue
                    items = r_dir.json().get("content") or []
                    local_sub = assets_dir / sub
                    local_sub.mkdir(parents=True, exist_ok=True)
                    remote_names: set[str] = set()
                    for item in items:
                        if not isinstance(item, dict) or item.get("type") != "file":
                            continue
                        fname = str(item.get("name") or "")
                        if not fname:
                            continue
                        remote_names.add(fname)
                        dst = local_sub / fname
                        remote_size = item.get("size")
                        if dst.is_file() and isinstance(remote_size, int) and dst.stat().st_size == remote_size:
                            continue
                        await _download_file(f"{sub}/{fname}", dst)
                    if sub in ("private_voices", "pending_voices"):
                        for local_fp in list(local_sub.iterdir()):
                            if local_fp.is_file() and local_fp.name not in remote_names:
                                local_fp.unlink(missing_ok=True)
            return True
        except Exception:
            return False
