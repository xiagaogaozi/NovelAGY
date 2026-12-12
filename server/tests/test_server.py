"""NovelAGY 电脑端 Bridge 自动化测试（完整覆盖存储/ACP/API/WS/导入/配音/门户分权/AGM/状态同步）。"""
from __future__ import annotations

import asyncio, io, json, sys, wave, zipfile
from pathlib import Path
from typing import Any, AsyncIterator

from fastapi.testclient import TestClient

SERVER_DIR = Path(__file__).resolve().parent.parent
if str(SERVER_DIR) not in sys.path:
    sys.path.insert(0, str(SERVER_DIR))

from agent_backend import AgentEvent, AgyAcpBackend, build_history_recovery_prompt, parse_acp_session_update  # noqa: E402
from audiobook_manager import has_speakable_content, write_silence_mp3  # noqa: E402
from colab_controller import ColabController  # noqa: E402
import config as cfg_mod  # noqa: E402
from main import create_app  # noqa: E402
from novel_store import NovelStore  # noqa: E402
from studio_auth import StudioUserStore  # noqa: E402
from tts_studio_web import create_tts_studio_app  # noqa: E402


class _MockAgentBackend:
    """模拟 AGY 流式输出，用于端到端 WebSocket 测试。"""

    def __init__(self) -> None:
        self.cancelled: list[str] = []

    async def list_models(self, force_refresh: bool = False) -> list[dict[str, str]]:
        return [{"id": "gemini-3-pro", "name": "Gemini 3 Pro"}, {"id": "flash", "name": "Gemini Flash"}]

    async def cancel(self, local_conv_id: str) -> bool:
        self.cancelled.append(local_conv_id)
        return True

    async def stream_chat(self, local_conv_id: str, prompt: str, cwd: Path, agy_conversation_id: str | None = None, model: str = "flash", effort: str = "medium") -> AsyncIterator[AgentEvent]:
        yield AgentEvent("thought_delta", {"text": "分析文风中..."})
        yield AgentEvent("tool_call", {"id": "tc_1", "name": "read_file", "args": {"path": "参考文风/样本.txt"}})
        yield AgentEvent("tool_result", {"id": "tc_1", "name": "read_file", "ok": True})
        yield AgentEvent("text_delta", {"text": "已为你重写该段落。"})
        yield AgentEvent("done", {"agy_conversation_id": agy_conversation_id or "agy-conv-999", "response": "已为你重写该段落。", "usage": {"total_tokens": 42}})


def _make_bridge(tmp_path: Path, token: str = "secret-token-123", **kw: Any) -> tuple[TestClient, dict[str, str]]:
    cfg = cfg_mod.ServerConfig(novels_root=kw.pop("novels_root", tmp_path), pairing_token=token, **kw)
    return TestClient(create_app(cfg, backend=_MockAgentBackend())), {"Authorization": f"Bearer {token}"}


def _write_wav(path: Path, rate: int = 16000, sec: int = 1) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(rate)
        wf.writeframes(b"\x00\x00" * rate * sec)


def _zip_bytes(entries: dict[str, str | bytes]) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as zf:
        for name, data in entries.items():
            zf.writestr(name, data)
    return buf.getvalue()


def _make_studio(tmp_path: Path, admin_pw: str = "AdminPass123!") -> tuple[ColabController, TestClient, dict[str, str]]:
    ctrl = ColabController(config_path=tmp_path / ".colab_config.json")
    ctrl.update_config({"tts_api_key": "internal-admin-secret", "tts_base_url": "http://127.0.0.1:19999"})
    ustore = StudioUserStore(tmp_path / ".studio_users.json")
    _, pw = ustore.ensure_admin("admin", admin_pw)
    assert pw == admin_pw
    client = TestClient(create_tts_studio_app(ctrl, user_store=ustore))
    tok = client.post("/portal-api/login", json={"username": "admin", "password": admin_pw}).json()["token"]
    return ctrl, client, {"Authorization": f"Bearer {tok}"}


def test_novel_store_sort_encoding_and_replace(tmp_path: Path) -> None:
    (tmp_path / "NovelAGY").mkdir()
    (tmp_path / ".hidden").mkdir()
    store = NovelStore(tmp_path, ignored_dirs={"NovelAGY"})
    p = store.create_project("测试小说")
    assert all((p.path / d).is_dir() for d in ("正文", "参考书籍与设定", "参考文风"))

    (p.path / "正文" / "第10章 终局.txt").write_text("第十章内容", encoding="utf-8")
    (p.path / "正文" / "第2章 起风.txt").write_bytes("夜色降临。\n夜色降临。\n主角推开门。".encode("gb18030"))
    (p.path / "正文" / "第1章 序幕.txt").write_text("第一章内容", encoding="utf-8-sig")

    projects = store.list_projects()
    assert [x.name for x in projects] == ["测试小说"] and projects[0].chapter_count == 3
    chapters = store.list_chapters("测试小说")
    assert [c.title for c in chapters] == ["第1章 序幕", "第2章 起风", "第10章 终局"]

    ch2_id = chapters[1].id
    _, text = store.read_chapter("测试小说", ch2_id)
    assert "主角推开门。" in text
    _, updated = store.replace_excerpt("测试小说", ch2_id, "夜色降临。", "暴雨倾盆。", offset_hint=text.index("夜色降临。", 1))
    assert updated == "夜色降临。\n暴雨倾盆。\n主角推开门。"


def test_parse_acp_session_update() -> None:
    evs1 = parse_acp_session_update({"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "思考中"}})
    assert len(evs1) == 1 and evs1[0].type == "thought_delta" and evs1[0].data["text"] == "思考中"
    evs2 = parse_acp_session_update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "你好"}})
    assert len(evs2) == 1 and evs2[0].type == "text_delta" and evs2[0].data["text"] == "你好"
    evs3 = parse_acp_session_update({"sessionUpdate": "tool_call", "toolCallId": "tc1", "title": "read_file", "rawInput": {"path": "正文/001.txt"}})
    assert len(evs3) == 1 and evs3[0].type == "tool_call" and evs3[0].data["name"] == "read_file"
    evs4 = parse_acp_session_update({"sessionUpdate": "tool_call_update", "toolCallId": "tc1", "status": "completed"})
    assert len(evs4) == 2 and evs4[0].type == "tool_result" and evs4[0].data["ok"] is True
    evs5 = parse_acp_session_update({"sessionUpdate": "tool_call", "toolCallId": "sub1", "title": "invoke_subagent", "rawInput": {"Role": "剧情梳理员", "Prompt": "通读史莱克天团"}})
    assert evs5[0].type == "subagent_update" and evs5[0].data["role"] == "剧情梳理员"


def test_api_auth_crud_and_ws_chat(tmp_path: Path) -> None:
    client, hdrs = _make_bridge(tmp_path, "secret-token-123")
    assert client.get("/api/health").status_code == 401
    assert client.get("/api/health", headers=hdrs).status_code == 200
    assert "<svg" in client.get("/api/local/pairing_info").json()["qr_svg"]
    assert client.get("/api/models", headers=hdrs).json()["models"][0]["id"] == "gemini-3-pro"

    assert client.post("/api/projects", json={"name": "新书"}, headers=hdrs).status_code == 200
    (tmp_path / "新书" / "正文" / "001_开篇.txt").write_text("风吹过窗棂。", encoding="utf-8")
    ch_id = client.get("/api/projects/新书/chapters", headers=hdrs).json()["chapters"][0]["id"]

    patch = client.patch("/api/projects/新书/chapters/replace", json={"chapter_id": ch_id, "original_text": "窗棂", "new_text": "古树", "offset_hint": 3}, headers=hdrs)
    assert patch.status_code == 200 and patch.json()["chapter"]["content"] == "风吹过古树。"

    sres = client.get("/api/projects/新书/search?q=古树", headers=hdrs).json()["results"]
    assert len(sres) == 1 and sres[0]["offset"] == 3
    rep = client.post("/api/projects/新书/replace_all", json={"find_text": "古树", "replace_text": "竹林"}, headers=hdrs)
    assert rep.status_code == 200 and rep.json()["replaced_count"] == 1
    assert (tmp_path / "新书" / "正文" / "001_开篇.txt").read_text(encoding="utf-8") == "风吹过竹林。"

    attach_path = client.post("/api/projects/新书/attachments", files={"file": ("card.txt", b"character lore", "text/plain")}, headers=hdrs).json()["attachment"]["path"]
    assert Path(attach_path).exists()
    extracted = client.post("/api/projects/新书/attachments", files={"file": ("lore.zip", _zip_bytes({"设定集.txt": "世界观内容"}), "application/zip")}, headers=hdrs).json()["attachment"]["extracted_paths"]
    assert len(extracted) == 1 and Path(extracted[0]).exists()

    conv_id = client.post("/api/projects/新书/conversations", json={"title": "第一卷讨论"}, headers=hdrs).json()["conversation"]["id"]
    with client.websocket_connect("/ws?token=secret-token-123") as ws:
        ws.send_text(json.dumps({"type": "chat.send", "project_id": "新书", "conversation_id": conv_id, "client_message_id": "msg-user-1", "text": "帮我润色", "attachment_paths": [attach_path], "display_attachments": ["lore.zip (1文件)"]}))
        evs = []
        while True:
            m = json.loads(ws.receive_text())
            if m.get("type") == "chat.event":
                evs.append(m["event"])
                if m["event"] in ("done", "error"):
                    break
        assert evs == ["status", "thought_delta", "tool_call", "tool_result", "text_delta", "done"]

    hist = client.get(f"/api/projects/新书/conversations/{conv_id}", headers=hdrs).json()["conversation"]
    assert hist["agy_conversation_id"] == "agy-conv-999" and len(hist["messages"]) == 2 and hist["messages"][0]["display_attachments"] == ["lore.zip (1文件)"]
    assert client.delete(f"/api/projects/新书/conversations/{conv_id}/messages/msg-user-1", headers=hdrs).status_code == 200
    assert len(client.get(f"/api/projects/新书/conversations/{conv_id}", headers=hdrs).json()["conversation"]["messages"]) == 1
    assert client.delete(f"/api/projects/新书/conversations/{conv_id}", headers=hdrs).status_code == 200
    assert client.get("/api/projects/新书/conversations", headers=hdrs).json()["conversations"] == []
    assert client.delete("/api/projects/新书", headers=hdrs).status_code == 200 and not (tmp_path / "新书").exists()


def test_acp_session_not_found_auto_recovery(tmp_path: Path) -> None:
    """当旧 ACP sessionId 失效报 Session not found 时，应优先 session/load 或自动新建并注入历史上下文重试。"""
    recovery = build_history_recovery_prompt("继续写第二章", "测试书", tmp_path, [{"role": "user", "text": "第一章写完了"}, {"role": "assistant", "text": "好的"}])

    async def _fake_start() -> None:
        return None

    async def _collect(b: AgyAcpBackend, cid: str, sid: str) -> list[AgentEvent]:
        return [ev async for ev in b.stream_chat(local_conv_id=cid, prompt="继续写第二章", cwd=tmp_path, agy_conversation_id=sid, model="gemini-4-neon-high", recovery_prompt=recovery)]

    # 场景 1：session/load 不可用 -> 自动 session/new + recovery_prompt
    b1, calls = AgyAcpBackend(default_cwd=tmp_path), []
    b1._local_to_acp_session["conv-1"] = "stale-session-uuid"

    async def _rpc1(method: str, params: dict[str, Any], timeout: float = 60.0) -> dict[str, Any]:
        calls.append((method, params))
        if method in ("session/set_model", "session/prompt") and params.get("sessionId") == "stale-session-uuid":
            raise RuntimeError("Session not found: stale-session-uuid")
        if method == "session/load":
            raise RuntimeError("not found on disk")
        if method == "session/new":
            return {"sessionId": "fresh-session-uuid"}
        if method == "session/prompt" and (q := b1._session_queues.get("fresh-session-uuid")):
            await q.put(AgentEvent("text_delta", {"text": "已自动恢复会话"}))
            return {"usage": {"total_tokens": 10}}
        return {}

    b1.start, b1._rpc = _fake_start, _rpc1  # type: ignore[method-assign]
    evs1 = asyncio.run(_collect(b1, "conv-1", "stale-session-uuid"))
    assert [e.type for e in evs1] == ["text_delta", "done"] and evs1[-1].data["agy_conversation_id"] == "fresh-session-uuid"
    assert b1._local_to_acp_session["conv-1"] == "fresh-session-uuid"
    pcalls = [p for m, p in calls if m == "session/prompt"]
    assert len(pcalls) == 1 and "会话自动续接上下文" in pcalls[0]["prompt"][0]["text"]

    # 场景 2：硬盘保留原会话 -> session/load 恢复原 sessionId
    b2, loaded = AgyAcpBackend(default_cwd=tmp_path), {"done": False}
    b2._local_to_acp_session["conv-2"] = "persisted-uuid"

    async def _rpc2(method: str, params: dict[str, Any], timeout: float = 60.0) -> dict[str, Any]:
        if method == "session/set_model" and not loaded["done"]:
            raise RuntimeError("Session not found: persisted-uuid")
        if method == "session/load":
            loaded["done"] = True
            return {"sessionId": "persisted-uuid"}
        if method == "session/prompt" and (q := b2._session_queues.get("persisted-uuid")):
            await q.put(AgentEvent("text_delta", {"text": "原会话已恢复"}))
            return {"usage": {"total_tokens": 5}}
        return {}

    b2.start, b2._rpc = _fake_start, _rpc2  # type: ignore[method-assign]
    evs2 = asyncio.run(_collect(b2, "conv-2", "persisted-uuid"))
    assert [e.type for e in evs2] == ["text_delta", "done"] and evs2[-1].data["agy_conversation_id"] == "persisted-uuid"


def test_import_txt_and_epub_book(tmp_path: Path) -> None:
    """验证 GB18030 TXT 与 EPUB 导入分章、防重名及非法格式拒绝。"""
    client, hdrs = _make_bridge(tmp_path, "tok-import")
    txt_raw = (
        "这是一段长度超过二十个字的开篇内容简介，用于测试序言保留逻辑。\n\n序章 风起云涌\n黑云压城，少年站在雨夜屋檐下。\n\n"
        "第一章 初入江湖\n\u3000\u3000清晨的露水打湿了青石板路。\n\u3000\u3000街角茶摊刚升起一缕青烟。\n\n第二章 夜探古寺\n    残月如钩，庙门吱呀一声被推开。\n"
    ).encode("gb18030")
    r_txt = client.post("/api/projects/import", files={"file": ("雪中剑行.txt", txt_raw, "text/plain")}, headers=hdrs).json()
    assert r_txt["project"]["name"] == "雪中剑行" and r_txt["imported_chapters"] == 4
    chs = client.get("/api/projects/雪中剑行/chapters", headers=hdrs).json()["chapters"]
    assert [c["title"] for c in chs] == ["序言", "序章 风起云涌", "第一章 初入江湖", "第二章 夜探古寺"]
    assert client.get("/api/projects/雪中剑行/chapters/content", params={"chapter_id": chs[2]["id"]}, headers=hdrs).json()["chapter"]["content"] == "第一章 初入江湖\n\n清晨的露水打湿了青石板路。\n\n街角茶摊刚升起一缕青烟。"
    assert client.post("/api/projects/import", files={"file": ("雪中剑行.txt", txt_raw, "text/plain")}, headers=hdrs).json()["project"]["name"] == "雪中剑行 (2)"

    epub_raw = _zip_bytes({
        "META-INF/container.xml": '<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>',
        "OEBPS/content.opf": '<?xml version="1.0" encoding="utf-8"?><package xmlns="http://www.idpf.org/2007/opf" version="2.0"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>星海漂流记</dc:title></metadata><manifest><item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/><item id="c2" href="ch2.xhtml" media-type="application/xhtml+xml"/></manifest><spine toc="ncx"><itemref idref="c1"/><itemref idref="c2"/></spine></package>',
        "OEBPS/toc.ncx": '<?xml version="1.0" encoding="utf-8"?><ncx xmlns="http://www.daisy.org/z3986/2005/ncx/"><navMap><navPoint id="p1"><navLabel><text>启程之前</text></navLabel><content src="ch1.xhtml"/></navPoint><navPoint id="p2"><navLabel><text>穿越星门</text></navLabel><content src="ch2.xhtml"/></navPoint></navMap></ncx>',
        "OEBPS/ch1.xhtml": "<html><head><title>1</title><style>p{color:red}</style></head><body><h1>启程之前</h1><p>飞船引擎发出了低沉的轰鸣声，远方星云闪烁着幽蓝光芒。</p></body></html>",
        "OEBPS/ch2.xhtml": "<html><body><h1>穿越星门</h1><p>跃迁倒计时归零，舱窗外的星光瞬间拉成了银色的长线。</p></body></html>",
    })
    r_ep = client.post("/api/projects/import", files={"file": ("star.epub", epub_raw, "application/epub+zip")}, headers=hdrs).json()
    assert r_ep["project"]["name"] == "星海漂流记" and r_ep["imported_chapters"] == 2
    echs = client.get("/api/projects/星海漂流记/chapters", headers=hdrs).json()["chapters"]
    assert [c["title"] for c in echs] == ["启程之前", "穿越星门"]
    c1 = client.get("/api/projects/星海漂流记/chapters/content", params={"chapter_id": echs[0]["id"]}, headers=hdrs).json()["chapter"]["content"]
    assert c1.splitlines()[0] == "启程之前" and "飞船引擎" in c1 and "color:red" not in c1
    assert client.post("/api/projects/import", files={"file": ("notes.pdf", b"%PDF-1.4", "application/pdf")}, headers=hdrs).status_code == 400


def test_audiobook_import_manifest_and_colab_status(tmp_path: Path) -> None:
    """验证离线配音单章/ZIP 导入、时间轴清单、音频下载与 Colab/音色工坊接口。"""
    client, hdrs = _make_bridge(tmp_path, "tok-ab")
    assert client.post("/api/projects", json={"name": "听书测试"}, headers=hdrs).status_code == 200
    (tmp_path / "听书测试" / "正文" / "0001_第一章 启程.txt").write_text("第一章 启程\n\n少年背起行囊，走出山村。\n远处钟声悠扬。", encoding="utf-8")
    (tmp_path / "听书测试" / "正文" / "0002_第二章 风雨.txt").write_text("第二章 风雨\n\n夜雨倾盆，石阶湿滑。", encoding="utf-8")
    chs = client.get("/api/projects/听书测试/chapters", headers=hdrs).json()["chapters"]
    fake_mp3 = b"ID3\x03\x00\x00\x00\x00\x00\x00" + (b"\xff\xfb\x90\x00" * 400)

    assert client.post("/api/projects/听书测试/audiobook/import", params={"chapter_id": chs[0]["id"], "voice": "mucheng"}, files={"file": ("ch1.mp3", fake_mp3, "audio/mpeg")}, headers=hdrs).json()["imported_count"] == 1
    manifest = {"version": 1, "chapter_id": chs[1]["id"], "chapter_title": chs[1]["title"], "voice": "mucheng", "speed": 1.0, "duration_ms": 5000, "segments": [{"id": 0, "char_start": 0, "char_len": 6, "start_ms": 0, "end_ms": 1500, "text": "第二章 风雨"}, {"id": 1, "char_start": 8, "char_len": 10, "start_ms": 1500, "end_ms": 5000, "text": "夜雨倾盆，石阶湿滑。"}]}
    zraw = _zip_bytes({"ch2/manifest.json": json.dumps(manifest, ensure_ascii=False), "ch2/audio.mp3": fake_mp3})
    assert client.post("/api/projects/听书测试/audiobook/import", files={"file": ("book_audio.zip", zraw, "application/zip")}, headers=hdrs).json()["imported_count"] == 1
    assert len(client.get("/api/projects/听书测试/audiobook/status", headers=hdrs).json()["ready_chapter_ids"]) == 2

    m1 = client.get("/api/projects/听书测试/audiobook/chapter/manifest", params={"chapter_id": chs[0]["id"]}, headers=hdrs).json()["manifest"]
    assert m1["voice"] == "mucheng" and len(m1["segments"]) == 3 and m1["segments"][0]["char_start"] == 0
    aud = client.get("/api/projects/听书测试/audiobook/chapter/audio", params={"chapter_id": chs[1]["id"]}, headers=hdrs)
    assert aud.status_code == 200 and len(aud.content) == len(fake_mp3)

    cst = client.get("/api/colab/status", headers=hdrs).json()
    assert "online" in cst and "power_state" in cst
    assert client.post("/api/colab/voices/clone", params={"voice_id": "../bad!"}, files={"file": ("a.wav", b"RIFF" + b"\x00" * 512, "audio/wav")}, headers=hdrs).status_code == 400
    assert isinstance(client.get("/api/colab/voices", headers=hdrs).json().get("voices"), list)
    assert client.get("/api/colab/voices/nonexistent_voice/audio", headers=hdrs).status_code == 404


def test_acp_large_json_line_and_reader_recovery(tmp_path: Path) -> None:
    """验证 ACP 读循环安全处理 >100KB 超长 JSON-RPC 行并清理僵尸子进程句柄。"""
    backend = AgyAcpBackend(default_cwd=tmp_path)

    async def run() -> None:
        reader = asyncio.StreamReader(limit=64 * 1024 * 1024)
        payload = (json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "sid-big", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "甲" * 40000}}}}, ensure_ascii=False) + "\n").encode("utf-8")
        assert len(payload) > 100000
        reader.feed_data(payload)
        reader.feed_eof()
        terminated = {"flag": False}

        class _FakeProc:
            returncode = None
            stdout = reader
            def terminate(self) -> None: terminated["flag"] = True

        q: asyncio.Queue[AgentEvent | None] = asyncio.Queue()
        backend._proc, backend._session_queues["sid-big"], backend._local_to_acp_session["c1"] = _FakeProc(), q, "sid-big"  # type: ignore[assignment]
        await backend._read_loop()
        ev = await q.get()
        assert ev is not None and ev.type == "text_delta" and len(ev.data["text"]) == 40000 and await q.get() is None
        assert terminated["flag"] is True and backend._proc is None and backend._local_to_acp_session == {}

    asyncio.run(run())


def test_tts_studio_web_auth_isolation_and_delete_excerpt(tmp_path: Path) -> None:
    """验证账号分权门户隔离、高危运维路由 403 拦截以及正文一键删除收敛空行。"""
    _, client, adm_h = _make_studio(tmp_path)
    home = client.get("/")
    assert home.status_code == 200 and "Drama 3 TTS 门户" in home.text and "/v1/tts" in home.text and "/v1/audio/speech" in home.text
    assert client.get("/portal-api/me").status_code == 401 and client.get("/portal-api/keys").status_code == 401
    assert client.post("/portal-api/register").status_code == 404
    assert client.post("/portal-api/login", json={"username": "admin", "password": "wrong"}).status_code == 401

    assert client.post("/portal-api/admin/users", headers=adm_h, json={"username": "alice", "password": "AlicePass999", "display_name": "朋友A", "max_keys": 2}).json()["user"]["role"] == "user"
    adm_kid = client.post("/portal-api/keys", headers=adm_h, json={"name": "管理员自用", "role": "voice_upload"}).json()["key"]["id"]

    alice_h = {"Authorization": f"Bearer {client.post('/portal-api/login', json={'username': 'alice', 'password': 'AlicePass999'}).json()['token']}"}
    assert client.get("/portal-api/admin/users", headers=alice_h).status_code == 403
    assert client.post("/portal-api/admin/users", headers=alice_h, json={"username": "bob", "password": "BobPass123"}).status_code == 403
    assert client.get("/portal-api/keys", headers=alice_h).json()["keys"] == []

    uk = client.post("/portal-api/keys", headers=alice_h, json={"name": "我的手机", "role": "admin"}).json()["key"]
    assert uk["role"] == "tts_only"
    assert client.delete(f"/portal-api/keys/{adm_kid}", headers=alice_h).status_code == 403
    assert client.delete(f"/portal-api/keys/{uk['id']}", headers=alice_h).status_code == 200

    for m, path in (("POST", "/v1/admin/shutdown"), ("POST", "/v1/admin/reload-server"), ("GET", "/v1/admin/logs"), ("POST", "/v1/admin/config"), ("POST", "/v1/admin/queue/clear"), ("POST", "/v1/admin/cache/clear"), ("GET", "/v1/admin/status")):
        assert client.request(m, path, headers=adm_h).status_code == 403
    assert client.post("/api/colab/start", headers=adm_h).status_code == 404 and client.get("/api/projects", headers=adm_h).status_code == 404

    nroot = tmp_path / "novels"
    (nroot / "书A").mkdir(parents=True)
    (nroot / "书A" / "第1章.txt").write_text("第一段。\n\n要删除的整段。\n\n第三段。\n", encoding="utf-8")
    assert NovelStore(nroot).replace_excerpt("书A", "第1章.txt", "要删除的整段。", "")[1] == "第一段。\n\n第三段。\n"


def test_tts_portal_key_sync_voice_rename_and_direct_public_upload(tmp_path: Path) -> None:
    """验证内部 Key 同步接口、公共库免审核直传、修改音色 ID 与中文显示名。"""
    ctrl, client, adm_h = _make_studio(tmp_path, "AdminPassword99!")
    ad, sync_secret = ctrl._assets_dir(), "sync_test_secret_123456"
    ad.mkdir(parents=True, exist_ok=True)
    (ad / "drama3_config.json").write_text(json.dumps({"vps_keys_sync_secret": sync_secret, "custom_domain": "https://tts.nailong.win"}), encoding="utf-8")
    ctrl._prepare_reference_wav = lambda raw, fn, out, s=None, e=None: (_write_wav(out, 44100, 3), 3.0)[1]  # type: ignore[method-assign]

    assert client.post("/portal-api/admin/users", headers=adm_h, json={"username": "bob", "password": "BobPassword99!", "display_name": "小博", "can_upload_voice": True}).status_code == 200
    bob_h = {"Authorization": f"Bearer {client.post('/portal-api/login', json={'username': 'bob', 'password': 'BobPassword99!'}).json()['token']}"}

    assert client.post("/portal-api/keys", headers=bob_h, json={"name": "测试手机"}).status_code == 200
    assert client.get("/internal/drama3-keys").status_code == 401 and client.get("/internal/drama3-keys", headers={"X-Sync-Secret": "wrong"}).status_code == 401
    keys = client.get("/internal/drama3-keys", headers={"X-Sync-Secret": sync_secret}).json()["keys"]
    assert len(keys) == 1 and keys[0]["key"].startswith("sk-d3-") and keys[0]["role"] == "tts_only" and keys[0]["enabled"] is True

    assert client.post("/portal-api/voices/upload?voice_id=bob_pub_1&display_name=小博公共音&target=public_direct&transcript=你好世界", headers=bob_h, files={"file": ("s.wav", b"RIFF" + b"0" * 512, "audio/wav")}).status_code == 200
    assert (ad / "drama3_fast" / "bob_pub_1.wav").is_file()
    assert any(v["voice_id"] == "bob_pub_1" and v["display_name"] == "小博公共音" for v in client.get("/portal-api/voices", headers=bob_h).json()["public"])

    assert client.patch("/portal-api/voices/public/bob_pub_1", headers=bob_h, json={"new_voice_id": "bob_pub_renamed", "display_name": "小博新显示名"}).status_code == 200
    assert not (ad / "drama3_fast" / "bob_pub_1.wav").is_file() and (ad / "drama3_fast" / "bob_pub_renamed.wav").is_file()
    assert any(v["voice_id"] == "bob_pub_renamed" and v["display_name"] == "小博新显示名" for v in client.get("/portal-api/voices", headers=bob_h).json()["public"])

    assert client.post("/portal-api/voices/upload?voice_id=bob_priv_1&display_name=私有原名&target=private&transcript=私有台词", headers=bob_h, files={"file": ("s.wav", b"RIFF" + b"0" * 512, "audio/wav")}).status_code == 200
    assert client.patch("/portal-api/voices/private/bob_priv_1", headers=bob_h, json={"new_voice_id": "bob_priv_2", "display_name": "私有新名"}).status_code == 200
    assert client.post("/portal-api/voices/private/bob_priv_2/submit-public", headers=bob_h, json={"display_name": "直发公共新名"}).status_code == 200
    assert (ad / "drama3_fast" / "bob_priv_2.wav").is_file()


def test_persistent_token_survives_plugin_dir_wipe_and_health_reports_version(tmp_path: Path, monkeypatch) -> None:
    """验证配对 Token 双份持久化与 /api/health 返回 plugin_version。"""
    plugin_tok, home_tok = tmp_path / "plugin" / ".pairing_token", tmp_path / "home" / ".novelagy" / "pairing_token"
    monkeypatch.delenv("NOVELAGY_TOKEN", raising=False)
    monkeypatch.setattr(cfg_mod, "TOKEN_FILE", plugin_tok)
    monkeypatch.setattr(cfg_mod, "PERSISTENT_TOKEN_FILE", home_tok)

    tok1 = cfg_mod.load_or_create_token()
    assert tok1 and plugin_tok.read_text(encoding="utf-8").strip() == tok1 and home_tok.read_text(encoding="utf-8").strip() == tok1
    plugin_tok.unlink()
    assert cfg_mod.load_or_create_token() == tok1 and plugin_tok.read_text(encoding="utf-8").strip() == tok1

    client, hdrs = _make_bridge(tmp_path, tok1, novels_root=tmp_path / "novels")
    body = client.get("/api/health", headers=hdrs).json()
    assert body["status"] == "ok" and isinstance(body.get("plugin_version"), str) and body["plugin_version"] != ""


def test_agm_account_switch_syncs_agy_cli_token_and_fingerprint(tmp_path: Path, monkeypatch) -> None:
    """验证 Antigravity-Manager 切号自动同步 agy-cli 凭证并更新账号指纹。"""
    oauth_file, agm_dir = tmp_path / "antigravity-oauth-token", tmp_path / "agm"
    oauth_file.write_text(json.dumps({"token": {"access_token": "old-access", "token_type": "Bearer", "refresh_token": "old-refresh", "expiry": "2026-12-10T20:00:00Z", "expires_in": 3599}, "auth_method": "consumer", "id_token_email": "old@example.com"}), encoding="utf-8")
    (agm_dir / "accounts").mkdir(parents=True)
    (agm_dir / "accounts.json").write_text(json.dumps({"current_account_id": "acc-1", "accounts": [{"id": "acc-1"}, {"id": "acc-2"}]}), encoding="utf-8")
    (agm_dir / "accounts" / "acc-2.json").write_text(json.dumps({"id": "acc-2", "email": "new@example.com", "token": {"access_token": "new-access", "refresh_token": "new-refresh", "token_type": "Bearer", "expiry_timestamp": 1796910000, "expires_in": 3599}}), encoding="utf-8")
    monkeypatch.setenv("NOVELAGY_AGY_OAUTH_FILE", str(oauth_file))
    monkeypatch.setenv("NOVELAGY_AGM_DATA_DIR", str(agm_dir))

    backend = AgyAcpBackend()
    fp1 = backend._read_account_fingerprint()
    assert backend._sync_from_agm_if_changed() is False
    assert json.loads(oauth_file.read_text(encoding="utf-8"))["id_token_email"] == "old@example.com"

    (agm_dir / "accounts.json").write_text(json.dumps({"current_account_id": "acc-2", "accounts": [{"id": "acc-1"}, {"id": "acc-2"}]}), encoding="utf-8")
    assert backend._sync_from_agm_if_changed() is True
    synced = json.loads(oauth_file.read_text(encoding="utf-8"))
    assert synced["id_token_email"] == "new@example.com" and synced["token"]["refresh_token"] == "new-refresh" and synced["auth_method"] == "consumer"
    assert backend._read_account_fingerprint() != fp1


def test_user_state_sync_batch_chapters_and_full_voice_scan(tmp_path: Path) -> None:
    """验证跨重装云端状态同步、批量读章、全子目录音色扫描与纯标点静音跳过。"""
    state_file = tmp_path / "user_state.json"
    client, hdrs = _make_bridge(tmp_path, "tok-v133", novels_root=tmp_path / "novels", user_state_file=state_file)
    assert client.get("/api/user_state", headers=hdrs).json()["state"]["reader_progress"] == {}

    assert client.put("/api/user_state", headers=hdrs, json={
        "tts_config": {"config": {"mode": "fish_self_hosted", "selfHostedBaseURL": "https://tts.nailong.win"}, "updated_at": 200.0},
        "reader_progress": {"蛊真人": {"chapter_id": "正文/0010_第十章.txt", "page": 3, "char_offset": 420, "updated_at": 200.0}},
        "bookmarks": {"蛊真人": {"items": [{"id": "bm1", "chapterId": "正文/0010_第十章.txt", "chapterTitle": "第十章", "charOffset": 420, "excerpt": "测试摘录", "createdAt": 200.0}], "updated_at": 200.0}},
    }).status_code == 200 and state_file.is_file()

    assert client.put("/api/user_state", headers=hdrs, json={"reader_progress": {"蛊真人": {"chapter_id": "正文/0001_第一章.txt", "page": 0, "char_offset": 0, "updated_at": 100.0}}}).status_code == 200
    st = client.get("/api/user_state", headers=hdrs).json()["state"]
    assert st["reader_progress"]["蛊真人"]["chapter_id"] == "正文/0010_第十章.txt"
    assert st["tts_config"]["config"]["selfHostedBaseURL"] == "https://tts.nailong.win" and len(st["bookmarks"]["蛊真人"]["items"]) == 1

    assert client.post("/api/projects", json={"name": "长篇测试"}, headers=hdrs).status_code == 200
    for i in range(1, 6):
        (tmp_path / "novels" / "长篇测试" / "正文" / f"{i:04d}_第{i}章.txt").write_text(f"第{i}章\n\n这是第{i}章正文内容。", encoding="utf-8")
    chs = client.get("/api/projects/长篇测试/chapters", headers=hdrs).json()["chapters"]
    bchs = client.post("/api/projects/长篇测试/chapters/batch", headers=hdrs, json={"chapter_ids": [chs[0]["id"], chs[2]["id"], chs[4]["id"], "不存在.txt"]}).json()["chapters"]
    assert [c["id"] for c in bchs] == [chs[0]["id"], chs[2]["id"], chs[4]["id"]] and "第3章正文内容" in bchs[1]["content"]

    ctrl = ColabController(tmp_path / ".colab_config.json")
    ad = ctrl._assets_dir()
    for p in (ad / "root_voice.wav", ad / "drama3_fast" / "furina_cn.wav", ad / "public_hub" / "hub_hero.wav", ad / "private_voices" / "my_priv.wav"):
        _write_wav(p)
    (ad / "voices_meta.json").write_text(json.dumps({"furina_cn": {"display_name": "芙宁娜"}}, ensure_ascii=False), encoding="utf-8")
    (ad / "private_voices" / "private_meta.json").write_text(json.dumps({"my_priv": {"display_name": "私人音色"}}, ensure_ascii=False), encoding="utf-8")

    by_id = {v["voice_id"]: v for v in ctrl.list_custom_voices()}
    assert set(by_id) == {"root_voice", "furina_cn", "hub_hero", "my_priv"}
    assert by_id["furina_cn"]["display_name"] == "芙宁娜" and by_id["furina_cn"]["source"] == "builtin"
    assert by_id["my_priv"]["display_name"] == "私人音色" and by_id["my_priv"]["source"] == "private"
    assert ctrl.get_custom_voice_audio_path("furina_cn") == ad / "drama3_fast" / "furina_cn.wav"
    assert ctrl.get_custom_voice_audio_path("my_priv") == ad / "private_voices" / "my_priv.wav"

    assert all(not has_speakable_content(s) for s in ("……", "......", "“……”", "——", "？！", "  ***  ", "。。。"))
    assert all(has_speakable_content(s) for s in ("你好", "……嗯。", "123", "A...", "「……」他说。"))
    silent_mp3 = tmp_path / "pause.mp3"
    write_silence_mp3(silent_mp3, 0.45)
    assert silent_mp3.is_file() and silent_mp3.stat().st_size > 256


def test_colab_three_layer_keepalive_token_refresh_and_control_ping(tmp_path: Path, monkeypatch) -> None:
    import asyncio, time
    from colab_controller import _JupyterProxy

    ctrl = ColabController(tmp_path / ".colab_config.json")
    ctrl._active_endpoint = "gpu-l4-test-ep"
    ctrl._proxy_url = "https://8080-test.colab.dev"
    ctrl._proxy_token = "old-token"
    ctrl._proxy_token_expires_at = time.time() - 10.0

    calls: list[str] = []

    async def fake_control_get(url: str, timeout: float = 15.0) -> tuple[int, str]:
        calls.append(url)
        if "/keep-alive/" in url:
            return 200, ""
        if "runtime-proxy-token" in url:
            return 200, ")]}'\n" + json.dumps({"token": "new-token-xyz", "tokenExpiresInSeconds": 3600, "url": "https://8080-test.colab.dev"})
        return 200, ")]}'\n" + json.dumps({"assignments": []})

    monkeypatch.setattr(ctrl, "_colab_control_get", fake_control_get)

    async def run_checks() -> None:
        assert await ctrl._ping_control_plane_keepalive("gpu-l4-test-ep") == "ok"
        assert ctrl._last_control_keepalive_at > 0
        refreshed = await ctrl._refresh_proxy_token("gpu-l4-test-ep")
        assert refreshed is not None
        assert refreshed[1] == "new-token-xyz"
        assert ctrl._proxy_token == "new-token-xyz"
        assert ctrl._proxy_token_expires_at > time.time() + 3000

        class _Resp:
            def __init__(self, code: int, body: dict | None = None):
                self.status_code = code
                self._body = body or {}

            def json(self):
                return self._body

        class _FakeHTTP:
            def __init__(self, codes: list[int]):
                self._codes = list(codes)

            async def get(self, url: str, headers=None, timeout=None):
                if url.endswith("/api/status"):
                    return _Resp(200)
                c = self._codes.pop(0)
                return _Resp(c, {"execution_state": "busy"} if c == 200 else {})

        jp = _JupyterProxy(_FakeHTTP([401, 404, 200]), "https://8080-test.colab.dev", "old-token")
        assert await jp.kernel_state("k1") == "token_expired"
        assert await jp.kernel_state("k1") == "kernel_gone"
        jp.update_proxy("https://8080-test.colab.dev", "new-token-xyz")
        assert jp.hdrs["X-Colab-Runtime-Proxy-Token"] == "new-token-xyz"
        assert await jp.kernel_state("k1") == "busy"

    asyncio.run(run_checks())
    assert any("/tun/m/gpu-l4-test-ep/keep-alive/?authuser=0" in u for u in calls)
    assert any("/tun/m/runtime-proxy-token?endpoint=gpu-l4-test-ep" in u for u in calls)


def test_colab_cold_start_retry_and_cross_24h_auto_restart(tmp_path: Path, monkeypatch) -> None:
    import asyncio, httpx
    from colab_controller import _JupyterProxy

    class _Resp:
        def __init__(self, code: int, body=None):
            self.status_code = code
            self._body = body

        def json(self):
            return self._body

    class _FlakyHTTP:
        def __init__(self):
            self.put_calls = 0
            self.get_k_calls = 0

        async def get(self, url: str, headers=None, timeout=None):
            if url.endswith("/api/contents"):
                return _Resp(200, {"content": [{"name": "content"}]})
            if url.endswith("/api/kernels"):
                self.get_k_calls += 1
                if self.get_k_calls == 1:
                    raise httpx.ReadTimeout("")
                return _Resp(200, [{"id": "kern-1234"}])
            return _Resp(200, {})

        async def put(self, url: str, headers=None, json=None, timeout=None):
            self.put_calls += 1
            if self.put_calls == 1:
                raise httpx.ReadTimeout("")
            return _Resp(201, {})

    async def fast_sleep(_sec: float) -> None:
        return None

    monkeypatch.setattr(asyncio, "sleep", fast_sleep)

    async def run_all() -> None:
        fh = _FlakyHTTP()
        jp = _JupyterProxy(fh, "https://8080-test.colab.dev", "tok")
        await jp.mkdir("drama3_voices", retries=3)
        assert fh.put_calls == 2
        kid = await jp.ensure_kernel(retries=3)
        assert kid == "kern-1234" and fh.get_k_calls == 2

        ctrl = ColabController(tmp_path / ".colab_config.json")
        ctrl.update_config({"auto_restart_on_reclaim": True})
        ctrl._config["last_known_cu_balance"] = 50.0
        ctrl._set_desired_running(True)
        assert ctrl._can_auto_restart() is True

        started: list[bool] = []

        async def fake_probe(timeout: float = 4.0):
            return None

        async def fake_start(wait_ready: bool = False):
            started.append(wait_ready)
            ctrl._set_power("running", "ok")
            return {"started": True}

        monkeypatch.setattr(ctrl, "probe_tts_health", fake_probe)
        monkeypatch.setattr(ctrl, "start_colab", fake_start)
        ctrl._schedule_auto_restart("test_24h", delay_sec=0.0)
        assert ctrl._auto_restart_task is not None
        await ctrl._auto_restart_task
        assert started == [True]

        # Manual shutdown clears desired_running and prevents auto-restart
        async def fake_unassign() -> int:
            return 0

        monkeypatch.setattr(ctrl, "_unassign_all_runtimes", fake_unassign)
        await ctrl.shutdown_colab()
        assert ctrl._config.get("desired_running") is False
        assert ctrl._can_auto_restart() is False

    asyncio.run(run_all())



def test_inplace_chapter_edit_invalidates_index_and_refresh_query_rescans(tmp_path: Path) -> None:
    """验证就地修改已有章节文件（目录 mtime 不变）后，缓存失效与 ?refresh=true 均能刷新 updated_at 与内容。"""
    import os

    novels_root = tmp_path / "novels"
    store = NovelStore(novels_root)
    proj = store.create_project("热改测试")
    ch_file = proj.path / "正文" / "第001章 序幕.txt"
    ch_file.write_text("旧版第一章正文内容。", encoding="utf-8")

    chs1 = store.list_chapters("热改测试")
    assert len(chs1) == 1 and chs1[0].char_count == len("旧版第一章正文内容。")

    # 就地覆写已有文件，目录 mtime 不变，显式推进文件 mtime
    ch_file.write_text("全新改写后的第一章内容，字数变长了很多。", encoding="utf-8")
    st = ch_file.stat()
    os.utime(ch_file, ns=(st.st_atime_ns, st.st_mtime_ns + 5_000_000_000))

    # 模拟 watcher 触发 invalidate_chapter_cache：即使 SQLite meta.dir_sig 未变也必须重扫
    store.invalidate_chapter_cache("热改测试")
    chs2 = store.list_chapters("热改测试")
    assert chs2[0].updated_at > chs1[0].updated_at
    assert chs2[0].char_count == len("全新改写后的第一章内容，字数变长了很多。")

    # 模拟未触发 watcher 时客户端显式请求 ?refresh=true 强制重扫
    client, hdrs = _make_bridge(tmp_path, "tok-refresh", novels_root=novels_root)
    r1 = client.get("/api/projects/热改测试/chapters", headers=hdrs).json()["chapters"]
    ch_file.write_text("第三次就地改写正文。", encoding="utf-8")
    st2 = ch_file.stat()
    os.utime(ch_file, ns=(st2.st_atime_ns, st2.st_mtime_ns + 5_000_000_000))
    r2 = client.get("/api/projects/热改测试/chapters", params={"refresh": "true"}, headers=hdrs).json()["chapters"]
    assert r2[0]["updated_at"] > r1[0]["updated_at"]
    assert r2[0]["char_count"] == len("第三次就地改写正文。")


