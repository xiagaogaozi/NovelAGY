"""NovelAGY 电脑端 Bridge 主服务：REST API + WebSocket 流式对话 + 局域网扫码启动。"""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import shutil
import socket
import subprocess
import sys
import time
import uuid
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any

import qrcode
import uvicorn
from fastapi import Depends, FastAPI, File, Header, HTTPException, Query, Request, UploadFile, WebSocket, WebSocketDisconnect
from fastapi.responses import FileResponse
from pydantic import BaseModel

from agent_backend import AgyAcpBackend, build_history_recovery_prompt, build_novel_prompt
from audiobook_manager import AudiobookManager
from colab_controller import ColabController
from igs_host_api import register_igs_routes
from igs_store import IGSStore, IGSStoreError
from igs_updater import IGSUpdater
from tts_studio_web import create_tts_studio_app
from config import (
    PLUGIN_ROOT,
    ServerConfig,
    load_or_create_token,
    load_pairing_state,
    load_user_state,
    merge_save_user_state,
    save_pairing_state,
)
from conversation_store import ConversationStore
from novel_store import NovelStore, NovelStoreError
from watcher import NovelFileWatcher


class CreateProjectReq(BaseModel):
    name: str


class CreateConversationReq(BaseModel):
    title: str = "新对话"


class ReplaceExcerptReq(BaseModel):
    chapter_id: str
    original_text: str
    new_text: str
    offset_hint: int | None = None


class SaveChapterReq(BaseModel):
    chapter_id: str
    content: str


class ReplaceAllReq(BaseModel):
    find_text: str
    replace_text: str


class ColabConfigUpdateReq(BaseModel):
    notebook_url: str | None = None
    tts_base_url: str | None = None
    tts_api_key: str | None = None
    default_voice: str | None = None
    keep_browser_alive: bool | None = None


class AudiobookGenerateReq(BaseModel):
    chapter_ids: list[str] | None = None
    voice: str | None = None
    speed: float = 1.0
    overwrite: bool = False
    auto_start_colab: bool = True
    auto_shutdown_colab: bool = True


class BatchChaptersReq(BaseModel):
    chapter_ids: list[str]


class UserStatePatchReq(BaseModel):
    tts_config: dict[str, Any] | None = None
    reader_theme: dict[str, Any] | None = None
    reader_progress: dict[str, Any] | None = None
    bookmarks: dict[str, Any] | None = None


class ConnectionHub:
    """管理所有在线 iOS 客户端 WebSocket 连接并支持广播。"""

    def __init__(self) -> None:
        self._clients: set[WebSocket] = set()
        self._lock = asyncio.Lock()

    async def add(self, ws: WebSocket) -> None:
        async with self._lock:
            self._clients.add(ws)

    async def remove(self, ws: WebSocket) -> None:
        async with self._lock:
            self._clients.discard(ws)

    async def send_json(self, ws: WebSocket, payload: dict[str, Any]) -> None:
        try:
            await ws.send_text(json.dumps(payload, ensure_ascii=False))
        except Exception:
            await self.remove(ws)

    async def broadcast(self, payload: dict[str, Any]) -> None:
        text = json.dumps(payload, ensure_ascii=False)
        async with self._lock:
            targets = list(self._clients)
        for ws in targets:
            try:
                await ws.send_text(text)
            except Exception:
                await self.remove(ws)


import ipaddress
import psutil


def _is_virtual_iface(name: str) -> bool:
    lower = name.lower()
    virtual_keywords = (
        "meta",
        "clash",
        "mihomo",
        "sing-box",
        "tun",
        "tap",
        "tailscale",
        "radmin",
        "vethernet",
        "wsl",
        "hyper-v",
        "vmware",
        "virtualbox",
        "docker",
        "loopback",
        "bluetooth",
        "蓝牙",
    )
    return any(k in lower for k in virtual_keywords)


def get_plugin_version_info() -> dict[str, Any]:
    """实时读取服务端 plugin.json 版本号与当前 Git 短提交号。"""
    version = "0.0.0"
    manifest = PLUGIN_ROOT / "plugin.json"
    if manifest.is_file():
        try:
            data = json.loads(manifest.read_text(encoding="utf-8"))
            version = str(data.get("version") or version)
        except Exception:
            pass
    is_git = (PLUGIN_ROOT / ".git").exists()
    commit = ""
    if is_git:
        try:
            res = subprocess.run(
                ["git", "rev-parse", "--short", "HEAD"],
                cwd=str(PLUGIN_ROOT),
                capture_output=True,
                text=True,
                timeout=3,
            )
            if res.returncode == 0:
                commit = res.stdout.strip()
        except Exception:
            pass
    return {
        "version": version,
        "commit": commit,
        "is_git_repo": is_git,
    }


def _perform_plugin_git_update() -> dict[str, Any]:
    """从 origin/main 拉取最新服务端插件代码（仅 fast-forward，不动用户小说与 Token）。"""
    before = get_plugin_version_info()
    if not before["is_git_repo"]:
        return {
            "ok": False,
            "updated": False,
            "restarting": False,
            "version": before["version"],
            "commit": before["commit"],
            "message": "当前服务端不是 Git 仓库，无法自动拉取更新",
        }
    env = os.environ.copy()
    env.setdefault("GODEBUG", "tlsmlkem=0")
    try:
        fetch = subprocess.run(
            ["git", "fetch", "origin", "main", "--tags"],
            cwd=str(PLUGIN_ROOT),
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        if fetch.returncode != 0:
            err = (fetch.stderr or fetch.stdout or "git fetch 失败").strip().splitlines()[-1][:160]
            return {
                "ok": False,
                "updated": False,
                "restarting": False,
                "version": before["version"],
                "commit": before["commit"],
                "message": f"检查服务端更新失败：{err}",
            }
        local_head = subprocess.run(
            ["git", "rev-parse", "HEAD"],
            cwd=str(PLUGIN_ROOT),
            capture_output=True,
            text=True,
            timeout=5,
        ).stdout.strip()
        remote_head = subprocess.run(
            ["git", "rev-parse", "origin/main"],
            cwd=str(PLUGIN_ROOT),
            capture_output=True,
            text=True,
            timeout=5,
        ).stdout.strip()
        if local_head and remote_head and local_head == remote_head:
            return {
                "ok": True,
                "updated": False,
                "restarting": False,
                "version": before["version"],
                "commit": before["commit"],
                "message": f"服务端已是最新（v{before['version']}）",
            }
        pull = subprocess.run(
            ["git", "pull", "--ff-only", "origin", "main"],
            cwd=str(PLUGIN_ROOT),
            env=env,
            capture_output=True,
            text=True,
            timeout=45,
        )
        if pull.returncode != 0:
            err = (pull.stderr or pull.stdout or "git pull 失败").strip().splitlines()[-1][:160]
            return {
                "ok": False,
                "updated": False,
                "restarting": False,
                "version": before["version"],
                "commit": before["commit"],
                "message": f"拉取服务端更新失败：{err}",
            }
        after = get_plugin_version_info()
        return {
            "ok": True,
            "updated": True,
            "restarting": False,
            "previous_version": before["version"],
            "previous_commit": before["commit"],
            "version": after["version"],
            "commit": after["commit"],
            "message": f"服务端已更新至 v{after['version']} ({after['commit']})",
        }
    except Exception as exc:
        return {
            "ok": False,
            "updated": False,
            "restarting": False,
            "version": before["version"],
            "commit": before["commit"],
            "message": f"更新异常：{exc}",
        }


def get_lan_ip(preferred_ip: str = "") -> str:
    """探测本机真实局域网 IPv4 地址（排除虚拟网卡，并优先沿用上次固化 IP 防止二维码变化）。"""
    candidates: list[tuple[int, str]] = []
    valid_ips: set[str] = set()
    for iface_name, addrs in psutil.net_if_addrs().items():
        if _is_virtual_iface(iface_name):
            continue
        for addr in addrs:
            if addr.family != socket.AF_INET:
                continue
            ip_str = addr.address
            try:
                ip_obj = ipaddress.IPv4Address(ip_str)
            except ValueError:
                continue
            if ip_obj.is_loopback or ip_obj.is_link_local or ip_str.startswith("198.18."):
                continue
            valid_ips.add(ip_str)
            if ip_str.startswith("192.168."):
                priority = 0
            elif ip_str.startswith("10."):
                priority = 1
            elif ip_obj.is_private:
                priority = 2
            else:
                priority = 3
            if "wlan" in iface_name.lower() or "wi-fi" in iface_name.lower() or "以太网" in iface_name.lower():
                priority -= 1
            candidates.append((priority, ip_str))

    if preferred_ip and preferred_ip in valid_ips:
        return preferred_ip

    if candidates:
        candidates.sort(key=lambda x: x[0])
        return candidates[0][1]

    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("8.8.8.8", 80))
            ip = s.getsockname()[0]
            if ip and not ip.startswith("127.") and not ip.startswith("198.18."):
                return ip
    except OSError:
        pass
    return "127.0.0.1"


def build_pairing_info(config: ServerConfig, advertise_ip: str | None = None) -> tuple[dict[str, Any], str]:
    """构建扫码配对信息 JSON 与可读连接地址，支持公网 HTTPS/路径前缀与局域网模式。"""
    from urllib.parse import urlparse

    pub = (config.public_url or "").strip().rstrip("/")
    if pub:
        parsed = urlparse(pub)
        scheme = (parsed.scheme or "https").lower()
        host = parsed.hostname or advertise_ip or get_lan_ip()
        default_port = 443 if scheme == "https" else 80
        port = parsed.port or default_port
        base_path = parsed.path.rstrip("/")
        info: dict[str, Any] = {
            "scheme": scheme,
            "host": host,
            "port": port,
            "token": config.pairing_token,
            "name": socket.gethostname(),
        }
        if base_path:
            info["base_path"] = base_path
        port_part = "" if port == default_port else f":{port}"
        display_url = f"{scheme}://{host}{port_part}{base_path}"
        return info, display_url

    saved_state = load_pairing_state()
    preferred_ip = str(saved_state.get("lan_ip") or "")
    ip = advertise_ip or get_lan_ip(preferred_ip=preferred_ip)
    if ip and ip != "127.0.0.1":
        save_pairing_state({"lan_ip": ip, "port": config.port})
    info = {
        "scheme": "http",
        "host": ip,
        "port": config.port,
        "token": config.pairing_token,
        "name": socket.gethostname(),
    }
    return info, f"http://{ip}:{config.port}"


def build_pairing_qr_svg(config: ServerConfig) -> tuple[str, dict[str, Any]]:
    """生成配对信息及高清 SVG 二维码。"""
    import io
    import qrcode.image.svg

    info, _ = build_pairing_info(config)
    payload = json.dumps(info, ensure_ascii=False)
    factory = qrcode.image.svg.SvgPathImage
    img = qrcode.make(payload, image_factory=factory, box_size=10, border=2)
    buf = io.BytesIO()
    img.save(buf)
    svg_str = buf.getvalue().decode("utf-8")
    return svg_str, info


def _ensure_utf8_stdio() -> None:
    """确保 Windows 管道模式下 stdout/stderr 使用 UTF-8 且不因字符编码崩溃。"""
    for stream in (sys.stdout, sys.stderr):
        reconfigure = getattr(stream, "reconfigure", None)
        if callable(reconfigure):
            try:
                reconfigure(encoding="utf-8", errors="replace")
            except Exception:
                pass


def print_pairing_qr(config: ServerConfig, advertise_ip: str | None = None) -> None:
    """在终端打印扫码配对二维码。"""
    info, display_url = build_pairing_info(config, advertise_ip=advertise_ip)
    payload = json.dumps(info, ensure_ascii=False)
    qr = qrcode.QRCode(border=1)
    qr.add_data(payload)
    qr.make(fit=True)
    try:
        print("\n" + "=" * 54)
        print("  NovelAGY Bridge 已就绪 — 请用 iPhone App 扫码连接")
        print("=" * 54)
        qr.print_ascii(invert=True)
        print(f"连接地址   : {display_url}")
        print(f"配对 Token : {config.pairing_token}")
        print(f"小说根目录 : {config.novels_root}")
        print("=" * 54 + "\n")
    except UnicodeEncodeError:
        print(f"NovelAGY Bridge ready at {display_url}")


def create_app(config: ServerConfig | None = None, backend: Any | None = None) -> FastAPI:
    cfg = config or ServerConfig()
    store = NovelStore(cfg.novels_root, cfg.ignored_dirs)
    igs_store = IGSStore(cfg.igs_root)
    igs_updater = IGSUpdater(cfg.igs_root, cfg.igs_upstream_repo)
    agent = backend or AgyAcpBackend(cfg.agy_bin, default_cwd=cfg.novels_root)
    hub = ConnectionHub()
    colab_cfg_path = Path(__file__).resolve().parent / ".colab_config.json"
    colab = ColabController(colab_cfg_path)
    audiobooks = AudiobookManager(store=store, colab=colab, broadcast=hub.broadcast)
    active_tasks: dict[str, asyncio.Task[Any]] = {}
    live_snapshots: dict[str, dict[str, Any]] = {}

    def verify_token(
        authorization: str | None = Header(default=None),
        token: str | None = Query(default=None),
    ) -> None:
        supplied = token or ""
        if authorization and authorization.lower().startswith("bearer "):
            supplied = authorization[7:].strip()
        if supplied != cfg.pairing_token:
            raise HTTPException(status_code=401, detail="无效的配对 Token")

    @asynccontextmanager
    async def lifespan(_app: FastAPI):
        loop = asyncio.get_running_loop()

        async def on_chapter_changed(project_id: str, chapter_id: str) -> None:
            store.invalidate_chapter_cache(project_id)
            await hub.broadcast(
                {
                    "type": "chapter.updated",
                    "project_id": project_id,
                    "chapter_id": chapter_id,
                    "timestamp": time.time(),
                }
            )

        watcher = NovelFileWatcher(cfg.novels_root, cfg.ignored_dirs, loop, on_chapter_changed)
        watcher.start()
        # 后台预热常驻 ACP 引擎与真实模型列表，不阻塞端口监听
        warmup_task = asyncio.create_task(agent.list_models(force_refresh=True))

        # 若开启了独立 TTS 网页工坊端口（如沙盒内 NOVELAGY_TTS_STUDIO_PORT=18080 供 Cloudflare Tunnel 接入），
        # 在同事件循环中挂载隔离的 studio_app（不暴露小说/AGY/Colab开关机）
        studio_server: uvicorn.Server | None = None
        studio_task: asyncio.Task[None] | None = None
        studio_port_raw = (os.environ.get("NOVELAGY_TTS_STUDIO_PORT") or "").strip()
        if not studio_port_raw and not os.environ.get("PYTEST_CURRENT_TEST"):
            if (Path(__file__).resolve().parent / ".drama3_assets" / "drama3_config.json").is_file():
                studio_port_raw = "18080"
        if studio_port_raw.isdigit() and int(studio_port_raw) > 0:
            studio_port = int(studio_port_raw)
            studio_app = create_tts_studio_app(colab)
            studio_cfg = uvicorn.Config(studio_app, host="127.0.0.1", port=studio_port, log_level="warning")
            studio_server = uvicorn.Server(studio_cfg)
            studio_server.install_signal_handlers = lambda: None  # type: ignore[method-assign]
            studio_task = asyncio.create_task(studio_server.serve())
            print(f"[NovelAGY] 独立 TTS 音色工坊网关已监听 http://127.0.0.1:{studio_port}")

        async def _auto_attach_keepalive() -> None:
            await asyncio.sleep(3.0)
            try:
                if await colab.probe_tts_health(timeout=4.0) is not None:
                    res = await colab.ensure_keepalive_cell_attached()
                    if res.get("ok"):
                        print(f"[NovelAGY] 已自动附着到在线 Colab 单单元格循环保活 (kernel={res.get('kernel_id', '')[:8]})")
            except Exception:
                pass

        attach_ka_task = asyncio.create_task(_auto_attach_keepalive())

        try:
            yield
        finally:
            attach_ka_task.cancel()
            if studio_server is not None:
                studio_server.should_exit = True
            if studio_task is not None:
                try:
                    await asyncio.wait_for(studio_task, timeout=3.0)
                except Exception:
                    studio_task.cancel()
            warmup_task.cancel()
            watcher.stop()
            for t in list(active_tasks.values()):
                t.cancel()
            if hasattr(agent, "stop"):
                await agent.stop()

    app = FastAPI(title="NovelAGY Bridge", version="0.1.0", lifespan=lifespan)

    @app.get("/api/health", dependencies=[Depends(verify_token)])
    async def health() -> dict[str, Any]:
        ver = get_plugin_version_info()
        return {
            "status": "ok",
            "host_name": socket.gethostname(),
            "plugin_version": ver["version"],
            "git_commit": ver["commit"],
            "can_self_update": ver["is_git_repo"],
            "novels_root": str(cfg.novels_root),
            "agy_available": bool(shutil.which(cfg.agy_bin)),
            "active_tasks": len(active_tasks),
            "online_clients": len(hub._clients),
        }

    @app.post("/api/plugin/update", dependencies=[Depends(verify_token)])
    async def update_server_plugin() -> dict[str, Any]:
        """供手机端「同步刷新项目与模型」联动检查并拉取服务端最新更新；有新版本且空闲时自动平滑重启。"""
        result = await asyncio.to_thread(_perform_plugin_git_update)
        if result.get("updated"):
            if active_tasks:
                result["restarting"] = False
                result["message"] = (
                    f"服务端代码已更新至 v{result.get('version', '')}，当前有生成任务进行中，待空闲重启后生效"
                )
            else:
                result["restarting"] = True
                result["message"] = f"服务端已更新至 v{result.get('version', '')}，正在平滑重启生效..."

                async def _restart_soon() -> None:
                    await asyncio.sleep(0.35)
                    try:
                        if hasattr(agent, "stop"):
                            await agent.stop()
                    finally:
                        # 退出码 75：通知守护脚本 / 桌面 sidecar 立即重新拉起新版服务
                        os._exit(75)

                asyncio.create_task(_restart_soon())
        return result

    @app.get("/api/local/pairing_info")
    async def local_pairing_info(request: Request) -> dict[str, Any]:
        """仅限本机桌面插件访问：返回当前二维码 SVG、连接地址、Token 与状态。"""
        host = request.client.host if request.client else ""
        if host and host not in ("127.0.0.1", "::1", "localhost", "testclient"):
            raise HTTPException(status_code=403, detail="仅限本机访问")
        svg_str, info = build_pairing_qr_svg(cfg)
        return {
            "status": "ok",
            "pid": os.getpid(),
            "pairing": info,
            "qr_svg": svg_str,
            "novels_root": str(cfg.novels_root),
            "active_tasks": len(active_tasks),
            "online_clients": len(hub._clients),
        }

    @app.post("/api/local/shutdown")
    async def local_shutdown(request: Request) -> dict[str, str]:
        """仅限本机桌面插件调用：优雅关闭 Bridge 服务及常驻 ACP 引擎。"""
        host = request.client.host if request.client else ""
        if host not in ("127.0.0.1", "::1", "localhost"):
            raise HTTPException(status_code=403, detail="仅限本机访问")

        async def _exit_soon() -> None:
            await asyncio.sleep(0.15)
            try:
                if hasattr(agent, "stop"):
                    await agent.stop()
            finally:
                os._exit(0)

        asyncio.create_task(_exit_soon())
        return {"status": "stopping"}

    @app.get("/api/models", dependencies=[Depends(verify_token)])
    async def list_models(refresh: bool = Query(default=False)) -> dict[str, Any]:
        models = await agent.list_models(force_refresh=refresh)
        return {"models": models, "default_model": cfg.default_model}

    @app.get("/api/projects", dependencies=[Depends(verify_token)])
    async def list_projects() -> dict[str, Any]:
        projects = await asyncio.to_thread(store.list_projects)
        return {
            "projects": [
                {
                    "id": p.id,
                    "name": p.name,
                    "chapter_count": p.chapter_count,
                    "has_lore_dir": p.has_lore_dir,
                    "has_style_dir": p.has_style_dir,
                    "updated_at": p.updated_at,
                }
                for p in projects
            ]
        }

    @app.post("/api/projects", dependencies=[Depends(verify_token)])
    async def create_project(req: CreateProjectReq) -> dict[str, Any]:
        try:
            p = await asyncio.to_thread(store.create_project, req.name)
        except NovelStoreError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        return {
            "project": {
                "id": p.id,
                "name": p.name,
                "chapter_count": p.chapter_count,
                "has_lore_dir": p.has_lore_dir,
                "has_style_dir": p.has_style_dir,
                "updated_at": p.updated_at,
            }
        }

    @app.post("/api/projects/import", dependencies=[Depends(verify_token)])
    async def import_book_project(
        file: UploadFile = File(...),
        name: str | None = Query(default=None),
    ) -> dict[str, Any]:
        """上传本地 TXT 或 EPUB 电子书，自动解析分章并生成新小说项目。"""
        data = await file.read()
        if len(data) > 80 * 1024 * 1024:
            raise HTTPException(status_code=413, detail="文件过大，单个小说文件上限为 80MB")
        try:
            p, imported_chapters = await asyncio.to_thread(
                store.import_book, file.filename or "导入小说.txt", data, name
            )
        except NovelStoreError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        return {
            "project": {
                "id": p.id,
                "name": p.name,
                "chapter_count": p.chapter_count,
                "has_lore_dir": p.has_lore_dir,
                "has_style_dir": p.has_style_dir,
                "updated_at": p.updated_at,
            },
            "imported_chapters": imported_chapters,
        }

    @app.delete("/api/projects/{project_id}", dependencies=[Depends(verify_token)])
    async def delete_project(project_id: str) -> dict[str, Any]:
        try:
            await asyncio.to_thread(store.delete_project, project_id)
        except NovelStoreError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc
        return {"deleted": True}

    @app.get("/api/projects/{project_id}/chapters", dependencies=[Depends(verify_token)])
    async def list_chapters(project_id: str) -> dict[str, Any]:
        try:
            chapters = await asyncio.to_thread(store.list_chapters, project_id)
        except NovelStoreError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc
        return {
            "chapters": [
                {
                    "id": c.id,
                    "title": c.title,
                    "rel_path": c.rel_path,
                    "char_count": c.char_count,
                    "updated_at": c.updated_at,
                }
                for c in chapters
            ]
        }

    @app.get("/api/user_state", dependencies=[Depends(verify_token)])
    async def get_user_state() -> dict[str, Any]:
        """读取跨重装/跨设备持久化的朗读预设、自建端口地址、阅读位置、书签与排版偏好。"""
        state = await asyncio.to_thread(load_user_state, cfg.user_state_file)
        return {"state": state}

    @app.put("/api/user_state", dependencies=[Depends(verify_token)])
    async def update_user_state(req: UserStatePatchReq) -> dict[str, Any]:
        """按时间戳增量合并并持久化客户端用户状态。"""
        patch = req.model_dump(exclude_none=True)
        state = await asyncio.to_thread(merge_save_user_state, patch, cfg.user_state_file)
        return {"state": state}

    @app.get("/api/projects/{project_id}/chapters/content", dependencies=[Depends(verify_token)])
    async def read_chapter(project_id: str, chapter_id: str = Query(...)) -> dict[str, Any]:
        try:
            info, content = await asyncio.to_thread(store.read_chapter, project_id, chapter_id)
        except NovelStoreError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc
        return {
            "chapter": {
                "id": info.id,
                "title": info.title,
                "rel_path": info.rel_path,
                "char_count": info.char_count,
                "updated_at": info.updated_at,
                "content": content,
            }
        }

    @app.post("/api/projects/{project_id}/chapters/batch", dependencies=[Depends(verify_token)])
    async def read_chapters_batch(project_id: str, req: BatchChaptersReq) -> dict[str, Any]:
        """单次批量读取多章正文，加速长篇小说预加载与零延迟切章。"""
        try:
            items = await asyncio.to_thread(store.read_chapters_batch, project_id, req.chapter_ids)
        except NovelStoreError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc
        return {
            "chapters": [
                {
                    "id": info.id,
                    "title": info.title,
                    "rel_path": info.rel_path,
                    "char_count": info.char_count,
                    "updated_at": info.updated_at,
                    "content": content,
                }
                for info, content in items
            ]
        }

    @app.put("/api/projects/{project_id}/chapters/content", dependencies=[Depends(verify_token)])
    async def save_chapter(project_id: str, req: SaveChapterReq) -> dict[str, Any]:
        try:
            info = store.write_chapter(project_id, req.chapter_id, req.content)
        except NovelStoreError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        return {
            "chapter": {
                "id": info.id,
                "title": info.title,
                "rel_path": info.rel_path,
                "char_count": info.char_count,
                "updated_at": info.updated_at,
            }
        }

    @app.patch("/api/projects/{project_id}/chapters/replace", dependencies=[Depends(verify_token)])
    async def replace_chapter_excerpt(project_id: str, req: ReplaceExcerptReq) -> dict[str, Any]:
        try:
            info, updated = store.replace_excerpt(
                project_id=project_id,
                chapter_id=req.chapter_id,
                original_text=req.original_text,
                new_text=req.new_text,
                offset_hint=req.offset_hint,
            )
        except NovelStoreError as exc:
            raise HTTPException(status_code=409, detail=str(exc)) from exc
        return {
            "chapter": {
                "id": info.id,
                "title": info.title,
                "rel_path": info.rel_path,
                "char_count": info.char_count,
                "updated_at": info.updated_at,
                "content": updated,
            }
        }

    @app.get("/api/projects/{project_id}/search", dependencies=[Depends(verify_token)])
    async def search_project(project_id: str, q: str = Query(default="")) -> dict[str, Any]:
        try:
            hits = await asyncio.to_thread(store.search_project, project_id, q)
        except NovelStoreError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc
        return {"results": hits}

    @app.post("/api/projects/{project_id}/replace_all", dependencies=[Depends(verify_token)])
    async def replace_all_in_project(project_id: str, req: ReplaceAllReq) -> dict[str, Any]:
        try:
            summary = await asyncio.to_thread(store.replace_all_in_project, project_id, req.find_text, req.replace_text)
        except NovelStoreError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        modified = summary["modified_chapters"]
        if modified:
            await hub.broadcast(
                {
                    "type": "chapter.updated",
                    "project_id": project_id,
                    "chapter_id": modified[0],
                    "timestamp": time.time(),
                }
            )
        return summary

    # MARK: - Colab 远程开关机 / 额度 / VNC 控制接口

    @app.get("/api/colab/status", dependencies=[Depends(verify_token)])
    async def colab_status() -> dict[str, Any]:
        return await colab.get_status()

    @app.post("/api/colab/config", dependencies=[Depends(verify_token)])
    async def colab_update_config(req: ColabConfigUpdateReq) -> dict[str, Any]:
        updated = colab.update_config(req.model_dump())
        return {"config": updated, "status": await colab.get_status()}

    @app.post("/api/colab/start", dependencies=[Depends(verify_token)])
    async def colab_start() -> dict[str, Any]:
        return await colab.start_colab(wait_ready=False)

    @app.post("/api/colab/shutdown", dependencies=[Depends(verify_token)])
    async def colab_shutdown() -> dict[str, Any]:
        return await colab.shutdown_colab()

    @app.post("/api/colab/quota", dependencies=[Depends(verify_token)])
    async def colab_refresh_quota() -> dict[str, Any]:
        return await colab.refresh_quota()

    @app.post("/api/colab/vnc/start", dependencies=[Depends(verify_token)])
    async def colab_vnc_start() -> dict[str, Any]:
        return await asyncio.to_thread(colab.start_login_vnc)

    @app.post("/api/colab/vnc/stop", dependencies=[Depends(verify_token)])
    async def colab_vnc_stop() -> dict[str, Any]:
        return await asyncio.to_thread(colab.stop_login_vnc)

    # MARK: - 音色工坊（上传 MP3/WAV 自动裁剪提纯、离线 ASR 转写、永久保存与试听）

    @app.get("/api/colab/voices", dependencies=[Depends(verify_token)])
    async def colab_list_voices(sync: bool = Query(default=False)) -> dict[str, Any]:
        synced_from_colab = False
        if sync:
            try:
                if await colab.probe_tts_health(timeout=3.0) is not None:
                    synced_from_colab = await colab.backup_voice_state_from_colab()
            except Exception:
                synced_from_colab = False
        voices = await asyncio.to_thread(colab.list_custom_voices)
        return {"voices": voices, "synced_from_colab": synced_from_colab}

    @app.post("/api/colab/voices/clone", dependencies=[Depends(verify_token)])
    async def colab_clone_voice(
        file: UploadFile = File(...),
        voice_id: str = Query(...),
        transcript: str = Query(default=""),
        start_sec: float | None = Query(default=None),
        end_sec: float | None = Query(default=None),
    ) -> dict[str, Any]:
        data = await file.read()
        if len(data) > 50 * 1024 * 1024:
            raise HTTPException(status_code=413, detail="参考音频超过 50MB 上限")
        try:
            return await colab.clone_voice(
                voice_id=voice_id,
                filename=file.filename or "voice.mp3",
                raw_bytes=data,
                transcript=transcript,
                start_sec=start_sec,
                end_sec=end_sec,
            )
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except RuntimeError as exc:
            raise HTTPException(status_code=500, detail=str(exc)) from exc

    @app.get("/api/colab/voices/{voice_id}/audio", dependencies=[Depends(verify_token)])
    async def colab_voice_audio(voice_id: str) -> FileResponse:
        try:
            audio_path = await asyncio.to_thread(colab.get_custom_voice_audio_path, voice_id)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        if audio_path is None:
            raise HTTPException(status_code=404, detail=f"未找到音色音频：{voice_id}")
        media = "audio/wav" if audio_path.suffix.lower() == ".wav" else "audio/mpeg"
        return FileResponse(path=str(audio_path), media_type=media, filename=audio_path.name)

    @app.delete("/api/colab/voices/{voice_id}", dependencies=[Depends(verify_token)])
    async def colab_delete_voice(voice_id: str) -> dict[str, Any]:
        try:
            return await colab.delete_custom_voice(voice_id)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    # MARK: - 离线有声书工坊（批量合成 / 导入配音包 / 拉取时间轴与音频）

    @app.get("/api/projects/{project_id}/audiobook/status", dependencies=[Depends(verify_token)])
    async def audiobook_status(project_id: str) -> dict[str, Any]:
        try:
            return await asyncio.to_thread(audiobooks.get_project_status, project_id)
        except NovelStoreError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc

    @app.post("/api/projects/{project_id}/audiobook/generate", dependencies=[Depends(verify_token)])
    async def audiobook_generate(project_id: str, req: AudiobookGenerateReq) -> dict[str, Any]:
        try:
            job = await audiobooks.start_batch_generation(
                project_id=project_id,
                chapter_ids=req.chapter_ids,
                voice=req.voice,
                speed=req.speed,
                overwrite=req.overwrite,
                auto_start_colab=req.auto_start_colab,
                auto_shutdown_colab=req.auto_shutdown_colab,
            )
            return {"job": job}
        except NovelStoreError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @app.post("/api/projects/{project_id}/audiobook/cancel", dependencies=[Depends(verify_token)])
    async def audiobook_cancel(project_id: str) -> dict[str, Any]:
        return {"job": await audiobooks.cancel_job(project_id)}

    @app.post("/api/projects/{project_id}/audiobook/import", dependencies=[Depends(verify_token)])
    async def audiobook_import(
        project_id: str,
        file: UploadFile = File(...),
        chapter_id: str | None = Query(default=None),
        voice: str = Query(default="imported"),
    ) -> dict[str, Any]:
        data = await file.read()
        if len(data) > 500 * 1024 * 1024:
            raise HTTPException(status_code=413, detail="离线配音包超过 500MB 上限")
        try:
            return await asyncio.to_thread(
                audiobooks.import_audiobook_upload,
                project_id,
                file.filename or "audio.mp3",
                data,
                chapter_id,
                voice,
            )
        except NovelStoreError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @app.get("/api/projects/{project_id}/audiobook/chapter/manifest", dependencies=[Depends(verify_token)])
    async def audiobook_chapter_manifest(project_id: str, chapter_id: str = Query(...)) -> dict[str, Any]:
        manifest = await asyncio.to_thread(audiobooks.get_chapter_manifest, project_id, chapter_id)
        if manifest is None:
            raise HTTPException(status_code=404, detail="该章节暂无离线配音")
        return {"manifest": manifest}

    @app.get("/api/projects/{project_id}/audiobook/chapter/audio", dependencies=[Depends(verify_token)])
    async def audiobook_chapter_audio(project_id: str, chapter_id: str = Query(...)) -> FileResponse:
        audio_path = await asyncio.to_thread(audiobooks.get_chapter_audio_path, project_id, chapter_id)
        if audio_path is None:
            raise HTTPException(status_code=404, detail="该章节暂无离线音频文件")
        return FileResponse(path=str(audio_path), media_type="audio/mpeg", filename="audio.mp3")

    @app.delete("/api/projects/{project_id}/audiobook/chapter", dependencies=[Depends(verify_token)])
    async def audiobook_delete_chapter(project_id: str, chapter_id: str = Query(...)) -> dict[str, Any]:
        deleted = await asyncio.to_thread(audiobooks.delete_chapter_audio, project_id, chapter_id)
        return {"deleted": deleted}

    def _resolve_workspace_dirs(project_id: str) -> tuple[Path, Path]:
        """统一解析小说项目或 IGS 存档目录（igs:<session_id> 指向独立 igs/ 目录，与 novels/ 完全隔离）。"""
        if project_id.startswith("igs:"):
            sid = project_id[4:]
            try:
                sdir = igs_store.session_dir(sid)
            except IGSStoreError as exc:
                raise NovelStoreError(str(exc)) from exc
            meta_dir = sdir / ".novelagy"
            meta_dir.mkdir(parents=True, exist_ok=True)
            return sdir, meta_dir
        return store.get_project_dir(project_id), store.ensure_meta_dir(project_id)

    def _conv_store(project_id: str) -> ConversationStore:
        try:
            _, meta_dir = _resolve_workspace_dirs(project_id)
        except NovelStoreError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc
        return ConversationStore(meta_dir)

    @app.get("/api/projects/{project_id}/conversations", dependencies=[Depends(verify_token)])
    async def list_conversations(project_id: str) -> dict[str, Any]:
        cs = _conv_store(project_id)
        return {"conversations": cs.list_conversations()}

    @app.post("/api/projects/{project_id}/conversations", dependencies=[Depends(verify_token)])
    async def create_conversation(project_id: str, req: CreateConversationReq) -> dict[str, Any]:
        cs = _conv_store(project_id)
        conv = cs.create_conversation(req.title)
        return {"conversation": conv}

    @app.get("/api/projects/{project_id}/conversations/{conv_id}", dependencies=[Depends(verify_token)])
    async def get_conversation(project_id: str, conv_id: str) -> dict[str, Any]:
        cs = _conv_store(project_id)
        conv = cs.get_conversation(conv_id)
        if not conv:
            raise HTTPException(status_code=404, detail="对话不存在")
        live = live_snapshots.get(conv_id)
        return {"conversation": conv, "live": live}

    @app.get("/api/projects/{project_id}/conversations/{conv_id}/live", dependencies=[Depends(verify_token)])
    async def get_conversation_live(project_id: str, conv_id: str) -> dict[str, Any]:
        _ = _conv_store(project_id)
        return {"live": live_snapshots.get(conv_id)}

    @app.delete("/api/projects/{project_id}/conversations/{conv_id}", dependencies=[Depends(verify_token)])
    async def delete_conversation(project_id: str, conv_id: str) -> dict[str, Any]:
        cs = _conv_store(project_id)
        if not cs.delete_conversation(conv_id):
            raise HTTPException(status_code=404, detail="对话不存在")
        return {"deleted": True}

    @app.delete("/api/projects/{project_id}/conversations/{conv_id}/messages/{msg_id}", dependencies=[Depends(verify_token)])
    async def delete_message(project_id: str, conv_id: str, msg_id: str) -> dict[str, Any]:
        cs = _conv_store(project_id)
        if conv_id in active_tasks:
            await agent.cancel(conv_id)
        if not cs.delete_message(conv_id, msg_id):
            raise HTTPException(status_code=404, detail="消息不存在")
        return {"deleted": True}

    @app.post("/api/projects/{project_id}/attachments", dependencies=[Depends(verify_token)])
    async def upload_attachment(project_id: str, file: UploadFile = File(...)) -> dict[str, Any]:
        filename = file.filename or "attachment.bin"
        ext = Path(filename).suffix.lower()
        if ext not in cfg.allowed_upload_exts:
            raise HTTPException(status_code=400, detail=f"不支持的附件格式: {ext}")
        data = await file.read()
        if len(data) > 50 * 1024 * 1024:
            raise HTTPException(status_code=413, detail="单个附件不能超过 50MB")
        try:
            if project_id.startswith("igs:"):
                _, meta_dir = _resolve_workspace_dirs(project_id)
                att_dir = meta_dir / "attachments"
                att_dir.mkdir(parents=True, exist_ok=True)
                safe_name = f"{int(time.time())}_{Path(filename).name}"
                saved_path = att_dir / safe_name
                saved_path.write_bytes(data)
                extracted_files = []
            else:
                saved_path, extracted_files = store.save_attachment(project_id, filename, data)
        except NovelStoreError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc
        extracted_paths = [str(p) for p in extracted_files[:30]]
        return {
            "attachment": {
                "filename": saved_path.name,
                "original_name": filename,
                "path": str(saved_path),
                "size": len(data),
                "extracted_paths": extracted_paths,
            }
        }

    async def _run_chat_turn(ws: WebSocket, msg: dict[str, Any]) -> None:
        project_id = str(msg.get("project_id", ""))
        conv_id = str(msg.get("conversation_id", ""))
        user_text = str(msg.get("text", ""))
        model = str(msg.get("model") or cfg.default_model)
        effort = str(msg.get("effort") or cfg.default_effort)
        excerpt_context = msg.get("excerpt_context")
        attachment_paths = msg.get("attachment_paths") or []

        try:
            project_dir, meta_dir = _resolve_workspace_dirs(project_id)
            cs = ConversationStore(meta_dir)
        except NovelStoreError as exc:
            await hub.send_json(
                ws,
                {
                    "type": "chat.event",
                    "project_id": project_id,
                    "conversation_id": conv_id,
                    "event": "error",
                    "data": {"message": str(exc)},
                },
            )
            return

        conv = cs.get_conversation(conv_id)
        if not conv:
            conv = cs.create_conversation(user_text[:20] or "新对话")
            conv_id = conv["id"]

        user_msg_id = str(msg.get("client_message_id") or uuid.uuid4().hex[:10])
        assistant_msg_id = uuid.uuid4().hex[:10]
        display_attachments = msg.get("display_attachments") or [Path(p).name for p in attachment_paths]

        user_msg_record = {
            "id": user_msg_id,
            "role": "user",
            "text": user_text,
            "excerpt_context": excerpt_context,
            "attachment_paths": attachment_paths,
            "display_attachments": display_attachments,
            "timestamp": time.time(),
        }
        prior_messages = list(conv.get("messages", []))
        is_first_turn = len(prior_messages) == 0
        cs.append_message(conv_id, user_msg_record)

        if project_id.startswith("igs:"):
            igs_sid = project_id[4:]
            prompt = (
                f"你当前处于 NovelAGY 的 **IGS 沉浸式 Galgame 模式**，工作目录为独立剧本目录 `{project_dir}`（剧本名：《{igs_sid}》）。\n"
                f"- 世界观与角色设定存放在 `world/*.md`，历史演出楼层存放在 `story/*.md`。\n"
                f"- 如果用户要求推进剧情或撰写新一楼，请直接输出符合 IGS 标签规范的 Galgame 演出正文（如 `[location:]`、`[time:]`、`[speaker:]`、`[emotion:]` 等）；"
                f"如果用户在讨论设定或要求修改世界书，可按要求读写 `world/` 下的 Markdown 文件。\n\n"
                f"用户指令：\n{user_text}"
            )
            if attachment_paths:
                prompt += "\n\n附带参考文件：\n" + "\n".join(f"- {p}" for p in attachment_paths)
        else:
            prompt = build_novel_prompt(
                user_text=user_text,
                project_name=project_id,
                project_dir=project_dir,
                is_first_turn=is_first_turn,
                excerpt_context=excerpt_context,
                attachment_paths=attachment_paths,
            )
        recovery_prompt = (
            build_history_recovery_prompt(prompt, project_id, project_dir, prior_messages)
            if prior_messages
            else None
        )

        thought_buf: list[str] = []
        text_buf: list[str] = []
        tool_calls: list[dict[str, Any]] = []
        subagents: dict[str, dict[str, Any]] = {}

        live_snapshots[conv_id] = {
            "project_id": project_id,
            "conversation_id": conv_id,
            "assistant_message_id": assistant_msg_id,
            "thought": "",
            "text": "",
            "tool_calls": [],
            "subagents": [],
            "started_at": time.time(),
        }

        # 立即告知手机端后台任务已启动，避免冷启动期间误以为无响应
        await hub.broadcast(
            {
                "type": "chat.event",
                "project_id": project_id,
                "conversation_id": conv_id,
                "event": "status",
                "data": {"message": "正在唤醒本机 Antigravity...", "assistant_message_id": assistant_msg_id},
            }
        )

        try:
            chat_kwargs: dict[str, Any] = {
                "local_conv_id": conv_id,
                "prompt": prompt,
                "cwd": project_dir,
                "agy_conversation_id": conv.get("agy_conversation_id"),
                "model": model,
                "effort": effort,
            }
            if isinstance(agent, AgyAcpBackend):
                chat_kwargs["recovery_prompt"] = recovery_prompt
            async for ev in agent.stream_chat(**chat_kwargs):
                if ev.type == "thought_delta":
                    thought_buf.append(str(ev.data.get("text", "")))
                elif ev.type == "text_delta":
                    text_buf.append(str(ev.data.get("text", "")))
                elif ev.type == "tool_call":
                    tool_calls.append(ev.data)
                elif ev.type == "tool_result":
                    tid = str(ev.data.get("id") or "")
                    for tc in tool_calls:
                        if tid and tc.get("id") == tid:
                            tc["completed"] = True
                            tc["ok"] = bool(ev.data.get("ok", True))
                elif ev.type == "subagent_update":
                    sid = str(ev.data.get("id") or "")
                    if sid:
                        if "role" in ev.data:
                            subagents[sid] = {
                                "id": sid,
                                "role": ev.data.get("role", "子代理"),
                                "summary": ev.data.get("summary", ""),
                                "status": ev.data.get("status", "running"),
                            }
                        elif sid in subagents:
                            subagents[sid]["status"] = ev.data.get("status", "completed")
                        else:
                            # 普通 tool_call_update 也会发 subagent_update；仅匹配真实已注册的子代理
                            continue
                elif ev.type == "done":
                    new_agy_id = str(ev.data.get("agy_conversation_id") or "")
                    if new_agy_id:
                        cs.update_agy_id(conv_id, new_agy_id)
                elif ev.type == "error":
                    new_agy_id = str(ev.data.get("agy_conversation_id") or "")
                    if new_agy_id:
                        cs.update_agy_id(conv_id, new_agy_id)
                    if not text_buf:
                        text_buf.append(f"⚠️ {ev.data.get('message', '执行失败')}")

                if conv_id in live_snapshots:
                    live_snapshots[conv_id]["thought"] = "".join(thought_buf)
                    live_snapshots[conv_id]["text"] = "".join(text_buf)
                    live_snapshots[conv_id]["tool_calls"] = list(tool_calls)
                    live_snapshots[conv_id]["subagents"] = list(subagents.values())

                await hub.broadcast(
                    {
                        "type": "chat.event",
                        "project_id": project_id,
                        "conversation_id": conv_id,
                        "event": ev.type,
                        "data": ev.data,
                    },
                )
        finally:
            live_snapshots.pop(conv_id, None)
            if text_buf or thought_buf or tool_calls:
                cs.append_message(
                    conv_id,
                    {
                        "id": assistant_msg_id,
                        "role": "assistant",
                        "text": "".join(text_buf),
                        "thought": "".join(thought_buf),
                        "tool_calls": tool_calls,
                        "subagents": list(subagents.values()),
                        "timestamp": time.time(),
                    },
                )
            active_tasks.pop(conv_id, None)

    @app.websocket("/ws")
    async def websocket_endpoint(ws: WebSocket, token: str = Query(default="")) -> None:
        if token != cfg.pairing_token:
            await ws.close(code=4401)
            return
        await ws.accept()
        await hub.add(ws)
        try:
            while True:
                raw = await ws.receive_text()
                try:
                    msg = json.loads(raw)
                except json.JSONDecodeError:
                    continue
                mtype = msg.get("type")
                if mtype == "ping":
                    await hub.send_json(ws, {"type": "pong", "timestamp": time.time()})
                elif mtype == "chat.send":
                    conv_id = str(msg.get("conversation_id", ""))
                    if conv_id and conv_id in active_tasks:
                        await hub.send_json(
                            ws,
                            {
                                "type": "chat.event",
                                "project_id": msg.get("project_id", ""),
                                "conversation_id": conv_id,
                                "event": "error",
                                "data": {"message": "当前对话正在生成中，请先等待或停止生成"},
                            },
                        )
                        continue
                    task = asyncio.create_task(_run_chat_turn(ws, msg))
                    if conv_id:
                        active_tasks[conv_id] = task
                elif mtype == "chat.cancel":
                    conv_id = str(msg.get("conversation_id", ""))
                    if conv_id:
                        await agent.cancel(conv_id)
        except WebSocketDisconnect:
            pass
        finally:
            await hub.remove(ws)

    register_igs_routes(
        app,
        igs_store=igs_store,
        igs_updater=igs_updater,
        agent=agent,
        pairing_token=cfg.pairing_token,
        default_model=cfg.default_model,
        broadcast=hub.broadcast,
    )

    return app


def pick_available_port(host: str, preferred_port: int, max_tries: int = 20) -> int:
    """优先锁定首选端口（重启时短等最多 2.4s 释放），避免无故漂移导致二维码端口号变化。"""
    def _can_bind(port: int) -> bool:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            if os.name != "nt":
                s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            try:
                s.bind((host, port))
                return True
            except OSError:
                return False

    for _ in range(6):
        if _can_bind(preferred_port):
            return preferred_port
        time.sleep(0.4)

    for offset in range(1, max_tries):
        candidate = preferred_port + offset
        if _can_bind(candidate):
            return candidate
    return preferred_port


def main() -> None:
    _ensure_utf8_stdio()
    parser = argparse.ArgumentParser(description="NovelAGY 电脑端 Bridge 服务")
    parser.add_argument("--root", type=Path, default=None, help="小说根目录")
    parser.add_argument("--port", type=int, default=18765, help="监听端口")
    parser.add_argument("--public-url", type=str, default=None, help="公网访问地址（例如 https://1.2.3.4/novelagy）")
    parser.add_argument("--reset-token", action="store_true", help="重置配对 Token")
    parser.add_argument("--no-qr", action="store_true", help="跳过终端 ASCII 二维码打印（由插件界面展示）")
    args = parser.parse_args()

    token = load_or_create_token(reset=args.reset_token)
    base_cfg = ServerConfig()
    effective_public_url = args.public_url if args.public_url is not None else base_cfg.public_url
    actual_port = args.port if effective_public_url else pick_available_port(base_cfg.host, args.port)
    cfg = ServerConfig(
        novels_root=args.root or base_cfg.novels_root,
        port=actual_port,
        public_url=effective_public_url,
        pairing_token=token,
    )
    cfg.novels_root.mkdir(parents=True, exist_ok=True)
    if not args.no_qr:
        print_pairing_qr(cfg)
    app = create_app(cfg)
    uvicorn.run(app, host=cfg.host, port=cfg.port, log_level="info")


if __name__ == "__main__":
    main()
