"""IGS（Immersive Galgame System）宿主兼容 API 与 Antigravity ACP 桥接路由。

挂载在 NovelAGY 主 Bridge 上，提供：
1. /api/igs/*：IGS 剧本存档 CRUD、角色卡导入、世界书编辑、作者 app/dist 一键同步与 ACP 流式生成；
2. /igs-host/index.html 与 /igs-dist/*：承载作者官方 igs.bundle.js 的虚拟酒馆宿主壳与静态资源；
3. SillyTavern 兼容路由（/api/chats/get, /api/files/upload, /user/files/*, /api/images/upload, /user/images/*,
   /proxy/*, /api/backends/chat-completions/*），确保零修改运行作者原版 IGS 产物。
"""
from __future__ import annotations

import asyncio
import base64
import hmac
import ipaddress
import json
import mimetypes
import socket
import time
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


class CreateIGSSessionReq(BaseModel):
    name: str
    character_name: str = ""
    user_name: str = "User"
    description: str = ""
    first_message: str = ""
    world_notes: str = ""


class SaveIGSChatReq(BaseModel):
    chat: list[dict[str, Any]]


class SaveIGSMetadataReq(BaseModel):
    metadata: dict[str, Any]


class SaveIGSWorldReq(BaseModel):
    filename: str
    content: str


class GenerateIGSReq(BaseModel):
    user_text: str = ""
    mode: str = "normal"  # normal | regenerate | swipe | continue
    model: str = ""
    injected_prompts: list[dict[str, Any]] = []
    extra_system: list[str] = []


class SyncIGSReq(BaseModel):
    ref: str = "main"


class AppendIGSTurnReq(BaseModel):
    user_text: str = ""
    assistant_text: str = ""


def build_igs_acp_prompt(
    session_name: str,
    card: dict[str, Any],
    world_files: list[dict[str, Any]],
    chat: list[dict[str, Any]],
    user_text: str,
    mode: str,
    injected_prompts: list[dict[str, Any]],
    extra_system: list[str],
) -> str:
    """将 IGS 的规则提示词、世界书与最近对话历史组装为直出 Galgame 演出的 ACP 提示词。"""
    char_name = str(card.get("character_name") or card.get("name") or session_name)
    user_name = str(card.get("user_name") or "User")
    parts: list[str] = [
        f"你当前处于 **NovelAGY · IGS 沉浸式 Galgame 演出模式**，正在演绎剧本《{session_name}》（主角色：{char_name}，玩家：{user_name}）。",
        "【输出硬性规范】",
        "1. 直接输出本回合完整的 Galgame 剧情与演出标签正文，不要输出任何客套、解释、总结或代码说明。",
        "2. 严格遵守下方 IGS 系统注入的所有格式标签（如 `[location:]`、`[time:]`、`[speaker:]`、`[emotion:]`、`<origin>`、选项标签等）。",
        "3. 不要擅自修改 `story/` 或 `.igs/` 下的文件（系统会自动把你的回复落盘为本楼 Markdown 并驱动 IGS 渲染）；如需查阅详细设定可读取当前目录的 `world/`。",
    ]

    if card.get("description"):
        parts.append(f"【角色设定】\n{str(card['description'])[:4000]}")
    if world_files:
        w_blocks = [f"### {w['title']}\n{str(w['content'])[:2500]}" for w in world_files[:12]]
        parts.append("【世界书参考】\n" + "\n\n".join(w_blocks))

    inj_texts = [str(p.get("content") or "").strip() for p in injected_prompts if str(p.get("content") or "").strip()]
    for s in extra_system:
        if str(s or "").strip():
            inj_texts.append(str(s).strip())
    if inj_texts:
        parts.append("【IGS 系统实时注入指令（请严格遵循）】\n" + "\n\n---\n\n".join(inj_texts))

    # 最近 10 楼上下文摘要（确保重开 ACP 进程也能无缝延续剧情）
    recent = [m for m in chat[-10:] if str(m.get("mes") or "").strip()]
    if recent:
        hist_lines: list[str] = []
        for m in recent:
            who = user_name if m.get("is_user") else str(m.get("name") or char_name)
            hist_lines.append(f"[{who}]:\n{str(m.get('mes') or '')[:1800]}")
        parts.append("【近期剧情回顾】\n" + "\n\n".join(hist_lines))

    if mode in ("swipe", "regenerate"):
        parts.append("【本轮任务】请基于上文重新演绎一个不同角度/细节的新版本回复，直接输出正文。")
    elif mode == "continue":
        parts.append("【本轮任务】请自然衔接上文继续推进剧情，直接输出正文。")
    else:
        parts.append(f"【玩家本轮输入（{user_name}）】\n{user_text}\n\n请直接输出本回合演出正文：")

    return "\n\n".join(parts)


def _is_safe_proxy_target(url: str) -> bool:
    """防止 SSRF：仅允许 http/https 公网地址（屏蔽内网/回环/链路本地 IP）。"""
    try:
        parsed = urlparse(url)
        if parsed.scheme not in ("http", "https") or not parsed.hostname:
            return False
        host = parsed.hostname.strip().lower()
        if host in ("localhost", "127.0.0.1", "::1", "0.0.0.0"):
            return False
        try:
            ip_obj = ipaddress.ip_address(host)
            if ip_obj.is_private or ip_obj.is_loopback or ip_obj.is_link_local or ip_obj.is_reserved:
                return False
        except ValueError:
            # 域名放行（若解析到回环/私网 IP 在连出前复检）
            try:
                infos = socket.getaddrinfo(host, None)
                for info in infos:
                    ip_str = info[4][0]
                    ip_obj = ipaddress.ip_address(ip_str)
                    if ip_obj.is_private or ip_obj.is_loopback or ip_obj.is_link_local or ip_obj.is_reserved:
                        return False
            except Exception:
                pass
        return True
    except Exception:
        return False


def register_igs_routes(
    app: FastAPI,
    *,
    igs_store: IGSStore,
    igs_updater: IGSUpdater,
    agent: Any,
    pairing_token: str,
    default_model: str,
    broadcast: Callable[[dict[str, Any]], Any],
) -> None:
    """将 IGS 宿主壳、存储与酒馆兼容路由注册到 NovelAGY 主 FastAPI 应用。"""

    igs_active_aborts: dict[str, asyncio.Event] = {}

    def _extract_token(request: Request, query_token: str | None = None) -> str:
        auth = request.headers.get("authorization") or ""
        if auth.lower().startswith("bearer "):
            return auth[7:].strip()
        if query_token:
            return query_token.strip()
        ck = request.cookies.get(COOKIE_NAME)
        if ck:
            return ck.strip()
        return ""

    async def verify_igs_auth(
        request: Request,
        token: str | None = Query(default=None),
    ) -> None:
        supplied = _extract_token(request, token)
        if not supplied or not hmac.compare_digest(supplied, pairing_token):
            raise HTTPException(status_code=401, detail="无效的配对 Token")

    # MARK: - 1. 作者产物同步与版本管理

    @app.get("/api/igs/version", dependencies=[Depends(verify_igs_auth)])
    async def igs_version_status() -> dict[str, Any]:
        return igs_updater.get_status()

    @app.post("/api/igs/sync", dependencies=[Depends(verify_igs_auth)])
    async def igs_sync_upstream(req: SyncIGSReq | None = None) -> dict[str, Any]:
        ref = (req.ref if req else "main") or "main"
        try:
            return await igs_updater.sync_from_upstream(ref=ref)
        except Exception as exc:
            raise HTTPException(status_code=500, detail=f"同步 IGS 失败：{exc}") from exc

    # MARK: - 2. IGS 剧本/存档 CRUD 与角色卡导入

    @app.get("/api/igs/sessions", dependencies=[Depends(verify_igs_auth)])
    async def list_igs_sessions() -> dict[str, Any]:
        return {
            "sessions": [s.to_dict() for s in igs_store.list_sessions()],
            "igs_status": igs_updater.get_status(),
        }

    @app.post("/api/igs/sessions", dependencies=[Depends(verify_igs_auth)])
    async def create_igs_session(req: CreateIGSSessionReq) -> dict[str, Any]:
        try:
            return igs_store.create_session(
                name=req.name,
                character_name=req.character_name,
                user_name=req.user_name,
                description=req.description,
                first_message=req.first_message,
                world_notes=req.world_notes,
            )
        except IGSStoreError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @app.post("/api/igs/sessions/import_card", dependencies=[Depends(verify_igs_auth)])
    async def import_igs_card(file: UploadFile = File(...)) -> dict[str, Any]:
        raw = await file.read()
        if len(raw) > 30 * 1024 * 1024:
            raise HTTPException(status_code=413, detail="角色卡文件不能超过 30MB")
        try:
            return igs_store.import_character_card(file.filename or "card.json", raw)
        except IGSStoreError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @app.get("/api/igs/sessions/{session_id}", dependencies=[Depends(verify_igs_auth)])
    async def get_igs_session(session_id: str) -> dict[str, Any]:
        try:
            return igs_store.get_session_detail(session_id)
        except IGSStoreError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc

    @app.delete("/api/igs/sessions/{session_id}", dependencies=[Depends(verify_igs_auth)])
    async def delete_igs_session(session_id: str) -> dict[str, Any]:
        try:
            igs_store.delete_session(session_id)
            return {"deleted": True, "session_id": session_id}
        except IGSStoreError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc

    @app.put("/api/igs/sessions/{session_id}/chat", dependencies=[Depends(verify_igs_auth)])
    async def save_igs_session_chat(session_id: str, req: SaveIGSChatReq) -> dict[str, Any]:
        try:
            saved = igs_store.save_chat(session_id, req.chat)
            return {"ok": True, "message_count": len(saved)}
        except IGSStoreError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @app.put("/api/igs/sessions/{session_id}/metadata", dependencies=[Depends(verify_igs_auth)])
    async def save_igs_session_metadata(session_id: str, req: SaveIGSMetadataReq) -> dict[str, Any]:
        try:
            igs_store.save_metadata(session_id, req.metadata)
            return {"ok": True}
        except IGSStoreError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @app.post("/api/igs/sessions/{session_id}/append_turn", dependencies=[Depends(verify_igs_auth)])
    async def append_igs_turn(session_id: str, req: AppendIGSTurnReq) -> dict[str, Any]:
        """将中间 AGY 对话页生成的一轮正文直接落盘为 IGS 剧情楼层并通知右侧舞台刷新。"""
        try:
            detail = igs_store.get_session_detail(session_id)
        except IGSStoreError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc
        chat = list(detail["chat"])
        card = detail["card"]
        char_name = str(card.get("character_name") or card.get("name") or session_id)
        user_name = str(card.get("user_name") or "User")
        now_ms = int(time.time() * 1000)

        u_txt = (req.user_text or "").strip()
        a_txt = (req.assistant_text or "").strip()
        if u_txt:
            # 若最后一楼已经是相同用户文本则不重复追加
            if not (chat and chat[-1].get("is_user") and str(chat[-1].get("mes") or "").strip() == u_txt):
                chat.append({
                    "name": user_name,
                    "is_user": True,
                    "is_system": False,
                    "send_date": now_ms,
                    "mes": u_txt,
                    "swipe_id": 0,
                    "swipes": [u_txt],
                    "swipe_info": [{}],
                    "extra": {},
                })
        if a_txt:
            if not (chat and not chat[-1].get("is_user") and str(chat[-1].get("mes") or "").strip() == a_txt):
                chat.append({
                    "name": char_name,
                    "is_user": False,
                    "is_system": False,
                    "send_date": now_ms + 1,
                    "mes": a_txt,
                    "swipe_id": 0,
                    "swipes": [a_txt],
                    "swipe_info": [{}],
                    "extra": {},
                })
        saved = igs_store.save_chat(session_id, chat)
        await broadcast({"type": "igs.updated", "session_id": session_id, "timestamp": time.time()})
        return {"ok": True, "message_count": len(saved)}

    @app.post("/api/igs/sessions/{session_id}/world", dependencies=[Depends(verify_igs_auth)])
    async def save_igs_world(session_id: str, req: SaveIGSWorldReq) -> dict[str, Any]:
        try:
            info = igs_store.save_world_file(session_id, req.filename, req.content)
            return {"ok": True, "file": info}
        except IGSStoreError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @app.get("/api/igs/sessions/{session_id}/media/{filename}", dependencies=[Depends(verify_igs_auth)])
    async def get_igs_session_media(session_id: str, filename: str) -> FileResponse:
        try:
            fp = igs_store.resolve_session_media(session_id, filename)
        except IGSStoreError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        if fp is None:
            raise HTTPException(status_code=404, detail="媒体文件不存在")
        return FileResponse(str(fp))

    # MARK: - 3. IGS 主剧情生成（直连 Antigravity ACP，SSE 流式回传并通知中右联动）

    @app.post("/api/igs/sessions/{session_id}/abort", dependencies=[Depends(verify_igs_auth)])
    async def abort_igs_generation(session_id: str) -> dict[str, Any]:
        ev = igs_active_aborts.get(session_id)
        if ev:
            ev.set()
        if isinstance(agent, AgyAcpBackend):
            await agent.cancel(f"igs:{session_id}")
        return {"ok": True}

    @app.post("/api/igs/sessions/{session_id}/generate", dependencies=[Depends(verify_igs_auth)])
    async def generate_igs_turn(session_id: str, req: GenerateIGSReq) -> StreamingResponse:
        try:
            detail = igs_store.get_session_detail(session_id)
            sdir = igs_store.session_dir(session_id)
        except IGSStoreError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc

        abort_ev = asyncio.Event()
        igs_active_aborts[session_id] = abort_ev
        prompt = build_igs_acp_prompt(
            session_name=detail["session"]["name"],
            card=detail["card"],
            world_files=detail["world_files"],
            chat=detail["chat"],
            user_text=req.user_text,
            mode=req.mode,
            injected_prompts=req.injected_prompts,
            extra_system=req.extra_system,
        )
        chosen_model = (req.model or "").strip() or default_model
        local_conv_key = f"igs:{session_id}"
        saved_acp_id = str(detail["metadata"].get("_novelagy_acp_session_id") or "") or None

        async def event_stream():
            chunks: list[str] = []
            new_acp_id = saved_acp_id
            try:
                async for ev in agent.stream_chat(
                    local_conv_id=local_conv_key,
                    prompt=prompt,
                    cwd=sdir,
                    agy_conversation_id=saved_acp_id,
                    model=chosen_model,
                    effort="medium",
                ):
                    if abort_ev.is_set():
                        break
                    if ev.type == "text_delta":
                        txt = str(ev.data.get("text") or "")
                        if txt:
                            chunks.append(txt)
                            yield f"data: {json.dumps({'type': 'text_delta', 'text': txt}, ensure_ascii=False)}\n\n"
                    elif ev.type == "done":
                        if ev.data.get("agy_conversation_id"):
                            new_acp_id = str(ev.data["agy_conversation_id"])
                        if not chunks and ev.data.get("response"):
                            chunks.append(str(ev.data["response"]))
                    elif ev.type == "error":
                        msg = str(ev.data.get("message") or "AGY 生成失败")
                        yield f"data: {json.dumps({'type': 'error', 'message': msg}, ensure_ascii=False)}\n\n"
                        return

                final_text = "".join(chunks).strip()
                if new_acp_id and new_acp_id != saved_acp_id:
                    meta = igs_store.load_metadata(session_id)
                    meta["_novelagy_acp_session_id"] = new_acp_id
                    igs_store.save_metadata(session_id, meta)

                yield f"data: {json.dumps({'type': 'done', 'final_text': final_text}, ensure_ascii=False)}\n\n"
                await broadcast({"type": "igs.updated", "session_id": session_id, "timestamp": time.time()})
            except Exception as exc:
                yield f"data: {json.dumps({'type': 'error', 'message': str(exc)}, ensure_ascii=False)}\n\n"
            finally:
                igs_active_aborts.pop(session_id, None)

        return StreamingResponse(event_stream(), media_type="text/event-stream")

    # MARK: - 4. 虚拟酒馆宿主壳 HTML 与静态产物托管 (/igs-host/index.html, /igs-dist/*)

    @app.get("/igs-host/shim.js", dependencies=[Depends(verify_igs_auth)])
    async def serve_igs_shim_js() -> Response:
        content = SHIM_JS_PATH.read_text(encoding="utf-8")
        return Response(
            content=content,
            media_type="application/javascript; charset=utf-8",
            headers={"Cache-Control": "no-store"},
        )

    @app.get("/igs-host/index.html", response_class=HTMLResponse)
    async def serve_igs_host_page(
        request: Request,
        session: str = Query(default=""),
        model: str = Query(default=""),
        token: str | None = Query(default=None),
    ) -> HTMLResponse:
        supplied = _extract_token(request, token)
        if not supplied or not hmac.compare_digest(supplied, pairing_token):
            raise HTTPException(status_code=401, detail="无效的配对 Token")

        # 计算反向代理路径前缀（例如经 Caddy /novelagy/ 代理访问时从 Referer/X-Forwarded-Prefix 或 URL 推导）
        base_prefix = (request.headers.get("x-forwarded-prefix") or "").rstrip("/")
        if not base_prefix:
            # 手机端可通过 ?base=/novelagy 显式传入，兼容任意反代前缀
            base_prefix = (request.query_params.get("base") or "").rstrip("/")

        status = igs_updater.get_status()
        if not status["installed"]:
            html_not_ready = f"""<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>IGS 尚未同步</title>
<style>
body{{margin:0;background:#0f0f11;color:#f1f1f4;font-family:-apple-system,sans-serif;display:flex;align-items:center;justify-content:center;min-height:100vh;padding:24px;text-align:center;}}
.card{{max-width:360px;background:#17171a;border:1px solid #2c2c33;border-radius:16px;padding:24px;}}
h2{{margin:0 0 10px;font-size:18px;}} p{{color:#9a9aa6;font-size:13px;line-height:1.6;margin:0 0 16px;}}
button{{background:#3b82f6;color:#fff;border:none;border-radius:10px;padding:10px 18px;font-size:14px;font-weight:600;}}
</style></head><body><div class="card">
<h2>尚未同步 IGS 运行时</h2>
<p>点击下方按钮，将从作者仓库稀疏同步最新版 <code>app/dist/</code>（约 20~40 MB，不拉取整库历史）。</p>
<button id="syncBtn" onclick="doSync()">立即同步最新版 IGS</button>
<p id="msg" style="margin-top:12px;"></p>
<script>
const BASE = {json.dumps(base_prefix)};
const TOKEN = {json.dumps(supplied)};
async function doSync(){{
  const b = document.getElementById('syncBtn');
  const m = document.getElementById('msg');
  b.disabled = true; b.textContent = '正在同步作者仓库...';
  try {{
    const r = await fetch(BASE + '/api/igs/sync', {{method:'POST', headers:{{'Authorization':'Bearer '+TOKEN,'Content-Type':'application/json'}}, body:'{{}}'}});
    const d = await r.json();
    if (!r.ok) throw new Error(d.detail || '同步失败');
    m.textContent = d.message + '，正在进入...';
    setTimeout(() => location.reload(), 600);
  }} catch(e) {{
    b.disabled = false; b.textContent = '重试同步';
    m.textContent = '失败：' + e.message;
  }}
}}
</script></div></body></html>"""
            resp = HTMLResponse(html_not_ready, headers={"Cache-Control": "no-store"})
            resp.set_cookie(COOKIE_NAME, supplied, httponly=True, samesite="lax", path="/")
            return resp

        # 若未指定 session，自动选用最近一个或创建一个默认示范剧本
        sessions = igs_store.list_sessions()
        target_sid = session.strip()
        if target_sid:
            try:
                detail = igs_store.get_session_detail(target_sid)
            except IGSStoreError:
                target_sid = ""
        if not target_sid:
            if sessions:
                detail = igs_store.get_session_detail(sessions[0].id)
            else:
                detail = igs_store.create_session(name="新剧本")
            target_sid = detail["session"]["id"]

        boot_payload = {
            "basePrefix": base_prefix,
            "token": supplied,
            "sessionId": target_sid,
            "model": model or default_model,
            "igsVersion": status["version"],
            "initialCard": detail["card"],
            "initialChat": detail["chat"],
            "initialMetadata": detail["metadata"],
            "initialWorldFiles": detail["world_files"],
        }
        ver_q = status["version"] or str(int(time.time()))
        html = f"""<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no, viewport-fit=cover" />
<title>IGS · {detail['session']['name']}</title>
<link rel="stylesheet" href="{base_prefix}/igs-dist/{status['style']}?v={ver_q}" />
<style>
html, body {{ margin:0; padding:0; width:100%; height:100%; background:#0f0f11; color:#f1f1f4; overflow:hidden; }}
#novelagy-igs-splash {{
  position:fixed; inset:0; display:flex; flex-direction:column; align-items:center; justify-content:center;
  background:#0f0f11; color:#a1a1aa; font:14px/1.6 -apple-system,sans-serif; z-index:99999; gap:10px;
}}
</style>
</head>
<body>
<div id="novelagy-igs-splash"><div>正在启动 Immersive Galgame System v{status['version']}...</div></div>
<script>window.__NOVELAGY_IGS_BOOT__ = {json.dumps(boot_payload, ensure_ascii=False).replace('</', '<\\/')};</script>
<script src="{base_prefix}/igs-host/shim.js?v={ver_q}"></script>
<script type="module" src="{base_prefix}/igs-dist/{status['entry']}?v={ver_q}"></script>
</body>
</html>"""
        resp = HTMLResponse(html, headers={"Cache-Control": "no-store"})
        resp.set_cookie(COOKIE_NAME, supplied, httponly=True, samesite="lax", path="/")
        return resp

    @app.get("/igs-dist/{rel_path:path}", dependencies=[Depends(verify_igs_auth)])
    async def serve_igs_dist_asset(rel_path: str) -> FileResponse:
        parts = [p for p in Path(rel_path).parts if p not in ("", ".", "..")]
        if not parts:
            raise HTTPException(status_code=404, detail="资源不存在")
        dist_root = igs_store.dist_dir.resolve()
        target = dist_root.joinpath(*parts).resolve()
        if not str(target).startswith(str(dist_root)) or not target.is_file():
            raise HTTPException(status_code=404, detail="IGS 静态资源不存在")
        media_type, _ = mimetypes.guess_type(str(target))
        if target.suffix.lower() == ".js":
            media_type = "application/javascript; charset=utf-8"
        elif target.suffix.lower() == ".css":
            media_type = "text/css; charset=utf-8"
        return FileResponse(
            str(target),
            media_type=media_type or "application/octet-stream",
            headers={"Cache-Control": "public, max-age=3600"},
        )

    # MARK: - 5. SillyTavern 兼容存储、图片、CORS 代理与副 LLM 路由

    @app.post("/api/chats/get", dependencies=[Depends(verify_igs_auth)])
    async def st_compat_get_chat(request: Request) -> JSONResponse:
        body = await request.json()
        sid = str(body.get("file_name") or "").replace(".jsonl", "").strip()
        if not sid:
            return JSONResponse([])
        try:
            meta = igs_store.load_metadata(sid)
            return JSONResponse([{"chat_metadata": meta}])
        except IGSStoreError:
            return JSONResponse([])

    @app.post("/api/files/upload", dependencies=[Depends(verify_igs_auth)])
    async def st_compat_upload_file(request: Request) -> dict[str, Any]:
        body = await request.json()
        name = str(body.get("name") or "igs-settings.json")
        raw_b64 = str(body.get("data") or "")
        try:
            data = base64.b64decode(raw_b64)
        except Exception:
            data = raw_b64.encode("utf-8")
        fp = igs_store.save_global_file(name, data)
        return {"path": f"/user/files/{fp.name}"}

    @app.get("/user/files/{filename}", dependencies=[Depends(verify_igs_auth)])
    async def st_compat_get_file(filename: str) -> FileResponse:
        fp = igs_store.read_global_file(filename)
        if fp is None:
            raise HTTPException(status_code=404, detail="文件不存在")
        return FileResponse(str(fp), headers={"Cache-Control": "no-store"})

    @app.post("/api/images/upload", dependencies=[Depends(verify_igs_auth)])
    async def st_compat_upload_image(request: Request) -> dict[str, Any]:
        body = await request.json()
        img_b64 = str(body.get("image") or "")
        ch_name = str(body.get("ch_name") or "igs-media")
        filename = str(body.get("filename") or f"img_{int(time.time()*1000)}")
        fmt = str(body.get("format") or "png")
        try:
            raw = base64.b64decode(img_b64)
        except Exception as exc:
            raise HTTPException(status_code=400, detail=f"无效图片数据：{exc}") from exc
        url_path = igs_store.save_uploaded_image(ch_name, filename, fmt, raw)
        return {"path": url_path}

    @app.get("/user/images/{rel_path:path}", dependencies=[Depends(verify_igs_auth)])
    async def st_compat_get_image(rel_path: str) -> FileResponse:
        fp = igs_store.resolve_user_image(rel_path)
        if fp is None:
            raise HTTPException(status_code=404, detail="图片不存在")
        return FileResponse(str(fp), headers={"Cache-Control": "public, max-age=86400"})

    _TRANSPARENT_1X1_PNG = base64.b64decode(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="
    )

    @app.get("/characters/{avatar_name}", dependencies=[Depends(verify_igs_auth)])
    async def st_compat_character_avatar(avatar_name: str) -> Response:
        """兼容 SillyTavern /characters/<session>.png 角色头像加载。"""
        sid = Path(avatar_name).stem
        try:
            avatar_path = igs_store.session_dir(sid) / "media" / "avatar.png"
            if avatar_path.is_file():
                return FileResponse(str(avatar_path), media_type="image/png", headers={"Cache-Control": "public, max-age=3600"})
        except IGSStoreError:
            pass
        return Response(content=_TRANSPARENT_1X1_PNG, media_type="image/png", headers={"Cache-Control": "public, max-age=300"})

    @app.api_route("/proxy/{target_url:path}", methods=["GET", "POST", "PUT", "DELETE", "PATCH"], dependencies=[Depends(verify_igs_auth)])
    async def st_compat_cors_proxy(request: Request, target_url: str) -> Response:
        """兼容 IGS tavern-cors-proxy.js：安全代理外部生图/TTS/备用模型请求，规避 WKWebView 跨域限制。"""
        full_url = target_url
        if request.url.query:
            full_url += f"?{request.url.query}"
        if "/igs-proxy-probe" in full_url:
            return JSONResponse(status_code=400, content={"error": "Loopback probe rejected (CORS proxy enabled)"})
        if not _is_safe_proxy_target(full_url):
            return JSONResponse(status_code=403, content={"error": "禁止代理非法的内网或本地地址"})

        skip_req = {"host", "connection", "content-length", "cookie", "origin", "referer", "accept-encoding"}
        fwd_headers = {k: v for k, v in request.headers.items() if k.lower() not in skip_req}
        # 移除 NovelAGY 自身配对 Token，除非上游自带了外部密钥
        if fwd_headers.get("authorization", "").strip() == f"Bearer {pairing_token}":
            fwd_headers.pop("authorization", None)
        body = await request.body()
        try:
            async with httpx.AsyncClient(
                timeout=httpx.Timeout(connect=15.0, read=120.0, write=30.0, pool=15.0),
                limits=httpx.Limits(max_keepalive_connections=0),
                follow_redirects=True,
            ) as client:
                upstream = await client.request(
                    method=request.method,
                    url=full_url,
                    headers=fwd_headers,
                    content=body if body else None,
                )
        except Exception as exc:
            return JSONResponse(status_code=502, content={"error": f"代理请求上游失败：{exc}"})

        skip_resp = {"connection", "transfer-encoding", "content-length", "content-encoding"}
        resp_headers = {k: v for k, v in upstream.headers.items() if k.lower() not in skip_resp}
        return Response(
            content=upstream.content,
            status_code=upstream.status_code,
            headers=resp_headers,
            media_type=upstream.headers.get("content-type"),
        )

    @app.post("/api/backends/chat-completions/status", dependencies=[Depends(verify_igs_auth)])
    async def st_compat_secondary_status(request: Request) -> JSONResponse:
        body = await request.json()
        custom_url = str(body.get("custom_url") or "").strip()
        if custom_url == "novelagy://acp":
            return JSONResponse({"data": [{"id": default_model}]})
        if not custom_url or not _is_safe_proxy_target(custom_url):
            return JSONResponse(status_code=400, content={"error": "请填写合法的副 LLM 地址"})
        base = custom_url.rstrip("/")
        models_url = base if base.endswith("/models") else f"{base}/models"
        headers: dict[str, str] = {}
        inc = body.get("custom_include_headers")
        if isinstance(inc, str):
            for line in inc.splitlines():
                if ":" in line:
                    k, v = line.split(":", 1)
                    headers[k.strip()] = v.strip()
        try:
            async with httpx.AsyncClient(timeout=20.0, limits=httpx.Limits(max_keepalive_connections=0)) as client:
                r = await client.get(models_url, headers=headers)
            return Response(content=r.content, status_code=r.status_code, media_type="application/json")
        except Exception as exc:
            return JSONResponse(status_code=502, content={"error": str(exc)})

    @app.post("/api/backends/chat-completions/generate", dependencies=[Depends(verify_igs_auth)])
    async def st_compat_secondary_generate(request: Request) -> Response:
        """兼容 IGS secondary-llm.js：支持自定义 OpenAI 兼容备用 API，也支持 novelagy://acp 直连本机 AGY。"""
        body = await request.json()
        custom_url = str(body.get("custom_url") or "").strip()
        messages = body.get("messages") or []

        if not custom_url or custom_url == "novelagy://acp":
            # 直接桥接 Antigravity ACP 执行轻量副任务（如写 DNA / 数值卡 / 等待 CG 写词）
            prompt_lines = [
                f"[{m.get('role', 'user')}]: {m.get('content', '')}"
                for m in messages
                if isinstance(m, dict)
            ]
            combined = "请严格按以下要求直接输出结果，不要输出多余寒暄：\n\n" + "\n\n".join(prompt_lines)
            out_chunks: list[str] = []
            async for ev in agent.stream_chat(
                local_conv_id=f"igs-aux-{int(time.time()*1000)}",
                prompt=combined,
                cwd=igs_store.root,
                agy_conversation_id=None,
                model=str(body.get("model") or default_model),
                effort="low",
            ):
                if ev.type == "text_delta":
                    out_chunks.append(str(ev.data.get("text") or ""))
                elif ev.type == "done" and not out_chunks and ev.data.get("response"):
                    out_chunks.append(str(ev.data["response"]))
            text = "".join(out_chunks).strip()
            return JSONResponse({"choices": [{"message": {"role": "assistant", "content": text}}]})

        if not _is_safe_proxy_target(custom_url):
            return JSONResponse(status_code=403, content={"error": "非法的副 LLM 地址"})

        endpoint = custom_url.rstrip("/")
        if not endpoint.endswith("/chat/completions"):
            endpoint += "/chat/completions"
        headers: dict[str, str] = {"Content-Type": "application/json"}
        inc = body.get("custom_include_headers")
        if isinstance(inc, str):
            for line in inc.splitlines():
                if ":" in line:
                    k, v = line.split(":", 1)
                    headers[k.strip()] = v.strip()
        payload = {
            "model": body.get("model") or "gpt-4o-mini",
            "messages": messages,
            "stream": False,
        }
        for opt in ("temperature", "max_tokens", "top_p"):
            if opt in body and body[opt] is not None:
                payload[opt] = body[opt]
        try:
            async with httpx.AsyncClient(
                timeout=httpx.Timeout(connect=15.0, read=120.0, write=30.0, pool=15.0),
                limits=httpx.Limits(max_keepalive_connections=0),
            ) as client:
                r = await client.post(endpoint, headers=headers, json=payload)
            return Response(content=r.content, status_code=r.status_code, media_type="application/json")
        except Exception as exc:
            return JSONResponse(status_code=502, content={"error": f"副 LLM 请求失败：{exc}"})
