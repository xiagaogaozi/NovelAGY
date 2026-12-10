"""IGS（Immersive Galgame System）宿主兼容 API 与 Antigravity ACP 桥接路由。"""
from __future__ import annotations

import asyncio, base64, hmac, ipaddress, json, mimetypes, socket, time
from contextlib import suppress
from pathlib import Path
from typing import Any, Callable
from urllib.parse import urlparse

import httpx
from fastapi import Depends, FastAPI, File, HTTPException, Query, Request, UploadFile
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, Response, StreamingResponse
from pydantic import BaseModel

from agent_backend import AgyAcpBackend
from igs_store import IGSStore, IGSStoreError
from igs_updater import IGSUpdater

SHIM_JS_PATH = Path(__file__).resolve().parent / "igs_host_shim.js"
COOKIE_NAME = "novelagy_igs_token"
_TRANSPARENT_1X1_PNG = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=")


class CreateIGSSessionReq(BaseModel): name: str; character_name: str = ""; user_name: str = "User"; description: str = ""; first_message: str = ""; world_notes: str = ""
class SaveIGSChatReq(BaseModel): chat: list[dict[str, Any]]
class SaveIGSMetadataReq(BaseModel): metadata: dict[str, Any]
class SaveIGSWorldReq(BaseModel): filename: str; content: str
class GenerateIGSReq(BaseModel): user_text: str = ""; mode: str = "normal"; model: str = ""; injected_prompts: list[dict[str, Any]] = []; extra_system: list[str] = []
class SyncIGSReq(BaseModel): ref: str = "main"
class AppendIGSTurnReq(BaseModel): user_text: str = ""; assistant_text: str = ""


def build_igs_acp_prompt(session_name: str, card: dict[str, Any], world_files: list[dict[str, Any]], chat: list[dict[str, Any]], user_text: str, mode: str, injected_prompts: list[dict[str, Any]], extra_system: list[str]) -> str:
    """将 IGS 规则提示词、世界书与近期对话组装为直出 Galgame 演出的 ACP 提示词。"""
    char_name, user_name = str(card.get("character_name") or card.get("name") or session_name), str(card.get("user_name") or "User")
    parts = [
        f"你当前处于 **NovelAGY · IGS 沉浸式 Galgame 演出模式**，正在演绎剧本《{session_name}》（主角色：{char_name}，玩家：{user_name}）。",
        "【输出硬性规范】\n1. 直接输出本回合完整的 Galgame 剧情与演出标签正文，不要输出任何客套、解释、总结或代码说明。\n"
        "2. 严格遵守下方 IGS 系统注入的所有格式标签（如 `[location:]`、`[time:]`、`[speaker:]`、`[emotion:]`、`<origin>`、选项标签等）。\n"
        "3. 不要擅自修改 `story/` 或 `.igs/` 下的文件（系统会自动落盘并驱动 IGS 渲染）；如需查阅详细设定可读取 `world/`。",
    ]
    if card.get("description"):
        parts.append(f"【角色设定】\n{str(card['description'])[:4000]}")
    if world_files:
        parts.append("【世界书参考】\n" + "\n\n".join(f"### {w['title']}\n{str(w['content'])[:2500]}" for w in world_files[:12]))
    if inj := [str(p.get("content") or "").strip() for p in injected_prompts if str(p.get("content") or "").strip()] + [str(s).strip() for s in extra_system if str(s or "").strip()]:
        parts.append("【IGS 系统实时注入指令（请严格遵循）】\n" + "\n\n---\n\n".join(inj))
    if recent := [m for m in chat[-10:] if str(m.get("mes") or "").strip()]:
        parts.append("【近期剧情回顾】\n" + "\n\n".join(f"[{user_name if m.get('is_user') else str(m.get('name') or char_name)}]:\n{str(m.get('mes') or '')[:1800]}" for m in recent))
    if mode in ("swipe", "regenerate"):
        parts.append("【本轮任务】请基于上文重新演绎一个不同角度/细节的新版本回复，直接输出正文。")
    elif mode == "continue":
        parts.append("【本轮任务】请自然衔接上文继续推进剧情，直接输出正文。")
    else:
        parts.append(f"【玩家本轮输入（{user_name}）】\n{user_text}\n\n请直接输出本回合演出正文：")
    return "\n\n".join(parts)


def _is_safe_proxy_target(url: str) -> bool:
    """防 SSRF：仅允许 http/https 公网地址，禁止私网/回环/链路本地 IP。"""
    def _blocked(ip_s: str) -> bool:
        ip = ipaddress.ip_address(ip_s)
        return ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_reserved

    with suppress(Exception):
        parsed = urlparse(url)
        host = (parsed.hostname or "").strip().lower()
        if parsed.scheme not in ("http", "https") or not host or host in ("localhost", "127.0.0.1", "::1", "0.0.0.0"):
            return False
        try:
            return not _blocked(host)
        except ValueError:
            with suppress(Exception):
                return not any(_blocked(info[4][0]) for info in socket.getaddrinfo(host, None))
            return True
    return False


def _parse_headers_text(raw: Any) -> dict[str, str]:
    return {k.strip(): v.strip() for ln in (raw.splitlines() if isinstance(raw, str) else ()) if ":" in ln for k, v in (ln.split(":", 1),)}


def _chat_entry(name: str, is_user: bool, text: str, ts_ms: int) -> dict[str, Any]:
    return {"name": name, "is_user": is_user, "is_system": False, "send_date": ts_ms, "mes": text, "swipe_id": 0, "swipes": [text], "swipe_info": [{}], "extra": {}}


def register_igs_routes(app: FastAPI, *, igs_store: IGSStore, igs_updater: IGSUpdater, agent: Any, pairing_token: str, default_model: str, broadcast: Callable[[dict[str, Any]], Any]) -> None:
    """将 IGS 宿主壳、存储与 SillyTavern 兼容路由注册到 NovelAGY 主应用。"""
    active_aborts: dict[str, asyncio.Event] = {}
    http_holder: dict[str, Any] = {"client": None, "loop": None}

    def _http() -> httpx.AsyncClient:
        loop, c = asyncio.get_running_loop(), http_holder["client"]
        if c is None or c.is_closed or http_holder["loop"] is not loop:
            c = httpx.AsyncClient(follow_redirects=True, timeout=httpx.Timeout(connect=15.0, read=120.0, write=30.0, pool=15.0), limits=httpx.Limits(max_connections=24, max_keepalive_connections=12))
            http_holder.update(client=c, loop=loop)
        return c

    def _extract_token(request: Request, query_token: str | None = None) -> str:
        auth = request.headers.get("authorization") or ""
        return auth[7:].strip() if auth.lower().startswith("bearer ") else (query_token or request.cookies.get(COOKIE_NAME) or "").strip()

    async def verify_auth(request: Request, token: str | None = Query(default=None)) -> None:
        if not (sup := _extract_token(request, token)) or not hmac.compare_digest(sup, pairing_token):
            raise HTTPException(status_code=401, detail="无效的配对 Token")

    @app.exception_handler(IGSStoreError)
    async def _igs_err(_req: Request, exc: IGSStoreError) -> JSONResponse:
        return JSONResponse(status_code=404 if "不存在" in str(exc) else 400, content={"detail": str(exc)})

    auth_dep = [Depends(verify_auth)]

    # MARK: - 1. 产物同步与存档 CRUD
    @app.get("/api/igs/version", dependencies=auth_dep)
    async def igs_version_status() -> dict[str, Any]: return igs_updater.get_status()

    @app.post("/api/igs/sync", dependencies=auth_dep)
    async def igs_sync_upstream(req: SyncIGSReq | None = None) -> dict[str, Any]:
        try:
            return await igs_updater.sync_from_upstream(ref=(req.ref if req else "main") or "main")
        except Exception as exc:
            raise HTTPException(status_code=500, detail=f"同步 IGS 失败：{exc}") from exc

    @app.get("/api/igs/sessions", dependencies=auth_dep)
    async def list_igs_sessions() -> dict[str, Any]: return {"sessions": [s.to_dict() for s in igs_store.list_sessions()], "igs_status": igs_updater.get_status()}

    @app.post("/api/igs/sessions", dependencies=auth_dep)
    async def create_igs_session(req: CreateIGSSessionReq) -> dict[str, Any]:
        return igs_store.create_session(name=req.name, character_name=req.character_name, user_name=req.user_name, description=req.description, first_message=req.first_message, world_notes=req.world_notes)

    @app.post("/api/igs/sessions/import_card", dependencies=auth_dep)
    async def import_igs_card(file: UploadFile = File(...)) -> dict[str, Any]:
        if len(raw := await file.read()) > 30 * 1024 * 1024:
            raise HTTPException(status_code=413, detail="角色卡文件不能超过 30MB")
        return igs_store.import_character_card(file.filename or "card.json", raw)

    @app.get("/api/igs/sessions/{session_id}", dependencies=auth_dep)
    async def get_igs_session(session_id: str) -> dict[str, Any]: return igs_store.get_session_detail(session_id)

    @app.delete("/api/igs/sessions/{session_id}", dependencies=auth_dep)
    async def delete_igs_session(session_id: str) -> dict[str, Any]:
        igs_store.delete_session(session_id)
        return {"deleted": True, "session_id": session_id}

    @app.put("/api/igs/sessions/{session_id}/chat", dependencies=auth_dep)
    async def save_igs_session_chat(session_id: str, req: SaveIGSChatReq) -> dict[str, Any]: return {"ok": True, "message_count": len(igs_store.save_chat(session_id, req.chat))}

    @app.put("/api/igs/sessions/{session_id}/metadata", dependencies=auth_dep)
    async def save_igs_session_metadata(session_id: str, req: SaveIGSMetadataReq) -> dict[str, Any]:
        igs_store.save_metadata(session_id, req.metadata)
        return {"ok": True}

    @app.post("/api/igs/sessions/{session_id}/append_turn", dependencies=auth_dep)
    async def append_igs_turn(session_id: str, req: AppendIGSTurnReq) -> dict[str, Any]:
        detail = igs_store.get_session_detail(session_id)
        chat, card, now_ms = list(detail["chat"]), detail["card"], int(time.time() * 1000)
        char_name, user_name = str(card.get("character_name") or card.get("name") or session_id), str(card.get("user_name") or "User")
        if (u := (req.user_text or "").strip()) and not (chat and chat[-1].get("is_user") and str(chat[-1].get("mes") or "").strip() == u):
            chat.append(_chat_entry(user_name, True, u, now_ms))
        if (a := (req.assistant_text or "").strip()) and not (chat and not chat[-1].get("is_user") and str(chat[-1].get("mes") or "").strip() == a):
            chat.append(_chat_entry(char_name, False, a, now_ms + 1))
        saved = igs_store.save_chat(session_id, chat)
        await broadcast({"type": "igs.updated", "session_id": session_id, "timestamp": time.time()})
        return {"ok": True, "message_count": len(saved)}

    @app.post("/api/igs/sessions/{session_id}/world", dependencies=auth_dep)
    async def save_igs_world(session_id: str, req: SaveIGSWorldReq) -> dict[str, Any]: return {"ok": True, "file": igs_store.save_world_file(session_id, req.filename, req.content)}

    @app.get("/api/igs/sessions/{session_id}/media/{filename}", dependencies=auth_dep)
    async def get_igs_session_media(session_id: str, filename: str) -> FileResponse:
        if not (fp := igs_store.resolve_session_media(session_id, filename)):
            raise HTTPException(status_code=404, detail="媒体文件不存在")
        return FileResponse(str(fp))

    # MARK: - 2. 主剧情生成（直连 Antigravity ACP SSE）
    @app.post("/api/igs/sessions/{session_id}/abort", dependencies=auth_dep)
    async def abort_igs_generation(session_id: str) -> dict[str, Any]:
        if ev := active_aborts.get(session_id):
            ev.set()
        if isinstance(agent, AgyAcpBackend):
            await agent.cancel(f"igs:{session_id}")
        return {"ok": True}

    @app.post("/api/igs/sessions/{session_id}/generate", dependencies=auth_dep)
    async def generate_igs_turn(session_id: str, req: GenerateIGSReq) -> StreamingResponse:
        detail, sdir = igs_store.get_session_detail(session_id), igs_store.session_dir(session_id)
        abort_ev = active_aborts[session_id] = asyncio.Event()
        prompt = build_igs_acp_prompt(detail["session"]["name"], detail["card"], detail["world_files"], detail["chat"], req.user_text, req.mode, req.injected_prompts, req.extra_system)
        saved_acp_id = str(detail["metadata"].get("_novelagy_acp_session_id") or "") or None

        async def event_stream():
            chunks, new_acp_id = [], saved_acp_id
            try:
                async for ev in agent.stream_chat(local_conv_id=f"igs:{session_id}", prompt=prompt, cwd=sdir, agy_conversation_id=saved_acp_id, model=(req.model or "").strip() or default_model, effort="medium"):
                    if abort_ev.is_set():
                        break
                    if ev.type == "text_delta" and (txt := str(ev.data.get("text") or "")):
                        chunks.append(txt)
                        yield f"data: {json.dumps({'type': 'text_delta', 'text': txt}, ensure_ascii=False)}\n\n"
                    elif ev.type == "done":
                        new_acp_id = str(ev.data.get("agy_conversation_id") or new_acp_id or "") or None
                        if not chunks and ev.data.get("response"):
                            chunks.append(str(ev.data["response"]))
                    elif ev.type == "error":
                        yield f"data: {json.dumps({'type': 'error', 'message': str(ev.data.get('message') or 'AGY 生成失败')}, ensure_ascii=False)}\n\n"
                        return
                if new_acp_id and new_acp_id != saved_acp_id:
                    meta = igs_store.load_metadata(session_id)
                    meta["_novelagy_acp_session_id"] = new_acp_id
                    igs_store.save_metadata(session_id, meta)
                yield f"data: {json.dumps({'type': 'done', 'final_text': ''.join(chunks).strip()}, ensure_ascii=False)}\n\n"
                await broadcast({"type": "igs.updated", "session_id": session_id, "timestamp": time.time()})
            except Exception as exc:
                yield f"data: {json.dumps({'type': 'error', 'message': str(exc)}, ensure_ascii=False)}\n\n"
            finally:
                active_aborts.pop(session_id, None)

        return StreamingResponse(event_stream(), media_type="text/event-stream")

    # MARK: - 3. 虚拟酒馆宿主壳 HTML 与静态产物
    @app.get("/igs-host/shim.js", dependencies=auth_dep)
    async def serve_igs_shim_js() -> Response:
        return Response(content=SHIM_JS_PATH.read_text(encoding="utf-8"), media_type="application/javascript; charset=utf-8", headers={"Cache-Control": "no-store"})

    @app.get("/igs-host/index.html", response_class=HTMLResponse)
    async def serve_igs_host_page(request: Request, session: str = Query(default=""), model: str = Query(default=""), token: str | None = Query(default=None)) -> HTMLResponse:
        if not (supplied := _extract_token(request, token)) or not hmac.compare_digest(supplied, pairing_token):
            raise HTTPException(status_code=401, detail="无效的配对 Token")
        base_prefix, status = (request.headers.get("x-forwarded-prefix") or request.query_params.get("base") or "").rstrip("/"), igs_updater.get_status()
        if not status["installed"]:
            html = (
                "<!DOCTYPE html><html lang='zh-CN'><head><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'><title>IGS 尚未同步</title>"
                "<style>body{margin:0;background:#0f0f11;color:#f1f1f4;font-family:-apple-system,sans-serif;display:flex;align-items:center;justify-content:center;min-height:100vh;padding:24px;text-align:center}.card{max-width:360px;background:#17171a;border:1px solid #2c2c33;border-radius:16px;padding:24px}button{background:#3b82f6;color:#fff;border:none;border-radius:10px;padding:10px 18px;font-size:14px;font-weight:600}</style></head>"
                f"<body><div class='card'><h2>尚未同步 IGS 运行时</h2><p style='color:#9a9aa6;font-size:13px'>点击按钮稀疏同步最新版 <code>app/dist/</code>。</p><button id='b' onclick='go()'>立即同步最新版 IGS</button><p id='m'></p><script>"
                f"const B={json.dumps(base_prefix)},T={json.dumps(supplied)};async function go(){{b.disabled=1;b.textContent='同步中...';try{{const r=await fetch(B+'/api/igs/sync',{{method:'POST',headers:{{Authorization:'Bearer '+T,'Content-Type':'application/json'}},body:'{{}}'}});const d=await r.json();if(!r.ok)throw new Error(d.detail||'失败');m.textContent=d.message;setTimeout(()=>location.reload(),600)}}catch(e){{b.disabled=0;b.textContent='重试';m.textContent='失败：'+e.message}}}}"
                "</script></div></body></html>"
            )
        else:
            detail = None
            if target_sid := session.strip():
                with suppress(IGSStoreError):
                    detail = igs_store.get_session_detail(target_sid)
            if detail is None:
                sessions = igs_store.list_sessions()
                detail = igs_store.get_session_detail(sessions[0].id) if sessions else igs_store.create_session(name="新剧本")
            boot = {"basePrefix": base_prefix, "token": supplied, "sessionId": detail["session"]["id"], "model": model or default_model, "igsVersion": status["version"], "initialCard": detail["card"], "initialChat": detail["chat"], "initialMetadata": detail["metadata"], "initialWorldFiles": detail["world_files"]}
            vq = status["version"] or str(int(time.time()))
            html = (
                f"<!DOCTYPE html><html lang='zh-CN'><head><meta charset='utf-8'/><meta name='viewport' content='width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no,viewport-fit=cover'/>"
                f"<title>IGS · {detail['session']['name']}</title><link rel='stylesheet' href='{base_prefix}/igs-dist/{status['style']}?v={vq}'/>"
                "<style>html,body{margin:0;padding:0;width:100%;height:100%;background:#0f0f11;color:#f1f1f4;overflow:hidden}#novelagy-igs-splash{position:fixed;inset:0;display:flex;align-items:center;justify-content:center;background:#0f0f11;color:#a1a1aa;font:14px/1.6 -apple-system,sans-serif;z-index:99999}</style></head>"
                f"<body><div id='novelagy-igs-splash'><div>正在启动 Immersive Galgame System v{status['version']}...</div></div>"
                f"<script>window.__NOVELAGY_IGS_BOOT__={json.dumps(boot, ensure_ascii=False).replace('</', '<\\/')};</script>"
                f"<script src='{base_prefix}/igs-host/shim.js?v={vq}'></script><script type='module' src='{base_prefix}/igs-dist/{status['entry']}?v={vq}'></script></body></html>"
            )
        resp = HTMLResponse(html, headers={"Cache-Control": "no-store"})
        resp.set_cookie(COOKIE_NAME, supplied, httponly=True, samesite="lax", path="/")
        return resp

    @app.get("/igs-dist/{rel_path:path}", dependencies=auth_dep)
    async def serve_igs_dist_asset(rel_path: str) -> FileResponse:
        parts, dist_root = [p for p in Path(rel_path).parts if p not in ("", ".", "..")], igs_store.dist_dir.resolve()
        target = dist_root.joinpath(*parts).resolve() if parts else None
        if not target or not str(target).startswith(str(dist_root)) or not target.is_file():
            raise HTTPException(status_code=404, detail="IGS 静态资源不存在")
        mtype = "application/javascript; charset=utf-8" if target.suffix.lower() == ".js" else ("text/css; charset=utf-8" if target.suffix.lower() == ".css" else (mimetypes.guess_type(str(target))[0] or "application/octet-stream"))
        return FileResponse(str(target), media_type=mtype, headers={"Cache-Control": "public, max-age=3600"})

    # MARK: - 4. SillyTavern 兼容存储、媒体、CORS 代理与副 LLM
    @app.post("/api/chats/get", dependencies=auth_dep)
    async def st_compat_get_chat(request: Request) -> JSONResponse:
        sid = str((await request.json()).get("file_name") or "").replace(".jsonl", "").strip()
        with suppress(IGSStoreError):
            if sid:
                return JSONResponse([{"chat_metadata": igs_store.load_metadata(sid)}])
        return JSONResponse([])

    @app.post("/api/files/upload", dependencies=auth_dep)
    async def st_compat_upload_file(request: Request) -> dict[str, Any]:
        body, raw_b64 = await request.json(), ""
        raw_b64 = str(body.get("data") or "")
        try:
            data = base64.b64decode(raw_b64)
        except Exception:
            data = raw_b64.encode("utf-8")
        return {"path": f"/user/files/{igs_store.save_global_file(str(body.get('name') or 'igs-settings.json'), data).name}"}

    @app.get("/user/files/{filename}", dependencies=auth_dep)
    async def st_compat_get_file(filename: str) -> FileResponse:
        if not (fp := igs_store.read_global_file(filename)):
            raise HTTPException(status_code=404, detail="文件不存在")
        return FileResponse(str(fp), headers={"Cache-Control": "no-store"})

    @app.post("/api/files/delete", dependencies=auth_dep)
    async def st_compat_delete_file(request: Request) -> dict[str, Any]:
        raw = str((await request.json()).get("path") or "").strip().lstrip("/")
        fname = raw[len("user/files/"):] if raw.startswith("user/files/") else raw
        return {"ok": igs_store.delete_global_file(fname)}

    @app.post("/api/images/upload", dependencies=auth_dep)
    async def st_compat_upload_image(request: Request) -> dict[str, Any]:
        body = await request.json()
        try:
            raw = base64.b64decode(str(body.get("image") or ""))
        except Exception as exc:
            raise HTTPException(status_code=400, detail=f"无效图片数据：{exc}") from exc
        return {"path": igs_store.save_uploaded_image(str(body.get("ch_name") or "igs-media"), str(body.get("filename") or f"img_{int(time.time() * 1000)}"), str(body.get("format") or "png"), raw)}

    @app.post("/api/images/list", dependencies=auth_dep)
    async def st_compat_list_images(request: Request) -> list[str]:
        body = await request.json()
        return igs_store.list_user_images(str(body.get("folder") or ""), str(body.get("sortField") or "date"), str(body.get("sortOrder") or "asc"))

    @app.post("/api/images/delete", dependencies=auth_dep)
    async def st_compat_delete_image(request: Request) -> dict[str, Any]:
        return {"ok": igs_store.delete_user_image(str((await request.json()).get("path") or ""))}

    @app.get("/user/images/{rel_path:path}", dependencies=auth_dep)
    @app.get("/igs-host/user/images/{rel_path:path}", dependencies=auth_dep)
    async def st_compat_get_image(rel_path: str) -> FileResponse:
        if not (fp := igs_store.resolve_user_image(rel_path)):
            raise HTTPException(status_code=404, detail="图片不存在")
        return FileResponse(str(fp), headers={"Cache-Control": "public, max-age=86400"})

    @app.get("/characters/{avatar_name}", dependencies=auth_dep)
    async def st_compat_character_avatar(avatar_name: str) -> Response:
        with suppress(IGSStoreError):
            if (ap := igs_store.session_dir(Path(avatar_name).stem) / "media" / "avatar.png").is_file():
                return FileResponse(str(ap), media_type="image/png", headers={"Cache-Control": "public, max-age=3600"})
        return Response(content=_TRANSPARENT_1X1_PNG, media_type="image/png", headers={"Cache-Control": "public, max-age=300"})

    @app.api_route("/proxy/{target_url:path}", methods=["GET", "POST", "PUT", "DELETE", "PATCH"], dependencies=auth_dep)
    async def st_compat_cors_proxy(request: Request, target_url: str) -> Response:
        full_url = target_url + (f"?{request.url.query}" if request.url.query else "")
        if "/igs-proxy-probe" in full_url:
            return JSONResponse(status_code=400, content={"error": "Loopback probe rejected (CORS proxy enabled)"})
        if not _is_safe_proxy_target(full_url):
            return JSONResponse(status_code=403, content={"error": "禁止代理非法的内网或本地地址"})
        fwd = {k: v for k, v in request.headers.items() if k.lower() not in {"host", "connection", "content-length", "cookie", "origin", "referer", "accept-encoding"}}
        if fwd.get("authorization", "").strip() == f"Bearer {pairing_token}":
            fwd.pop("authorization", None)
        try:
            up = await _http().request(request.method, full_url, headers=fwd, content=(await request.body()) or None)
        except Exception as exc:
            return JSONResponse(status_code=502, content={"error": f"代理请求上游失败：{exc}"})
        return Response(content=up.content, status_code=up.status_code, headers={k: v for k, v in up.headers.items() if k.lower() not in {"connection", "transfer-encoding", "content-length", "content-encoding"}}, media_type=up.headers.get("content-type"))

    @app.post("/api/backends/chat-completions/status", dependencies=auth_dep)
    async def st_compat_secondary_status(request: Request) -> Response:
        body = await request.json()
        curl = str(body.get("custom_url") or "").strip()
        if curl == "novelagy://acp":
            return JSONResponse({"data": [{"id": default_model}]})
        if not curl or not _is_safe_proxy_target(curl):
            return JSONResponse(status_code=400, content={"error": "请填写合法的副 LLM 地址"})
        base = curl.rstrip("/")
        try:
            r = await _http().get(base if base.endswith("/models") else f"{base}/models", headers=_parse_headers_text(body.get("custom_include_headers")), timeout=20.0)
            return Response(content=r.content, status_code=r.status_code, media_type="application/json")
        except Exception as exc:
            return JSONResponse(status_code=502, content={"error": str(exc)})

    @app.post("/api/backends/chat-completions/generate", dependencies=auth_dep)
    async def st_compat_secondary_generate(request: Request) -> Response:
        body = await request.json()
        curl, messages = str(body.get("custom_url") or "").strip(), body.get("messages") or []
        if not curl or curl == "novelagy://acp":
            combined = "请严格按以下要求直接输出结果，不要输出多余寒暄：\n\n" + "\n\n".join(f"[{m.get('role', 'user')}]: {m.get('content', '')}" for m in messages if isinstance(m, dict))
            chunks = []
            async for ev in agent.stream_chat(local_conv_id=f"igs-aux-{int(time.time() * 1000)}", prompt=combined, cwd=igs_store.root, agy_conversation_id=None, model=str(body.get("model") or default_model), effort="low"):
                if ev.type == "text_delta":
                    chunks.append(str(ev.data.get("text") or ""))
                elif ev.type == "done" and not chunks and ev.data.get("response"):
                    chunks.append(str(ev.data["response"]))
            return JSONResponse({"choices": [{"message": {"role": "assistant", "content": "".join(chunks).strip()}}]})
        if not _is_safe_proxy_target(curl):
            return JSONResponse(status_code=403, content={"error": "非法的副 LLM 地址"})
        ep = curl.rstrip("/")
        payload = {"model": body.get("model") or "gpt-4o-mini", "messages": messages, "stream": False, **{k: body[k] for k in ("temperature", "max_tokens", "top_p") if body.get(k) is not None}}
        try:
            r = await _http().post(ep if ep.endswith("/chat/completions") else f"{ep}/chat/completions", headers={"Content-Type": "application/json", **_parse_headers_text(body.get("custom_include_headers"))}, json=payload)
            return Response(content=r.content, status_code=r.status_code, media_type="application/json")
        except Exception as exc:
            return JSONResponse(status_code=502, content={"error": f"副 LLM 请求失败：{exc}"})
