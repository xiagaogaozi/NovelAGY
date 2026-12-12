"""NovelAGY 电脑端 Bridge 主服务：REST API + GZip 传输 + WebSocket 流式对话 + 局域网扫码启动。"""
from __future__ import annotations

import argparse, asyncio, io, ipaddress, json, os, shutil, socket, subprocess, sys, time, uuid
from contextlib import asynccontextmanager, suppress
from pathlib import Path
from typing import Any
from urllib.parse import urlparse

import psutil, qrcode, uvicorn
from fastapi import Depends, FastAPI, File, Header, HTTPException, Query, Request, UploadFile, WebSocket, WebSocketDisconnect
from fastapi.middleware.gzip import GZipMiddleware
from fastapi.responses import FileResponse, JSONResponse
from pydantic import BaseModel

from agent_backend import AgyAcpBackend, build_history_recovery_prompt, build_novel_prompt
from audiobook_manager import AudiobookManager
from colab_controller import ColabController
from config import PLUGIN_ROOT, ServerConfig, load_or_create_token, load_pairing_state, load_user_state, merge_save_user_state, save_pairing_state
from conversation_store import ConversationStore
from igs_host_api import register_igs_routes
from igs_store import IGSStore, IGSStoreError
from igs_updater import IGSUpdater
from novel_store import ChapterInfo, NovelStore, NovelStoreError, ProjectInfo
from tts_studio_web import create_tts_studio_app
from watcher import NovelFileWatcher

_VIRTUAL_IFACE_KW = ("meta", "clash", "mihomo", "sing-box", "tun", "tap", "tailscale", "radmin", "vethernet", "wsl", "hyper-v", "vmware", "virtualbox", "docker", "loopback", "bluetooth", "蓝牙")


class CreateProjectReq(BaseModel): name: str
class CreateConversationReq(BaseModel): title: str = "新对话"
class ReplaceExcerptReq(BaseModel): chapter_id: str; original_text: str; new_text: str; offset_hint: int | None = None
class SaveChapterReq(BaseModel): chapter_id: str; content: str
class ReplaceAllReq(BaseModel): find_text: str; replace_text: str
class ColabConfigUpdateReq(BaseModel): notebook_url: str | None = None; tts_base_url: str | None = None; tts_api_key: str | None = None; default_voice: str | None = None; keep_browser_alive: bool | None = None; auto_restart_on_reclaim: bool | None = None
class AudiobookGenerateReq(BaseModel): chapter_ids: list[str] | None = None; voice: str | None = None; speed: float = 1.0; overwrite: bool = False; auto_start_colab: bool = True; auto_shutdown_colab: bool = True
class BatchChaptersReq(BaseModel): chapter_ids: list[str]
class UserStatePatchReq(BaseModel): tts_config: dict[str, Any] | None = None; reader_theme: dict[str, Any] | None = None; reader_progress: dict[str, Any] | None = None; bookmarks: dict[str, Any] | None = None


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


def _proj_dict(p: ProjectInfo) -> dict[str, Any]:
    return {"id": p.id, "name": p.name, "chapter_count": p.chapter_count, "has_lore_dir": p.has_lore_dir, "has_style_dir": p.has_style_dir, "updated_at": p.updated_at}


def _ch_dict(c: ChapterInfo, content: str | None = None) -> dict[str, Any]:
    d: dict[str, Any] = {"id": c.id, "title": c.title, "rel_path": c.rel_path, "char_count": c.char_count, "updated_at": c.updated_at}
    if content is not None:
        d["content"] = content
    return d


def get_plugin_version_info() -> dict[str, Any]:
    version, manifest, is_git, commit = "0.0.0", PLUGIN_ROOT / "plugin.json", (PLUGIN_ROOT / ".git").exists(), ""
    with suppress(Exception):
        if manifest.is_file():
            version = str(json.loads(manifest.read_text(encoding="utf-8")).get("version") or version)
    if is_git:
        with suppress(Exception):
            res = subprocess.run(["git", "rev-parse", "--short", "HEAD"], cwd=str(PLUGIN_ROOT), capture_output=True, text=True, timeout=3)
            if res.returncode == 0:
                commit = res.stdout.strip()
    return {"version": version, "commit": commit, "is_git_repo": is_git}


def _perform_plugin_git_update() -> dict[str, Any]:
    before = get_plugin_version_info()
    base = {"ok": False, "updated": False, "restarting": False, "version": before["version"], "commit": before["commit"]}
    if not before["is_git_repo"]:
        return {**base, "message": "当前服务端不是 Git 仓库，无法自动拉取更新"}
    env = {**os.environ, "GODEBUG": os.environ.get("GODEBUG", "tlsmlkem=0")}
    try:
        fetch = subprocess.run(["git", "fetch", "--force", "--tags", "origin", "main"], cwd=str(PLUGIN_ROOT), env=env, capture_output=True, text=True, timeout=30)
        if fetch.returncode != 0:
            return {**base, "message": f"检查服务端更新失败：{(fetch.stderr or fetch.stdout or 'git fetch 失败').strip().splitlines()[-1][:160]}"}
        local_h = subprocess.run(["git", "rev-parse", "HEAD"], cwd=str(PLUGIN_ROOT), capture_output=True, text=True, timeout=5).stdout.strip()
        remote_h = subprocess.run(["git", "rev-parse", "origin/main"], cwd=str(PLUGIN_ROOT), capture_output=True, text=True, timeout=5).stdout.strip()
        if local_h and remote_h and local_h == remote_h:
            return {**base, "ok": True, "message": f"服务端已是最新（v{before['version']}）"}
        pull = subprocess.run(["git", "pull", "--ff-only", "origin", "main"], cwd=str(PLUGIN_ROOT), env=env, capture_output=True, text=True, timeout=45)
        if pull.returncode != 0:
            return {**base, "message": f"拉取服务端更新失败：{(pull.stderr or pull.stdout or 'git pull 失败').strip().splitlines()[-1][:160]}"}
        after = get_plugin_version_info()
        return {"ok": True, "updated": True, "restarting": False, "previous_version": before["version"], "previous_commit": before["commit"], "version": after["version"], "commit": after["commit"], "message": f"服务端已更新至 v{after['version']} ({after['commit']})"}
    except Exception as exc:
        return {**base, "message": f"更新异常：{exc}"}


def get_lan_ip(preferred_ip: str = "") -> str:
    """探测本机真实局域网 IPv4 地址（排除虚拟网卡并优先沿用固化 IP）。"""
    cands, valid = [], set()
    for iface, addrs in psutil.net_if_addrs().items():
        low = iface.lower()
        if any(k in low for k in _VIRTUAL_IFACE_KW):
            continue
        for addr in addrs:
            if addr.family != socket.AF_INET:
                continue
            ip = addr.address
            with suppress(ValueError):
                obj = ipaddress.IPv4Address(ip)
                if obj.is_loopback or obj.is_link_local or ip.startswith("198.18."):
                    continue
                valid.add(ip)
                pri = (0 if ip.startswith("192.168.") else (1 if ip.startswith("10.") else (2 if obj.is_private else 3))) - int(any(k in low for k in ("wlan", "wi-fi", "以太网")))
                cands.append((pri, ip))
    if preferred_ip and preferred_ip in valid:
        return preferred_ip
    if cands:
        return sorted(cands)[0][1]
    with suppress(OSError):
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("8.8.8.8", 80))
            if (ip := s.getsockname()[0]) and not ip.startswith(("127.", "198.18.")):
                return ip
    return "127.0.0.1"


def build_pairing_info(config: ServerConfig, advertise_ip: str | None = None) -> tuple[dict[str, Any], str]:
    if pub := (config.public_url or "").strip().rstrip("/"):
        p = urlparse(pub)
        scheme = (p.scheme or "https").lower()
        host, def_p = p.hostname or advertise_ip or get_lan_ip(), (443 if scheme == "https" else 80)
        port, bp = p.port or def_p, p.path.rstrip("/")
        info: dict[str, Any] = {"scheme": scheme, "host": host, "port": port, "token": config.pairing_token, "name": socket.gethostname(), **({"base_path": bp} if bp else {})}
        return info, f"{scheme}://{host}{'' if port == def_p else f':{port}'}{bp}"

    ip = advertise_ip or get_lan_ip(preferred_ip=str(load_pairing_state().get("lan_ip") or ""))
    if ip and ip != "127.0.0.1":
        save_pairing_state({"lan_ip": ip, "port": config.port})
    return {"scheme": "http", "host": ip, "port": config.port, "token": config.pairing_token, "name": socket.gethostname()}, f"http://{ip}:{config.port}"


def build_pairing_qr_svg(config: ServerConfig) -> tuple[str, dict[str, Any]]:
    import qrcode.image.svg

    info, buf = build_pairing_info(config)[0], io.BytesIO()
    qrcode.make(json.dumps(info, ensure_ascii=False), image_factory=qrcode.image.svg.SvgPathImage, box_size=10, border=2).save(buf)
    return buf.getvalue().decode("utf-8"), info


def print_pairing_qr(config: ServerConfig, advertise_ip: str | None = None) -> None:
    info, url = build_pairing_info(config, advertise_ip=advertise_ip)
    qr = qrcode.QRCode(border=1)
    qr.add_data(json.dumps(info, ensure_ascii=False))
    qr.make(fit=True)
    try:
        print(f"\n{'=' * 54}\n  NovelAGY Bridge 已就绪 — 请用 iPhone App 扫码连接\n{'=' * 54}")
        qr.print_ascii(invert=True)
        print(f"连接地址   : {url}\n配对 Token : {config.pairing_token}\n小说根目录 : {config.novels_root}\n{'=' * 54}\n")
    except UnicodeEncodeError:
        print(f"NovelAGY Bridge ready at {url}")


def create_app(config: ServerConfig | None = None, backend: Any | None = None) -> FastAPI:
    cfg = config or ServerConfig()
    store, igs_store, igs_updater = NovelStore(cfg.novels_root, cfg.ignored_dirs), IGSStore(cfg.igs_root), IGSUpdater(cfg.igs_root, cfg.igs_upstream_repo)
    agent, hub = backend or AgyAcpBackend(cfg.agy_bin, default_cwd=cfg.novels_root), ConnectionHub()
    colab = ColabController(Path(__file__).resolve().parent / ".colab_config.json")
    audiobooks = AudiobookManager(store=store, colab=colab, broadcast=hub.broadcast)
    active_tasks: dict[str, asyncio.Task[Any]] = {}
    live_snapshots: dict[str, dict[str, Any]] = {}

    def verify_token(authorization: str | None = Header(default=None), token: str | None = Query(default=None)) -> None:
        supplied = authorization[7:].strip() if (authorization and authorization.lower().startswith("bearer ")) else (token or "")
        if supplied != cfg.pairing_token:
            raise HTTPException(status_code=401, detail="无效的配对 Token")

    def _require_localhost(request: Request, allow_testclient: bool = False) -> None:
        allowed = {"127.0.0.1", "::1", "localhost"} | ({"testclient", ""} if allow_testclient else set())
        if (request.client.host if request.client else "") not in allowed:
            raise HTTPException(status_code=403, detail="仅限本机访问")

    def _schedule_exit(code: int, delay: float) -> None:
        async def _exit() -> None:
            await asyncio.sleep(delay)
            try:
                if hasattr(agent, "stop"):
                    await agent.stop()
            finally:
                os._exit(code)
        asyncio.create_task(_exit())

    def _or_404(val: Any, detail: str) -> Any:
        if val is None or val is False:
            raise HTTPException(status_code=404, detail=detail)
        return val

    @asynccontextmanager
    async def lifespan(_app: FastAPI):
        loop = asyncio.get_running_loop()

        async def on_chapter_changed(project_id: str, chapter_id: str) -> None:
            store.invalidate_chapter_cache(project_id)
            await hub.broadcast({"type": "chapter.updated", "project_id": project_id, "chapter_id": chapter_id, "timestamp": time.time()})

        watcher = NovelFileWatcher(cfg.novels_root, cfg.ignored_dirs, loop, on_chapter_changed)
        watcher.start()
        warmup_task = asyncio.create_task(agent.list_models(force_refresh=True))

        studio_server, studio_task = None, None
        if (sp := (os.environ.get("NOVELAGY_TTS_STUDIO_PORT") or "").strip()).isdigit() and int(sp) > 0:
            studio_server = uvicorn.Server(uvicorn.Config(create_tts_studio_app(colab), host="127.0.0.1", port=int(sp), log_level="warning"))
            studio_server.install_signal_handlers = lambda: None  # type: ignore[method-assign]
            studio_task = asyncio.create_task(studio_server.serve())
            print(f"[NovelAGY] 独立 TTS 音色工坊网关已监听 http://127.0.0.1:{sp}", flush=True)

        async def _auto_attach_keepalive() -> None:
            await asyncio.sleep(3.0)
            with suppress(Exception):
                if await colab.probe_tts_health(timeout=4.0) is not None:
                    res = await colab.ensure_keepalive_cell_attached()
                    if res.get("ok"):
                        print(f"[NovelAGY] 已自动附着到在线 Colab 三层保活 (ep={res.get('endpoint', '')}, kernel={res.get('kernel_id', '')[:8]})", flush=True)
                    else:
                        print(f"[NovelAGY] 自动附着 Colab 保活跳过: {res.get('reason')}", flush=True)
                elif not os.environ.get("PYTEST_CURRENT_TEST") and colab._can_auto_restart():
                    colab._schedule_auto_restart("服务启动自检发现离线", delay_sec=3.0)
            if not os.environ.get("PYTEST_CURRENT_TEST"):
                colab.start_auto_restart_monitor()

        attach_ka_task = asyncio.create_task(_auto_attach_keepalive())
        try:
            yield
        finally:
            attach_ka_task.cancel()
            warmup_task.cancel()
            if studio_server is not None:
                studio_server.should_exit = True
            if studio_task is not None:
                with suppress(Exception):
                    await asyncio.wait_for(studio_task, timeout=3.0)
                studio_task.cancel()
            watcher.stop()
            for t in list(active_tasks.values()):
                t.cancel()
            if hasattr(agent, "stop"):
                await agent.stop()
            if hasattr(colab, "aclose"):
                await colab.aclose()

    app = FastAPI(title="NovelAGY Bridge", version="2.0.1", lifespan=lifespan)
    app.add_middleware(GZipMiddleware, minimum_size=1024)

    @app.exception_handler(NovelStoreError)
    async def _handle_store_err(_req: Request, exc: NovelStoreError) -> JSONResponse:
        msg = str(exc)
        return JSONResponse(status_code=404 if ("不存在" in msg or "未找到" in msg) else (409 if "偏移" in msg or "多处相同" in msg else 400), content={"detail": msg})

    @app.exception_handler(ValueError)
    async def _handle_val_err(_req: Request, exc: ValueError) -> JSONResponse:
        return JSONResponse(status_code=400, content={"detail": str(exc)})

    auth = [Depends(verify_token)]

    # MARK: - 健康检查、热更新、模型与用户状态
    @app.get("/api/health", dependencies=auth)
    async def health() -> dict[str, Any]:
        ver = get_plugin_version_info()
        return {"status": "ok", "host_name": socket.gethostname(), "plugin_version": ver["version"], "git_commit": ver["commit"], "can_self_update": ver["is_git_repo"], "novels_root": str(cfg.novels_root), "agy_available": bool(shutil.which(cfg.agy_bin)), "active_tasks": len(active_tasks), "online_clients": len(hub._clients)}

    @app.post("/api/plugin/update", dependencies=auth)
    async def update_server_plugin() -> dict[str, Any]:
        res = await asyncio.to_thread(_perform_plugin_git_update)
        if res.get("updated"):
            if active_tasks:
                res["message"] = f"服务端代码已更新至 v{res.get('version', '')}，当前有生成任务进行中，待空闲重启后生效"
            else:
                res.update(restarting=True, message=f"服务端已更新至 v{res.get('version', '')}，正在平滑重启生效...")
                _schedule_exit(75, 0.35)
        return res

    @app.get("/api/local/pairing_info")
    async def local_pairing_info(request: Request) -> dict[str, Any]:
        _require_localhost(request, allow_testclient=True)
        svg_str, info = build_pairing_qr_svg(cfg)
        return {"status": "ok", "pid": os.getpid(), "pairing": info, "qr_svg": svg_str, "novels_root": str(cfg.novels_root), "active_tasks": len(active_tasks), "online_clients": len(hub._clients)}

    @app.post("/api/local/shutdown")
    async def local_shutdown(request: Request) -> dict[str, str]:
        _require_localhost(request)
        _schedule_exit(0, 0.15)
        return {"status": "stopping"}

    @app.get("/api/models", dependencies=auth)
    async def list_models(refresh: bool = Query(default=False)) -> dict[str, Any]:
        return {"models": await agent.list_models(force_refresh=refresh), "default_model": cfg.default_model}

    @app.get("/api/user_state", dependencies=auth)
    async def get_user_state() -> dict[str, Any]:
        return {"state": await asyncio.to_thread(load_user_state, cfg.user_state_file)}

    @app.put("/api/user_state", dependencies=auth)
    async def update_user_state(req: UserStatePatchReq) -> dict[str, Any]:
        return {"state": await asyncio.to_thread(merge_save_user_state, req.model_dump(exclude_none=True), cfg.user_state_file)}

    # MARK: - 书架、章节、搜索与导入
    @app.get("/api/projects", dependencies=auth)
    async def list_projects() -> dict[str, Any]:
        return {"projects": [_proj_dict(p) for p in await asyncio.to_thread(store.list_projects)]}

    @app.post("/api/projects", dependencies=auth)
    async def create_project(req: CreateProjectReq) -> dict[str, Any]:
        return {"project": _proj_dict(await asyncio.to_thread(store.create_project, req.name))}

    @app.post("/api/projects/import", dependencies=auth)
    async def import_book_project(file: UploadFile = File(...), name: str | None = Query(default=None)) -> dict[str, Any]:
        if len(data := await file.read()) > 80 * 1024 * 1024:
            raise HTTPException(status_code=413, detail="文件过大，单个小说文件上限为 80MB")
        p, count = await asyncio.to_thread(store.import_book, file.filename or "导入小说.txt", data, name)
        return {"project": _proj_dict(p), "imported_chapters": count}

    @app.delete("/api/projects/{project_id}", dependencies=auth)
    async def delete_project(project_id: str) -> dict[str, Any]:
        await asyncio.to_thread(store.delete_project, project_id)
        return {"deleted": True}

    @app.get("/api/projects/{project_id}/chapters", dependencies=auth)
    async def list_chapters(project_id: str, refresh: bool = Query(default=False)) -> dict[str, Any]:
        return {"chapters": [_ch_dict(c) for c in await asyncio.to_thread(store.list_chapters, project_id, refresh)]}

    @app.get("/api/projects/{project_id}/chapters/content", dependencies=auth)
    async def read_chapter(project_id: str, chapter_id: str = Query(...)) -> dict[str, Any]:
        return {"chapter": _ch_dict(*await asyncio.to_thread(store.read_chapter, project_id, chapter_id))}

    @app.post("/api/projects/{project_id}/chapters/batch", dependencies=auth)
    async def read_chapters_batch(project_id: str, req: BatchChaptersReq) -> dict[str, Any]:
        return {"chapters": [_ch_dict(i, c) for i, c in await asyncio.to_thread(store.read_chapters_batch, project_id, req.chapter_ids)]}

    @app.put("/api/projects/{project_id}/chapters/content", dependencies=auth)
    async def save_chapter(project_id: str, req: SaveChapterReq) -> dict[str, Any]:
        return {"chapter": _ch_dict(await asyncio.to_thread(store.write_chapter, project_id, req.chapter_id, req.content))}

    @app.patch("/api/projects/{project_id}/chapters/replace", dependencies=auth)
    async def replace_chapter_excerpt(project_id: str, req: ReplaceExcerptReq) -> dict[str, Any]:
        try:
            return {"chapter": _ch_dict(*await asyncio.to_thread(store.replace_excerpt, project_id, req.chapter_id, req.original_text, req.new_text, req.offset_hint))}
        except NovelStoreError as exc:
            raise HTTPException(status_code=409, detail=str(exc)) from exc

    @app.get("/api/projects/{project_id}/search", dependencies=auth)
    async def search_project(project_id: str, q: str = Query(default="")) -> dict[str, Any]:
        return {"results": await asyncio.to_thread(store.search_project, project_id, q)}

    @app.post("/api/projects/{project_id}/replace_all", dependencies=auth)
    async def replace_all_in_project(project_id: str, req: ReplaceAllReq) -> dict[str, Any]:
        summary = await asyncio.to_thread(store.replace_all_in_project, project_id, req.find_text, req.replace_text)
        if modified := summary["modified_chapters"]:
            await hub.broadcast({"type": "chapter.updated", "project_id": project_id, "chapter_id": modified[0], "timestamp": time.time()})
        return summary

    # MARK: - Colab 远程控制、音色工坊与离线有声书
    @app.get("/api/colab/status", dependencies=auth)
    async def colab_status() -> dict[str, Any]: return await colab.get_status()

    @app.post("/api/colab/config", dependencies=auth)
    async def colab_update_config(req: ColabConfigUpdateReq) -> dict[str, Any]: return {"config": colab.update_config(req.model_dump()), "status": await colab.get_status()}

    @app.post("/api/colab/start", dependencies=auth)
    async def colab_start() -> dict[str, Any]: return await colab.start_colab(wait_ready=False)

    @app.post("/api/colab/shutdown", dependencies=auth)
    async def colab_shutdown() -> dict[str, Any]: return await colab.shutdown_colab()

    @app.post("/api/colab/quota", dependencies=auth)
    async def colab_refresh_quota() -> dict[str, Any]: return await colab.refresh_quota()

    @app.post("/api/colab/vnc/start", dependencies=auth)
    async def colab_vnc_start() -> dict[str, Any]: return await asyncio.to_thread(colab.start_login_vnc)

    @app.post("/api/colab/vnc/stop", dependencies=auth)
    async def colab_vnc_stop() -> dict[str, Any]: return await asyncio.to_thread(colab.stop_login_vnc)

    @app.get("/api/colab/voices", dependencies=auth)
    async def colab_list_voices(sync: bool = Query(default=False)) -> dict[str, Any]:
        synced = False
        if sync:
            with suppress(Exception):
                if await colab.probe_tts_health(timeout=3.0) is not None:
                    synced = await colab.backup_voice_state_from_colab()
        return {"voices": await asyncio.to_thread(colab.list_custom_voices), "synced_from_colab": synced}

    @app.post("/api/colab/voices/clone", dependencies=auth)
    async def colab_clone_voice(file: UploadFile = File(...), voice_id: str = Query(...), transcript: str = Query(default=""), start_sec: float | None = Query(default=None), end_sec: float | None = Query(default=None)) -> dict[str, Any]:
        if len(data := await file.read()) > 50 * 1024 * 1024:
            raise HTTPException(status_code=413, detail="参考音频超过 50MB 上限")
        try:
            return await colab.clone_voice(voice_id=voice_id, filename=file.filename or "voice.mp3", raw_bytes=data, transcript=transcript, start_sec=start_sec, end_sec=end_sec)
        except RuntimeError as exc:
            raise HTTPException(status_code=500, detail=str(exc)) from exc

    @app.get("/api/colab/voices/{voice_id}/audio", dependencies=auth)
    async def colab_voice_audio(voice_id: str) -> FileResponse:
        ap = _or_404(await asyncio.to_thread(colab.get_custom_voice_audio_path, voice_id), f"未找到音色音频：{voice_id}")
        return FileResponse(path=str(ap), media_type="audio/wav" if ap.suffix.lower() == ".wav" else "audio/mpeg", filename=ap.name)

    @app.delete("/api/colab/voices/{voice_id}", dependencies=auth)
    async def colab_delete_voice(voice_id: str) -> dict[str, Any]: return await colab.delete_custom_voice(voice_id)

    @app.get("/api/projects/{project_id}/audiobook/status", dependencies=auth)
    async def audiobook_status(project_id: str) -> dict[str, Any]: return await asyncio.to_thread(audiobooks.get_project_status, project_id)

    @app.post("/api/projects/{project_id}/audiobook/generate", dependencies=auth)
    async def audiobook_generate(project_id: str, req: AudiobookGenerateReq) -> dict[str, Any]:
        return {"job": await audiobooks.start_batch_generation(project_id, req.chapter_ids, req.voice, req.speed, req.overwrite, req.auto_start_colab, req.auto_shutdown_colab)}

    @app.post("/api/projects/{project_id}/audiobook/cancel", dependencies=auth)
    async def audiobook_cancel(project_id: str) -> dict[str, Any]: return {"job": await audiobooks.cancel_job(project_id)}

    @app.post("/api/projects/{project_id}/audiobook/import", dependencies=auth)
    async def audiobook_import(project_id: str, file: UploadFile = File(...), chapter_id: str | None = Query(default=None), voice: str = Query(default="imported")) -> dict[str, Any]:
        if len(data := await file.read()) > 500 * 1024 * 1024:
            raise HTTPException(status_code=413, detail="离线配音包超过 500MB 上限")
        return await asyncio.to_thread(audiobooks.import_audiobook_upload, project_id, file.filename or "audio.mp3", data, chapter_id, voice)

    @app.get("/api/projects/{project_id}/audiobook/chapter/manifest", dependencies=auth)
    async def audiobook_chapter_manifest(project_id: str, chapter_id: str = Query(...)) -> dict[str, Any]:
        return {"manifest": _or_404(await asyncio.to_thread(audiobooks.get_chapter_manifest, project_id, chapter_id), "该章节暂无离线配音")}

    @app.get("/api/projects/{project_id}/audiobook/chapter/audio", dependencies=auth)
    async def audiobook_chapter_audio(project_id: str, chapter_id: str = Query(...)) -> FileResponse:
        ap = _or_404(await asyncio.to_thread(audiobooks.get_chapter_audio_path, project_id, chapter_id), "该章节暂无离线音频文件")
        return FileResponse(path=str(ap), media_type="audio/mpeg", filename="audio.mp3")

    @app.delete("/api/projects/{project_id}/audiobook/chapter", dependencies=auth)
    async def audiobook_delete_chapter(project_id: str, chapter_id: str = Query(...)) -> dict[str, Any]:
        return {"deleted": await asyncio.to_thread(audiobooks.delete_chapter_audio, project_id, chapter_id)}

    # MARK: - 对话、附件与 WebSocket 流式聊天
    def _resolve_workspace_dirs(project_id: str) -> tuple[Path, Path]:
        if project_id.startswith("igs:"):
            try:
                sdir = igs_store.session_dir(project_id[4:])
            except IGSStoreError as exc:
                raise NovelStoreError(str(exc)) from exc
            (meta := sdir / ".novelagy").mkdir(parents=True, exist_ok=True)
            return sdir, meta
        return store.get_project_dir(project_id), store.ensure_meta_dir(project_id)

    _conv_store = lambda pid: ConversationStore(_resolve_workspace_dirs(pid)[1])

    @app.get("/api/projects/{project_id}/conversations", dependencies=auth)
    async def list_conversations(project_id: str) -> dict[str, Any]: return {"conversations": _conv_store(project_id).list_conversations()}

    @app.post("/api/projects/{project_id}/conversations", dependencies=auth)
    async def create_conversation(project_id: str, req: CreateConversationReq) -> dict[str, Any]: return {"conversation": _conv_store(project_id).create_conversation(req.title)}

    @app.get("/api/projects/{project_id}/conversations/{conv_id}", dependencies=auth)
    async def get_conversation(project_id: str, conv_id: str) -> dict[str, Any]:
        return {"conversation": _or_404(_conv_store(project_id).get_conversation(conv_id), "对话不存在"), "live": live_snapshots.get(conv_id)}

    @app.get("/api/projects/{project_id}/conversations/{conv_id}/live", dependencies=auth)
    async def get_conversation_live(project_id: str, conv_id: str) -> dict[str, Any]:
        _ = _conv_store(project_id)
        return {"live": live_snapshots.get(conv_id)}

    @app.delete("/api/projects/{project_id}/conversations/{conv_id}", dependencies=auth)
    async def delete_conversation(project_id: str, conv_id: str) -> dict[str, Any]:
        _or_404(_conv_store(project_id).delete_conversation(conv_id), "对话不存在")
        return {"deleted": True}

    @app.delete("/api/projects/{project_id}/conversations/{conv_id}/messages/{msg_id}", dependencies=auth)
    async def delete_message(project_id: str, conv_id: str, msg_id: str) -> dict[str, Any]:
        if conv_id in active_tasks:
            await agent.cancel(conv_id)
        _or_404(_conv_store(project_id).delete_message(conv_id, msg_id), "消息不存在")
        return {"deleted": True}

    @app.post("/api/projects/{project_id}/attachments", dependencies=auth)
    async def upload_attachment(project_id: str, file: UploadFile = File(...)) -> dict[str, Any]:
        filename = file.filename or "attachment.bin"
        if (ext := Path(filename).suffix.lower()) not in cfg.allowed_upload_exts:
            raise HTTPException(status_code=400, detail=f"不支持的附件格式: {ext}")
        if len(data := await file.read()) > 50 * 1024 * 1024:
            raise HTTPException(status_code=413, detail="单个附件不能超过 50MB")
        if project_id.startswith("igs:"):
            (att_dir := _resolve_workspace_dirs(project_id)[1] / "attachments").mkdir(parents=True, exist_ok=True)
            saved_path, extracted = att_dir / f"{int(time.time())}_{Path(filename).name}", []
            saved_path.write_bytes(data)
        else:
            saved_path, extracted = store.save_attachment(project_id, filename, data)
        return {"attachment": {"filename": saved_path.name, "original_name": filename, "path": str(saved_path), "size": len(data), "extracted_paths": [str(p) for p in extracted[:30]]}}

    async def _run_chat_turn(ws: WebSocket, msg: dict[str, Any]) -> None:
        project_id, conv_id, user_text = str(msg.get("project_id", "")), str(msg.get("conversation_id", "")), str(msg.get("text", ""))
        model, effort, excerpt_ctx, att_paths = str(msg.get("model") or cfg.default_model), str(msg.get("effort") or cfg.default_effort), msg.get("excerpt_context"), msg.get("attachment_paths") or []
        try:
            project_dir, meta_dir = _resolve_workspace_dirs(project_id)
            cs = ConversationStore(meta_dir)
        except NovelStoreError as exc:
            return await hub.send_json(ws, {"type": "chat.event", "project_id": project_id, "conversation_id": conv_id, "event": "error", "data": {"message": str(exc)}})

        conv = cs.get_conversation(conv_id) or cs.create_conversation(user_text[:20] or "新对话")
        conv_id, assistant_msg_id, prior = conv["id"], uuid.uuid4().hex[:10], list(conv.get("messages", []))
        cs.append_message(conv_id, {"id": str(msg.get("client_message_id") or uuid.uuid4().hex[:10]), "role": "user", "text": user_text, "excerpt_context": excerpt_ctx, "attachment_paths": att_paths, "display_attachments": msg.get("display_attachments") or [Path(p).name for p in att_paths], "timestamp": time.time()})

        if project_id.startswith("igs:"):
            prompt = f"你当前处于 NovelAGY 的 **IGS 沉浸式 Galgame 模式**，工作目录为独立剧本目录 `{project_dir}`（剧本名：《{project_id[4:]}》）。\n- 世界观与角色设定存放在 `world/*.md`，历史演出楼层存放在 `story/*.md`。\n- 如果用户要求推进剧情或撰写新一楼，请直接输出符合 IGS 标签规范的 Galgame 演出正文；若讨论设定可按要求读写 `world/` 下的 Markdown 文件。\n\n用户指令：\n{user_text}"
            if att_paths:
                prompt += "\n\n附带参考文件：\n" + "\n".join(f"- {p}" for p in att_paths)
        else:
            prompt = build_novel_prompt(user_text, project_id, project_dir, len(prior) == 0, excerpt_ctx, att_paths)
        recovery_prompt = build_history_recovery_prompt(prompt, project_id, project_dir, prior) if prior else None

        thought_buf, text_buf, tool_calls, subagents = [], [], [], {}
        live_snapshots[conv_id] = {"project_id": project_id, "conversation_id": conv_id, "assistant_message_id": assistant_msg_id, "thought": "", "text": "", "tool_calls": [], "subagents": [], "started_at": time.time()}
        await hub.broadcast({"type": "chat.event", "project_id": project_id, "conversation_id": conv_id, "event": "status", "data": {"message": "正在唤醒本机 Antigravity...", "assistant_message_id": assistant_msg_id}})

        try:
            kwargs: dict[str, Any] = {"local_conv_id": conv_id, "prompt": prompt, "cwd": project_dir, "agy_conversation_id": conv.get("agy_conversation_id"), "model": model, "effort": effort, **({"recovery_prompt": recovery_prompt} if isinstance(agent, AgyAcpBackend) else {})}
            async for ev in agent.stream_chat(**kwargs):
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
                            tc["completed"], tc["ok"] = True, bool(ev.data.get("ok", True))
                elif ev.type == "subagent_update":
                    if not (sid := str(ev.data.get("id") or "")):
                        continue
                    if "role" in ev.data:
                        subagents[sid] = {"id": sid, "role": ev.data.get("role", "子代理"), "summary": ev.data.get("summary", ""), "status": ev.data.get("status", "running")}
                    elif sid in subagents:
                        subagents[sid]["status"] = ev.data.get("status", "completed")
                    else:
                        continue
                elif ev.type in ("done", "error"):
                    if new_id := str(ev.data.get("agy_conversation_id") or ""):
                        cs.update_agy_id(conv_id, new_id)
                    if ev.type == "error" and not text_buf:
                        text_buf.append(f"⚠️ {ev.data.get('message', '执行失败')}")
                if snap := live_snapshots.get(conv_id):
                    snap.update(thought="".join(thought_buf), text="".join(text_buf), tool_calls=list(tool_calls), subagents=list(subagents.values()))
                await hub.broadcast({"type": "chat.event", "project_id": project_id, "conversation_id": conv_id, "event": ev.type, "data": ev.data})
        finally:
            live_snapshots.pop(conv_id, None)
            if text_buf or thought_buf or tool_calls:
                cs.append_message(conv_id, {"id": assistant_msg_id, "role": "assistant", "text": "".join(text_buf), "thought": "".join(thought_buf), "tool_calls": tool_calls, "subagents": list(subagents.values()), "timestamp": time.time()})
            active_tasks.pop(conv_id, None)

    @app.websocket("/ws")
    async def websocket_endpoint(ws: WebSocket, token: str = Query(default="")) -> None:
        if token != cfg.pairing_token:
            return await ws.close(code=4401)
        await ws.accept()
        await hub.add(ws)
        try:
            while True:
                try:
                    msg = json.loads(await ws.receive_text())
                except json.JSONDecodeError:
                    continue
                mtype, conv_id = msg.get("type"), str(msg.get("conversation_id", ""))
                if mtype == "ping":
                    await hub.send_json(ws, {"type": "pong", "timestamp": time.time()})
                elif mtype == "chat.send":
                    if conv_id and conv_id in active_tasks:
                        await hub.send_json(ws, {"type": "chat.event", "project_id": msg.get("project_id", ""), "conversation_id": conv_id, "event": "error", "data": {"message": "当前对话正在生成中，请先等待或停止生成"}})
                        continue
                    task = asyncio.create_task(_run_chat_turn(ws, msg))
                    if conv_id:
                        active_tasks[conv_id] = task
                elif mtype == "chat.cancel" and conv_id:
                    await agent.cancel(conv_id)
        except WebSocketDisconnect:
            pass
        finally:
            await hub.remove(ws)

    register_igs_routes(app, igs_store=igs_store, igs_updater=igs_updater, agent=agent, pairing_token=cfg.pairing_token, default_model=cfg.default_model, broadcast=hub.broadcast)
    return app


def pick_available_port(host: str, preferred_port: int, max_tries: int = 20) -> int:
    def _can_bind(port: int) -> bool:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            if os.name != "nt":
                s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            with suppress(OSError):
                s.bind((host, port))
                return True
        return False

    for _ in range(6):
        if _can_bind(preferred_port):
            return preferred_port
        time.sleep(0.4)
    return next((preferred_port + i for i in range(1, max_tries) if _can_bind(preferred_port + i)), preferred_port)


def main() -> None:
    for stream in (sys.stdout, sys.stderr):
        if callable(reconf := getattr(stream, "reconfigure", None)):
            with suppress(Exception):
                reconf(encoding="utf-8", errors="replace")
    parser = argparse.ArgumentParser(description="NovelAGY 电脑端 Bridge 服务")
    parser.add_argument("--root", type=Path, default=None)
    parser.add_argument("--port", type=int, default=18765)
    parser.add_argument("--public-url", type=str, default=None)
    parser.add_argument("--reset-token", action="store_true")
    parser.add_argument("--no-qr", action="store_true")
    args = parser.parse_args()

    token, base_cfg = load_or_create_token(reset=args.reset_token), ServerConfig()
    pub_url = args.public_url if args.public_url is not None else base_cfg.public_url
    cfg = ServerConfig(novels_root=args.root or base_cfg.novels_root, port=args.port if pub_url else pick_available_port(base_cfg.host, args.port), public_url=pub_url, pairing_token=token)
    cfg.novels_root.mkdir(parents=True, exist_ok=True)
    if not args.no_qr:
        print_pairing_qr(cfg)
    uvicorn.run(create_app(cfg), host=cfg.host, port=cfg.port, log_level="info")


if __name__ == "__main__":
    main()
