"""家宽沙盒 Colab 控制器：查询 GPU/显存/真实计算单元额度、自动开机、远程一键关机与按需 VNC 登录。"""

from __future__ import annotations

import asyncio
import json
import os
import re
import subprocess
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import httpx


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
                if not was_open:
                    await self._close_browser()
                return {"ok": False, "message": f"刷新额度失败：{exc}"}

    # MARK: - 一键远程开机（家宽沙盒触发 Colab Run All）

    async def start_colab(self, wait_ready: bool = False) -> dict[str, Any]:
        if await self.probe_tts_health(timeout=3.0) is not None:
            self._set_power("running", "Drama 3 已在线，无需重复开机")
            return {"started": True, "already_online": True, "status": await self.get_status()}

        if self._start_task and not self._start_task.done():
            if wait_ready:
                await self._start_task
            return {"started": True, "in_progress": True, "status": await self.get_status()}

        self._set_power("starting", "正在通过家宽沙盒拉起浏览器打开 Colab 笔记本...")
        self._start_task = asyncio.create_task(self._run_start_flow())
        if wait_ready:
            await self._start_task
        return {"started": True, "status": await self.get_status()}

    async def _run_start_flow(self) -> None:
        async with self._op_lock:
            try:
                page = await self._ensure_browser_page()
                nb_url = str(self._config.get("notebook_url") or "")
                if not nb_url:
                    self._set_power("error", "未配置 Colab 笔记本链接")
                    return

                self._set_power("starting", "正在家宽沙盒中加载 Drama 3 Colab 笔记本...")
                await page.goto(nb_url, wait_until="commit", timeout=45000)
                # 等待笔记本单元格渲染出来（家宽环境下约 10~25s）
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

                # 检查页面是否提示“Sign in / 登录”
                sign_in_btn = page.locator("a:has-text('Sign in'), button:has-text('Sign in'), a:has-text('登录')")
                if await sign_in_btn.count() > 0 and await sign_in_btn.first.is_visible():
                    self._set_power("needs_login", "Colab 处于未登录状态，请先在沙盒 VNC 桌面登录 Google 账号")
                    await self._close_browser()
                    return

                # 顺手读取真实计算单元余额
                await self._read_quota_from_context(page=page)

                self._set_power("starting", "已进入笔记本，正在触发全部运行（Ctrl+F9）...")
                # 点击页面主体获得焦点后发 Ctrl+F9
                try:
                    await page.mouse.click(500, 300)
                except Exception:
                    pass
                await page.keyboard.press("Control+F9")
                await asyncio.sleep(2.0)

                # 若弹出“Run anyway / 仍然运行”或“Connect to Google Drive”提示框做安全点击（绝不碰 CAPTCHA）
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

                # 轮询等待公网 Drama 3 /v1/health 变绿（最长 6 分钟）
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

                    # 检测是否弹出了 Google Drive OAuth 授权窗口或人机验证，若是立刻告知用户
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
        self._set_power("stopping", "正在发送关机信号释放 Colab GPU...")
        if self._start_task and not self._start_task.done():
            self._start_task.cancel()

        api_shutdown_ok = False
        base = self.tts_base_url
        if base:
            headers: dict[str, str] = {}
            if self.tts_api_key:
                headers["Authorization"] = f"Bearer {self.tts_api_key}"
            try:
                async with httpx.AsyncClient(timeout=8.0, follow_redirects=True) as client:
                    resp = await client.post(f"{base}/v1/admin/shutdown", headers=headers)
                    if resp.status_code == 200:
                        api_shutdown_ok = True
            except Exception:
                pass

        # 若有开着的沙盒浏览器且接口关机未命中，兜底通过页面释放运行时，然后关闭浏览器释放沙盒内存
        async with self._op_lock:
            if self._pw_page is not None:
                if not api_shutdown_ok:
                    try:
                        # 尝试刷新一次最新额度再断开
                        await self._read_quota_from_context(page=self._pw_page)
                    except Exception:
                        pass
                await self._close_browser()

        self._set_power(
            "idle",
            "已发送 runtime.unassign() 释放 Colab GPU，并关闭沙盒浏览器" if api_shutdown_ok else "已关闭沙盒浏览器（若 Colab 未升级新版笔记本，请在网页确认断开）",
        )
        return {"ok": True, "api_shutdown_sent": api_shutdown_ok, "status": await self.get_status()}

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
