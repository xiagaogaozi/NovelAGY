"""NovelAGY 电脑端 Bridge 自动化测试。"""

from __future__ import annotations

import json
import sys
from pathlib import Path
from typing import AsyncIterator

from fastapi.testclient import TestClient

SERVER_DIR = Path(__file__).resolve().parent.parent
if str(SERVER_DIR) not in sys.path:
    sys.path.insert(0, str(SERVER_DIR))

from agent_backend import AgentEvent, parse_acp_session_update  # noqa: E402
from config import ServerConfig  # noqa: E402
from main import create_app  # noqa: E402
from novel_store import NovelStore  # noqa: E402


class _MockAgentBackend:
    """模拟 AGY 流式输出，用于端到端 WebSocket 测试。"""

    def __init__(self) -> None:
        self.cancelled: list[str] = []

    async def list_models(self, force_refresh: bool = False) -> list[dict[str, str]]:
        return [
            {"id": "gemini-3-pro", "name": "Gemini 3 Pro"},
            {"id": "flash", "name": "Gemini Flash"},
        ]

    async def cancel(self, local_conv_id: str) -> bool:
        self.cancelled.append(local_conv_id)
        return True

    async def stream_chat(
        self,
        local_conv_id: str,
        prompt: str,
        cwd: Path,
        agy_conversation_id: str | None = None,
        model: str = "flash",
        effort: str = "medium",
    ) -> AsyncIterator[AgentEvent]:
        yield AgentEvent("thought_delta", {"text": "分析文风中..."})
        yield AgentEvent("tool_call", {"id": "tc_1", "name": "read_file", "args": {"path": "参考文风/样本.txt"}})
        yield AgentEvent("tool_result", {"id": "tc_1", "name": "read_file", "ok": True})
        yield AgentEvent("text_delta", {"text": "已为你重写该段落。"})
        yield AgentEvent(
            "done",
            {
                "agy_conversation_id": agy_conversation_id or "agy-conv-999",
                "response": "已为你重写该段落。",
                "usage": {"total_tokens": 42},
            },
        )


def test_novel_store_sort_encoding_and_replace(tmp_path: Path) -> None:
    (tmp_path / "NovelAGY").mkdir()
    (tmp_path / ".hidden").mkdir()

    store = NovelStore(tmp_path, ignored_dirs={"NovelAGY"})
    p = store.create_project("测试小说")
    assert (p.path / "正文").is_dir()
    assert (p.path / "参考书籍与设定").is_dir()
    assert (p.path / "参考文风").is_dir()

    # 写入不同编码与中文序号章节
    (p.path / "正文" / "第10章 终局.txt").write_text("第十章内容", encoding="utf-8")
    (p.path / "正文" / "第2章 起风.txt").write_bytes("夜色降临。\n夜色降临。\n主角推开门。".encode("gb18030"))
    (p.path / "正文" / "第1章 序幕.txt").write_text("第一章内容", encoding="utf-8-sig")

    projects = store.list_projects()
    assert [x.name for x in projects] == ["测试小说"]
    assert projects[0].chapter_count == 3

    chapters = store.list_chapters("测试小说")
    assert [c.title for c in chapters] == ["第1章 序幕", "第2章 起风", "第10章 终局"]

    # 测试带 offset_hint 的重复文本局部安全替换
    ch2_id = chapters[1].id
    _, text = store.read_chapter("测试小说", ch2_id)
    assert "主角推开门。" in text
    second_offset = text.index("夜色降临。", 1)
    _, updated = store.replace_excerpt(
        "测试小说",
        ch2_id,
        original_text="夜色降临。",
        new_text="暴雨倾盆。",
        offset_hint=second_offset,
    )
    assert updated == "夜色降临。\n暴雨倾盆。\n主角推开门。"


def test_parse_acp_session_update() -> None:
    evs1 = parse_acp_session_update({"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "思考中"}})
    assert len(evs1) == 1 and evs1[0].type == "thought_delta" and evs1[0].data["text"] == "思考中"

    evs2 = parse_acp_session_update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "你好"}})
    assert len(evs2) == 1 and evs2[0].type == "text_delta" and evs2[0].data["text"] == "你好"

    evs3 = parse_acp_session_update(
        {"sessionUpdate": "tool_call", "toolCallId": "tc1", "title": "read_file", "rawInput": {"path": "正文/001.txt"}}
    )
    assert len(evs3) == 1 and evs3[0].type == "tool_call" and evs3[0].data["name"] == "read_file"

    evs4 = parse_acp_session_update({"sessionUpdate": "tool_call_update", "toolCallId": "tc1", "status": "completed"})
    assert len(evs4) == 2 and evs4[0].type == "tool_result" and evs4[0].data["ok"] is True

    evs5 = parse_acp_session_update(
        {
            "sessionUpdate": "tool_call",
            "toolCallId": "sub1",
            "title": "invoke_subagent",
            "rawInput": {"Role": "剧情梳理员", "Prompt": "通读史莱克天团"},
        }
    )
    assert evs5[0].type == "subagent_update" and evs5[0].data["role"] == "剧情梳理员"


def test_api_auth_crud_and_ws_chat(tmp_path: Path) -> None:
    cfg = ServerConfig(novels_root=tmp_path, pairing_token="secret-token-123")
    app = create_app(cfg, backend=_MockAgentBackend())
    client = TestClient(app)

    # 未鉴权拦截
    assert client.get("/api/health").status_code == 401

    headers = {"Authorization": "Bearer secret-token-123"}
    assert client.get("/api/health", headers=headers).status_code == 200
    pair_info = client.get("/api/local/pairing_info")
    assert pair_info.status_code == 200 and "<svg" in pair_info.json()["qr_svg"]
    models_resp = client.get("/api/models", headers=headers)
    assert models_resp.status_code == 200
    assert models_resp.json()["models"][0]["id"] == "gemini-3-pro"

    # 创建项目、写入章节、局部替换
    resp = client.post("/api/projects", json={"name": "新书"}, headers=headers)
    assert resp.status_code == 200
    (tmp_path / "新书" / "正文" / "001_开篇.txt").write_text("风吹过窗棂。", encoding="utf-8")

    ch_list = client.get("/api/projects/新书/chapters", headers=headers).json()["chapters"]
    assert len(ch_list) == 1
    ch_id = ch_list[0]["id"]

    patch_resp = client.patch(
        "/api/projects/新书/chapters/replace",
        json={"chapter_id": ch_id, "original_text": "窗棂", "new_text": "古树", "offset_hint": 3},
        headers=headers,
    )
    assert patch_resp.status_code == 200
    assert patch_resp.json()["chapter"]["content"] == "风吹过古树。"

    # 全文搜索与全局替换
    search_resp = client.get("/api/projects/新书/search?q=古树", headers=headers)
    assert search_resp.status_code == 200
    assert len(search_resp.json()["results"]) == 1
    assert search_resp.json()["results"][0]["offset"] == 3

    rep_all = client.post(
        "/api/projects/新书/replace_all",
        json={"find_text": "古树", "replace_text": "竹林"},
        headers=headers,
    )
    assert rep_all.status_code == 200
    assert rep_all.json()["replaced_count"] == 1
    assert (tmp_path / "新书" / "正文" / "001_开篇.txt").read_text(encoding="utf-8") == "风吹过竹林。"

    # 上传附件（普通文件 + zip 压缩包自动解压）
    up_resp = client.post(
        "/api/projects/新书/attachments",
        files={"file": ("card.txt", b"character lore", "text/plain")},
        headers=headers,
    )
    assert up_resp.status_code == 200
    attach_path = up_resp.json()["attachment"]["path"]
    assert Path(attach_path).exists()

    import io
    import zipfile

    zip_buf = io.BytesIO()
    with zipfile.ZipFile(zip_buf, "w") as zf:
        zf.writestr("设定集.txt", "世界观内容")
    zip_resp = client.post(
        "/api/projects/新书/attachments",
        files={"file": ("lore.zip", zip_buf.getvalue(), "application/zip")},
        headers=headers,
    )
    assert zip_resp.status_code == 200
    extracted = zip_resp.json()["attachment"]["extracted_paths"]
    assert len(extracted) == 1 and Path(extracted[0]).exists()

    # 新建对话并走 WebSocket 流式对话
    conv_resp = client.post("/api/projects/新书/conversations", json={"title": "第一卷讨论"}, headers=headers)
    assert conv_resp.status_code == 200
    conv_id = conv_resp.json()["conversation"]["id"]

    with client.websocket_connect("/ws?token=secret-token-123") as ws:
        ws.send_text(
            json.dumps(
                {
                    "type": "chat.send",
                    "project_id": "新书",
                    "conversation_id": conv_id,
                    "client_message_id": "msg-user-1",
                    "text": "帮我润色",
                    "attachment_paths": [attach_path],
                    "display_attachments": ["lore.zip (1文件)"],
                }
            )
        )
        received_events = []
        while True:
            msg = json.loads(ws.receive_text())
            if msg.get("type") == "chat.event":
                received_events.append(msg["event"])
                if msg["event"] in ("done", "error"):
                    break
        assert received_events == ["status", "thought_delta", "tool_call", "tool_result", "text_delta", "done"]

    # 历史消息已持久化且 agy_conversation_id 已保存
    hist = client.get(f"/api/projects/新书/conversations/{conv_id}", headers=headers).json()["conversation"]
    assert hist["agy_conversation_id"] == "agy-conv-999"
    assert len(hist["messages"]) == 2
    assert hist["messages"][0]["display_attachments"] == ["lore.zip (1文件)"]

    # 测试撤回单条消息与删除对话、删除小说项目
    del_resp = client.delete(
        f"/api/projects/新书/conversations/{conv_id}/messages/msg-user-1",
        headers=headers,
    )
    assert del_resp.status_code == 200
    hist_after = client.get(f"/api/projects/新书/conversations/{conv_id}", headers=headers).json()["conversation"]
    assert len(hist_after["messages"]) == 1

    del_conv_resp = client.delete(f"/api/projects/新书/conversations/{conv_id}", headers=headers)
    assert del_conv_resp.status_code == 200
    assert client.get("/api/projects/新书/conversations", headers=headers).json()["conversations"] == []

    del_proj_resp = client.delete("/api/projects/新书", headers=headers)
    assert del_proj_resp.status_code == 200
    assert not (tmp_path / "新书").exists()


def test_acp_session_not_found_auto_recovery(tmp_path: Path) -> None:
    """当旧 ACP sessionId 失效报 Session not found 时，应自动新建会话并注入历史上下文重试。"""
    import asyncio
    from agent_backend import AgyAcpBackend, build_history_recovery_prompt

    backend = AgyAcpBackend(default_cwd=tmp_path)
    backend._local_to_acp_session["conv-1"] = "stale-session-uuid"
    calls: list[tuple[str, dict[str, Any]]] = []

    async def fake_start() -> None:
        return None

    async def fake_rpc(method: str, params: dict[str, Any], timeout: float = 60.0) -> dict[str, Any]:
        del timeout
        calls.append((method, params))
        if method == "session/set_model":
            if params.get("sessionId") == "stale-session-uuid":
                raise RuntimeError("Session not found: stale-session-uuid")
            return {}
        if method == "session/load":
            raise RuntimeError("not found on disk")
        if method == "session/new":
            return {"sessionId": "fresh-session-uuid"}
        if method == "session/set_mode":
            return {}
        if method == "session/prompt":
            if params.get("sessionId") == "stale-session-uuid":
                raise RuntimeError("Session not found: stale-session-uuid")
            q = backend._session_queues.get("fresh-session-uuid")
            if q is not None:
                await q.put(AgentEvent("text_delta", {"text": "已自动恢复会话"}))
            return {"usage": {"total_tokens": 10}}
        return {}

    backend.start = fake_start  # type: ignore[method-assign]
    backend._rpc = fake_rpc  # type: ignore[method-assign]

    recovery = build_history_recovery_prompt(
        "继续写第二章",
        "测试书",
        tmp_path,
        [{"role": "user", "text": "第一章写完了"}, {"role": "assistant", "text": "好的"}],
    )

    async def run() -> list[AgentEvent]:
        out: list[AgentEvent] = []
        async for ev in backend.stream_chat(
            local_conv_id="conv-1",
            prompt="继续写第二章",
            cwd=tmp_path,
            agy_conversation_id="stale-session-uuid",
            model="gemini-4-neon-high",
            recovery_prompt=recovery,
        ):
            out.append(ev)
        return out

    events = asyncio.run(run())
    assert [e.type for e in events] == ["text_delta", "done"]
    assert events[-1].data["agy_conversation_id"] == "fresh-session-uuid"
    assert backend._local_to_acp_session["conv-1"] == "fresh-session-uuid"
    prompt_calls = [p for m, p in calls if m == "session/prompt"]
    assert len(prompt_calls) == 1
    assert "会话自动续接上下文" in prompt_calls[0]["prompt"][0]["text"]

    # 场景 2：硬盘上仍保留该会话时，应优先通过 session/load 完整恢复原 sessionId
    backend2 = AgyAcpBackend(default_cwd=tmp_path)
    backend2._local_to_acp_session["conv-2"] = "persisted-uuid"
    loaded = {"done": False}

    async def fake_rpc_load_ok(method: str, params: dict[str, Any], timeout: float = 60.0) -> dict[str, Any]:
        del timeout
        if method == "session/set_model":
            if not loaded["done"]:
                raise RuntimeError("Session not found: persisted-uuid")
            return {}
        if method == "session/load":
            loaded["done"] = True
            return {"sessionId": "persisted-uuid"}
        if method == "session/prompt":
            q = backend2._session_queues.get("persisted-uuid")
            if q is not None:
                await q.put(AgentEvent("text_delta", {"text": "原会话已恢复"}))
            return {"usage": {"total_tokens": 5}}
        return {}

    backend2.start = fake_start  # type: ignore[method-assign]
    backend2._rpc = fake_rpc_load_ok  # type: ignore[method-assign]

    async def run2() -> list[AgentEvent]:
        out: list[AgentEvent] = []
        async for ev in backend2.stream_chat(
            local_conv_id="conv-2",
            prompt="接着聊",
            cwd=tmp_path,
            agy_conversation_id="persisted-uuid",
            model="gemini-4-neon-high",
            recovery_prompt=recovery,
        ):
            out.append(ev)
        return out

    events2 = asyncio.run(run2())
    assert [e.type for e in events2] == ["text_delta", "done"]
    assert events2[-1].data["agy_conversation_id"] == "persisted-uuid"


def test_import_txt_and_epub_book(tmp_path: Path) -> None:
    """验证通过 API 上传本地 GB18030 TXT 与标准 EPUB 电子书能正确解析分章、保持顺序且防重名。"""
    import io
    import zipfile

    cfg = ServerConfig(novels_root=tmp_path, pairing_token="tok-import")
    app = create_app(cfg, backend=_MockAgentBackend())
    client = TestClient(app)
    headers = {"Authorization": "Bearer tok-import"}

    # 1. 上传 GB18030 编码的多章节 TXT（含前言 + 序章 + 第一章 + 第二章）
    txt_content = (
        "这是一段长度超过二十个字的开篇内容简介，用于测试序言保留逻辑。\n\n"
        "序章 风起云涌\n"
        "黑云压城，少年站在雨夜屋檐下。\n\n"
        "第一章 初入江湖\n"
        "\u3000\u3000清晨的露水打湿了青石板路。\n"
        "\u3000\u3000街角茶摊刚升起一缕青烟。\n\n"
        "第二章 夜探古寺\n"
        "    残月如钩，庙门吱呀一声被推开。\n"
    ).encode("gb18030")
    resp_txt = client.post(
        "/api/projects/import",
        files={"file": ("雪中剑行.txt", txt_content, "text/plain")},
        headers=headers,
    )
    assert resp_txt.status_code == 200
    body_txt = resp_txt.json()
    assert body_txt["project"]["name"] == "雪中剑行"
    assert body_txt["imported_chapters"] == 4

    ch_list = client.get("/api/projects/雪中剑行/chapters", headers=headers).json()["chapters"]
    assert [c["title"] for c in ch_list] == ["序言", "序章 风起云涌", "第一章 初入江湖", "第二章 夜探古寺"]
    ch2_content = client.get(
        "/api/projects/雪中剑行/chapters/content",
        params={"chapter_id": ch_list[2]["id"]},
        headers=headers,
    ).json()["chapter"]["content"]
    assert ch2_content == "第一章 初入江湖\n\n清晨的露水打湿了青石板路。\n\n街角茶摊刚升起一缕青烟。"

    # 再次同名上传应自动防覆盖重命名
    resp_dup = client.post(
        "/api/projects/import",
        files={"file": ("雪中剑行.txt", txt_content, "text/plain")},
        headers=headers,
    )
    assert resp_dup.status_code == 200
    assert resp_dup.json()["project"]["name"] == "雪中剑行 (2)"

    # 2. 构造标准最小 EPUB 上传验证
    epub_buf = io.BytesIO()
    with zipfile.ZipFile(epub_buf, "w") as zf:
        zf.writestr(
            "META-INF/container.xml",
            '<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">'
            '<rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>'
            "</container>",
        )
        zf.writestr(
            "OEBPS/content.opf",
            '<?xml version="1.0" encoding="utf-8"?>'
            '<package xmlns="http://www.idpf.org/2007/opf" version="2.0">'
            '<metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>星海漂流记</dc:title></metadata>'
            "<manifest>"
            '<item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>'
            '<item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/>'
            '<item id="c2" href="ch2.xhtml" media-type="application/xhtml+xml"/>'
            "</manifest>"
            '<spine toc="ncx"><itemref idref="c1"/><itemref idref="c2"/></spine>'
            "</package>",
        )
        zf.writestr(
            "OEBPS/toc.ncx",
            '<?xml version="1.0" encoding="utf-8"?><ncx xmlns="http://www.daisy.org/z3986/2005/ncx/">'
            "<navMap>"
            '<navPoint id="p1"><navLabel><text>启程之前</text></navLabel><content src="ch1.xhtml"/></navPoint>'
            '<navPoint id="p2"><navLabel><text>穿越星门</text></navLabel><content src="ch2.xhtml"/></navPoint>'
            "</navMap></ncx>",
        )
        zf.writestr(
            "OEBPS/ch1.xhtml",
            "<html><head><title>1</title><style>p{color:red}</style></head><body>"
            "<h1>启程之前</h1><p>飞船引擎发出了低沉的轰鸣声，远方星云闪烁着幽蓝光芒。</p></body></html>",
        )
        zf.writestr(
            "OEBPS/ch2.xhtml",
            "<html><body><h1>穿越星门</h1><p>跃迁倒计时归零，舱窗外的星光瞬间拉成了银色的长线。</p></body></html>",
        )

    resp_epub = client.post(
        "/api/projects/import",
        files={"file": ("star.epub", epub_buf.getvalue(), "application/epub+zip")},
        headers=headers,
    )
    assert resp_epub.status_code == 200
    body_epub = resp_epub.json()
    assert body_epub["project"]["name"] == "星海漂流记"
    assert body_epub["imported_chapters"] == 2
    epub_chs = client.get("/api/projects/星海漂流记/chapters", headers=headers).json()["chapters"]
    assert [c["title"] for c in epub_chs] == ["启程之前", "穿越星门"]
    c1_text = client.get(
        "/api/projects/星海漂流记/chapters/content",
        params={"chapter_id": epub_chs[0]["id"]},
        headers=headers,
    ).json()["chapter"]["content"]
    assert c1_text.splitlines()[0] == "启程之前"
    assert "飞船引擎" in c1_text and "color:red" not in c1_text

    # 3. 拒绝非法格式
    resp_bad = client.post(
        "/api/projects/import",
        files={"file": ("notes.pdf", b"%PDF-1.4", "application/pdf")},
        headers=headers,
    )
    assert resp_bad.status_code == 400


def test_audiobook_import_manifest_and_colab_status(tmp_path: Path) -> None:
    """验证离线配音单章/整本 ZIP 导入、UTF-16 时间轴清单生成、音频下载与 Colab 状态接口。"""
    import io
    import zipfile

    cfg = ServerConfig(novels_root=tmp_path, pairing_token="tok-ab")
    app = create_app(cfg, backend=_MockAgentBackend())
    client = TestClient(app)
    headers = {"Authorization": "Bearer tok-ab"}

    assert client.post("/api/projects", json={"name": "听书测试"}, headers=headers).status_code == 200
    (tmp_path / "听书测试" / "正文" / "0001_第一章 启程.txt").write_text(
        "第一章 启程\n\n少年背起行囊，走出山村。\n远处钟声悠扬。",
        encoding="utf-8",
    )
    (tmp_path / "听书测试" / "正文" / "0002_第二章 风雨.txt").write_text(
        "第二章 风雨\n\n夜雨倾盆，石阶湿滑。",
        encoding="utf-8",
    )

    chs = client.get("/api/projects/听书测试/chapters", headers=headers).json()["chapters"]
    assert len(chs) == 2

    # 1. 上传单章裸 MP3 自动生成比例时间轴
    fake_mp3 = b"ID3\x03\x00\x00\x00\x00\x00\x00" + (b"\xff\xfb\x90\x00" * 400)
    up1 = client.post(
        "/api/projects/听书测试/audiobook/import",
        params={"chapter_id": chs[0]["id"], "voice": "mucheng"},
        files={"file": ("ch1.mp3", fake_mp3, "audio/mpeg")},
        headers=headers,
    )
    assert up1.status_code == 200
    assert up1.json()["imported_count"] == 1

    # 2. 上传带 manifest.json + audio.mp3 的 ZIP 离线配音包（覆盖第二章）
    custom_manifest = {
        "version": 1,
        "chapter_id": chs[1]["id"],
        "chapter_title": chs[1]["title"],
        "voice": "mucheng",
        "speed": 1.0,
        "duration_ms": 5000,
        "segments": [
            {"id": 0, "char_start": 0, "char_len": 6, "start_ms": 0, "end_ms": 1500, "text": "第二章 风雨"},
            {"id": 1, "char_start": 8, "char_len": 10, "start_ms": 1500, "end_ms": 5000, "text": "夜雨倾盆，石阶湿滑。"},
        ],
    }
    zbuf = io.BytesIO()
    with zipfile.ZipFile(zbuf, "w") as zf:
        zf.writestr("ch2/manifest.json", json.dumps(custom_manifest, ensure_ascii=False))
        zf.writestr("ch2/audio.mp3", fake_mp3)

    up2 = client.post(
        "/api/projects/听书测试/audiobook/import",
        files={"file": ("book_audio.zip", zbuf.getvalue(), "application/zip")},
        headers=headers,
    )
    assert up2.status_code == 200
    assert up2.json()["imported_count"] == 1

    st = client.get("/api/projects/听书测试/audiobook/status", headers=headers).json()
    assert len(st["ready_chapter_ids"]) == 2

    m1 = client.get(
        "/api/projects/听书测试/audiobook/chapter/manifest",
        params={"chapter_id": chs[0]["id"]},
        headers=headers,
    ).json()["manifest"]
    assert m1["voice"] == "mucheng"
    assert len(m1["segments"]) == 3
    assert m1["segments"][0]["char_start"] == 0

    aud = client.get(
        "/api/projects/听书测试/audiobook/chapter/audio",
        params={"chapter_id": chs[1]["id"]},
        headers=headers,
    )
    assert aud.status_code == 200 and len(aud.content) == len(fake_mp3)

    # 3. Colab 状态接口可达
    colab_st = client.get("/api/colab/status", headers=headers)
    assert colab_st.status_code == 200
    assert "online" in colab_st.json() and "power_state" in colab_st.json()

    # 4. 音色工坊接口：非法 ID 拦截 + 正常列表与 404 校验
    bad_clone = client.post(
        "/api/colab/voices/clone",
        params={"voice_id": "../bad!"},
        files={"file": ("a.wav", b"RIFF" + b"\x00" * 512, "audio/wav")},
        headers=headers,
    )
    assert bad_clone.status_code == 400
    v_list = client.get("/api/colab/voices", headers=headers)
    assert v_list.status_code == 200
    assert isinstance(v_list.json().get("voices"), list)
    v_missing = client.get("/api/colab/voices/nonexistent_voice/audio", headers=headers)
    assert v_missing.status_code == 404


def test_acp_large_json_line_and_reader_recovery(tmp_path: Path) -> None:
    """验证 ACP 读循环可安全处理超过 64KB 的超长 JSON-RPC 行，且读循环退出后会清理僵尸进程句柄。"""
    import asyncio
    from agent_backend import AgyAcpBackend

    backend = AgyAcpBackend(default_cwd=tmp_path)

    async def run() -> None:
        reader = asyncio.StreamReader(limit=64 * 1024 * 1024)
        big_text = "甲" * 40000  # UTF-8 约 120KB，远超 Python 默认 64KB limit
        payload = (
            json.dumps(
                {
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "sid-big",
                        "update": {
                            "sessionUpdate": "agent_message_chunk",
                            "content": {"type": "text", "text": big_text},
                        },
                    },
                },
                ensure_ascii=False,
            )
            + "\n"
        ).encode("utf-8")
        assert len(payload) > 100000
        reader.feed_data(payload)
        reader.feed_eof()

        terminated = {"flag": False}

        class _FakeProc:
            returncode = None
            stdout = reader

            def terminate(self) -> None:
                terminated["flag"] = True

        q: asyncio.Queue[AgentEvent | None] = asyncio.Queue()
        backend._proc = _FakeProc()  # type: ignore[assignment]
        backend._session_queues["sid-big"] = q
        backend._local_to_acp_session["c1"] = "sid-big"

        await backend._read_loop()

        ev = await q.get()
        assert ev is not None and ev.type == "text_delta"
        assert len(ev.data["text"]) == 40000
        assert await q.get() is None
        # 读循环结束后，僵尸子进程必须被终止并置空句柄，保证下次 start() 会自动重启
        assert terminated["flag"] is True
        assert backend._proc is None
        assert backend._local_to_acp_session == {}

    asyncio.run(run())


def test_tts_studio_web_auth_isolation_and_delete_excerpt(tmp_path: Path) -> None:
    """验证 CPA 风格账号密码分权门户（管理员开号、普通用户自助建 Key 且强隔离）、高危运维口 403，以及正文一键删除收敛空行。"""
    from colab_controller import ColabController
    from studio_auth import StudioUserStore
    from tts_studio_web import create_tts_studio_app

    cfg_path = tmp_path / ".colab_config.json"
    ctrl = ColabController(config_path=cfg_path)
    ctrl.update_config({"tts_api_key": "internal-admin-secret", "tts_base_url": "http://127.0.0.1:19999"})

    user_store = StudioUserStore(tmp_path / ".studio_users.json")
    _, admin_pw = user_store.ensure_admin("admin", "AdminPass123!")
    assert admin_pw == "AdminPass123!"

    studio_app = create_tts_studio_app(ctrl, user_store=user_store)
    client = TestClient(studio_app)

    # 1. 门户首页展示 Fish & OpenAI 兼容入口，且未登录访问接口严格 401
    home = client.get("/")
    assert home.status_code == 200
    assert "Drama 3 TTS 门户" in home.text
    assert "/v1/tts" in home.text and "/v1/audio/speech" in home.text
    assert client.get("/portal-api/me").status_code == 401
    assert client.get("/portal-api/keys").status_code == 401
    assert client.post("/portal-api/register").status_code == 404  # 禁止自助注册

    # 2. 管理员账号登录（与底层 TTS API Key 彻底分离）
    assert client.post("/portal-api/login", json={"username": "admin", "password": "wrong"}).status_code == 401
    admin_login = client.post("/portal-api/login", json={"username": "admin", "password": "AdminPass123!"})
    assert admin_login.status_code == 200
    admin_hdrs = {"Authorization": f"Bearer {admin_login.json()['token']}"}

    # 管理员给普通用户 alice 开号
    cu = client.post(
        "/portal-api/admin/users",
        headers=admin_hdrs,
        json={"username": "alice", "password": "AlicePass999", "display_name": "朋友A", "max_keys": 2},
    )
    assert cu.status_code == 200
    assert cu.json()["user"]["role"] == "user"

    # 管理员建一个自己的 Key
    ak = client.post("/portal-api/keys", headers=admin_hdrs, json={"name": "管理员自用", "role": "voice_upload"})
    assert ak.status_code == 200
    admin_key_id = ak.json()["key"]["id"]

    # 3. 普通用户 alice 登录：只能看到用户页与自己的 Key，绝不能越权
    alice_login = client.post("/portal-api/login", json={"username": "alice", "password": "AlicePass999"})
    assert alice_login.status_code == 200
    alice_hdrs = {"Authorization": f"Bearer {alice_login.json()['token']}"}

    # 普通用户访问管理员用户管理接口必须 403
    assert client.get("/portal-api/admin/users", headers=alice_hdrs).status_code == 403
    assert client.post("/portal-api/admin/users", headers=alice_hdrs, json={"username": "bob", "password": "BobPass123"}).status_code == 403

    # 普通用户看不到管理员的 Key
    assert client.get("/portal-api/keys", headers=alice_hdrs).json()["keys"] == []

    # 普通用户自助创建个人 Key：就算伪造传 role=admin，也必须被强制锁死为 tts_only
    uk = client.post("/portal-api/keys", headers=alice_hdrs, json={"name": "我的手机", "role": "admin"})
    assert uk.status_code == 200
    assert uk.json()["key"]["role"] == "tts_only"
    alice_key_id = uk.json()["key"]["id"]

    # 普通用户不能删除管理员的 Key（403），但可以删除自己的 Key（200）
    assert client.delete(f"/portal-api/keys/{admin_key_id}", headers=alice_hdrs).status_code == 403
    assert client.delete(f"/portal-api/keys/{alice_key_id}", headers=alice_hdrs).status_code == 200

    # 4. 严格隔离高危宿主机运维与小说主服务接口
    assert client.post("/v1/admin/shutdown", headers=admin_hdrs).status_code == 403
    assert client.post("/v1/admin/reload-server", headers=admin_hdrs).status_code == 403
    assert client.get("/v1/admin/logs", headers=admin_hdrs).status_code == 403
    assert client.post("/v1/admin/config", headers=admin_hdrs).status_code == 403
    assert client.post("/v1/admin/queue/clear", headers=admin_hdrs).status_code == 403
    assert client.post("/v1/admin/cache/clear", headers=admin_hdrs).status_code == 403
    assert client.get("/v1/admin/status", headers=admin_hdrs).status_code == 403
    assert client.post("/api/colab/start", headers=admin_hdrs).status_code == 404
    assert client.get("/api/projects", headers=admin_hdrs).status_code == 404

    # 5. 一键删除整段正文应正确清理衔接处多余空行
    novels_root = tmp_path / "novels"
    (novels_root / "书A").mkdir(parents=True)
    ch_path = novels_root / "书A" / "第1章.txt"
    ch_path.write_text("第一段。\n\n要删除的整段。\n\n第三段。\n", encoding="utf-8")
    store = NovelStore(novels_root)
    _, updated = store.replace_excerpt("书A", "第1章.txt", "要删除的整段。", "")
    assert updated == "第一段。\n\n第三段。\n"


def test_tts_portal_key_sync_voice_rename_and_direct_public_upload(tmp_path: Path) -> None:
    """验证内部 Key 同步接口、公共库免审核直传、修改音色 ID 与中文显示名。"""
    from fastapi.testclient import TestClient
    from colab_controller import ColabController
    from studio_auth import StudioUserStore
    from tts_studio_web import create_tts_studio_app

    cfg_path = tmp_path / ".colab_config.json"
    ctrl = ColabController(cfg_path)
    assets_dir = ctrl._assets_dir()
    assets_dir.mkdir(parents=True, exist_ok=True)
    sync_secret = "sync_test_secret_123456"
    (assets_dir / "drama3_config.json").write_text(
        json.dumps({"vps_keys_sync_secret": sync_secret, "custom_domain": "https://tts.nailong.win"}),
        encoding="utf-8",
    )

    # 伪造音频裁剪：直接写一个合法 44.1kHz WAV 文件，避免依赖测试机 ffmpeg
    def _fake_prepare(raw_bytes: bytes, filename: str, out_wav: Path, start_sec=None, end_sec=None) -> float:
        import wave
        out_wav.parent.mkdir(parents=True, exist_ok=True)
        with wave.open(str(out_wav), "wb") as wf:
            wf.setnchannels(1)
            wf.setsampwidth(2)
            wf.setframerate(44100)
            wf.writeframes(b"\x00\x00" * 44100 * 3)
        return 3.0

    ctrl._prepare_reference_wav = _fake_prepare  # type: ignore[method-assign]

    ustore = StudioUserStore(tmp_path / ".studio_users.json")
    _, admin_pw = ustore.ensure_admin(username="admin", password="AdminPassword99!")
    assert admin_pw == "AdminPassword99!"

    studio_app = create_tts_studio_app(ctrl, user_store=ustore)
    client = TestClient(studio_app)

    # 1. 登录管理员并创建一个普通用户
    adm_tok = client.post("/portal-api/login", json={"username": "admin", "password": "AdminPassword99!"}).json()["token"]
    adm_hdrs = {"Authorization": f"Bearer {adm_tok}"}
    assert client.post(
        "/portal-api/admin/users",
        headers=adm_hdrs,
        json={"username": "bob", "password": "BobPassword99!", "display_name": "小博", "can_upload_voice": True},
    ).status_code == 200
    bob_tok = client.post("/portal-api/login", json={"username": "bob", "password": "BobPassword99!"}).json()["token"]
    bob_hdrs = {"Authorization": f"Bearer {bob_tok}"}

    # 2. 创建 Key 后，验证 /internal/drama3-keys 校验 X-Sync-Secret 并返回全量 Key
    ck = client.post("/portal-api/keys", headers=bob_hdrs, json={"name": "测试手机"})
    assert ck.status_code == 200
    assert client.get("/internal/drama3-keys").status_code == 401
    assert client.get("/internal/drama3-keys", headers={"X-Sync-Secret": "wrong"}).status_code == 401
    sync_resp = client.get("/internal/drama3-keys", headers={"X-Sync-Secret": sync_secret})
    assert sync_resp.status_code == 200
    keys_list = sync_resp.json()["keys"]
    assert len(keys_list) == 1
    assert keys_list[0]["key"].startswith("sk-d3-")
    assert keys_list[0]["role"] == "tts_only"
    assert keys_list[0]["enabled"] is True

    # 3. 普通用户免审核直接上传到公共库
    up_resp = client.post(
        "/portal-api/voices/upload?voice_id=bob_pub_1&display_name=小博公共音&target=public_direct&transcript=你好世界",
        headers=bob_hdrs,
        files={"file": ("sample.wav", b"RIFF" + b"0" * 512, "audio/wav")},
    )
    assert up_resp.status_code == 200
    assert (assets_dir / "drama3_fast" / "bob_pub_1.wav").is_file()
    voices_after_up = client.get("/portal-api/voices", headers=bob_hdrs).json()["public"]
    assert any(v["voice_id"] == "bob_pub_1" and v["display_name"] == "小博公共音" for v in voices_after_up)

    # 4. 修改公共音色的 ID 与中文显示名
    rn_resp = client.patch(
        "/portal-api/voices/public/bob_pub_1",
        headers=bob_hdrs,
        json={"new_voice_id": "bob_pub_renamed", "display_name": "小博新显示名"},
    )
    assert rn_resp.status_code == 200
    assert not (assets_dir / "drama3_fast" / "bob_pub_1.wav").is_file()
    assert (assets_dir / "drama3_fast" / "bob_pub_renamed.wav").is_file()
    voices_after_rn = client.get("/portal-api/voices", headers=bob_hdrs).json()["public"]
    assert any(v["voice_id"] == "bob_pub_renamed" and v["display_name"] == "小博新显示名" for v in voices_after_rn)

    # 5. 普通用户私有音色改名 + 免审核一键发布公共库
    up_priv = client.post(
        "/portal-api/voices/upload?voice_id=bob_priv_1&display_name=私有原名&target=private&transcript=私有台词",
        headers=bob_hdrs,
        files={"file": ("sample.wav", b"RIFF" + b"0" * 512, "audio/wav")},
    )
    assert up_priv.status_code == 200
    rn_priv = client.patch(
        "/portal-api/voices/private/bob_priv_1",
        headers=bob_hdrs,
        json={"new_voice_id": "bob_priv_2", "display_name": "私有新名"},
    )
    assert rn_priv.status_code == 200
    pub_direct = client.post(
        "/portal-api/voices/private/bob_priv_2/submit-public",
        headers=bob_hdrs,
        json={"display_name": "直发公共新名"},
    )
    assert pub_direct.status_code == 200
    assert (assets_dir / "drama3_fast" / "bob_priv_2.wav").is_file()


def test_persistent_token_survives_plugin_dir_wipe_and_health_reports_version(
    tmp_path: Path, monkeypatch
) -> None:
    """验证配对 Token 双份持久化（删掉插件内 .pairing_token 仍恢复原值），且 /api/health 返回 plugin_version。"""
    import config as cfg_mod

    plugin_tok = tmp_path / "plugin" / ".pairing_token"
    home_tok = tmp_path / "home" / ".novelagy" / "pairing_token"
    monkeypatch.delenv("NOVELAGY_TOKEN", raising=False)
    monkeypatch.setattr(cfg_mod, "TOKEN_FILE", plugin_tok)
    monkeypatch.setattr(cfg_mod, "PERSISTENT_TOKEN_FILE", home_tok)

    tok1 = cfg_mod.load_or_create_token()
    assert tok1 and plugin_tok.read_text(encoding="utf-8").strip() == tok1
    assert home_tok.read_text(encoding="utf-8").strip() == tok1

    # 模拟重装插件删除插件内 .pairing_token，重启后应自动恢复完全一致的 Token
    plugin_tok.unlink()
    tok2 = cfg_mod.load_or_create_token()
    assert tok2 == tok1
    assert plugin_tok.read_text(encoding="utf-8").strip() == tok1

    cfg = ServerConfig(novels_root=tmp_path / "novels", pairing_token=tok1)
    app = create_app(cfg, backend=_MockAgentBackend())
    client = TestClient(app)
    resp = client.get("/api/health", headers={"Authorization": f"Bearer {tok1}"})
    assert resp.status_code == 200
    body = resp.json()
    assert body["status"] == "ok"
    assert isinstance(body.get("plugin_version"), str) and body["plugin_version"] != ""


def test_agm_account_switch_syncs_agy_cli_token_and_fingerprint(tmp_path: Path, monkeypatch) -> None:
    """验证 Antigravity-Manager 切换 current_account_id 时自动同步 agy-cli 凭证并更新账号身份指纹。"""
    from agent_backend import AgyAcpBackend

    oauth_file = tmp_path / "antigravity-oauth-token"
    oauth_file.write_text(
        json.dumps(
            {
                "token": {
                    "access_token": "old-access",
                    "token_type": "Bearer",
                    "refresh_token": "old-refresh",
                    "expiry": "2026-12-10T20:00:00Z",
                    "expires_in": 3599,
                },
                "auth_method": "consumer",
                "id_token_email": "old@example.com",
            }
        ),
        encoding="utf-8",
    )
    agm_dir = tmp_path / "agm"
    (agm_dir / "accounts").mkdir(parents=True)
    (agm_dir / "accounts.json").write_text(
        json.dumps({"current_account_id": "acc-1", "accounts": [{"id": "acc-1"}, {"id": "acc-2"}]}),
        encoding="utf-8",
    )
    (agm_dir / "accounts" / "acc-2.json").write_text(
        json.dumps(
            {
                "id": "acc-2",
                "email": "new@example.com",
                "token": {
                    "access_token": "new-access",
                    "refresh_token": "new-refresh",
                    "token_type": "Bearer",
                    "expiry_timestamp": 1796910000,
                    "expires_in": 3599,
                },
            }
        ),
        encoding="utf-8",
    )

    monkeypatch.setenv("NOVELAGY_AGY_OAUTH_FILE", str(oauth_file))
    monkeypatch.setenv("NOVELAGY_AGM_DATA_DIR", str(agm_dir))

    backend = AgyAcpBackend()
    fp1 = backend._read_account_fingerprint()
    # 未切号时不应覆盖原凭证
    assert backend._sync_from_agm_if_changed() is False
    assert json.loads(oauth_file.read_text(encoding="utf-8"))["id_token_email"] == "old@example.com"

    # 模拟在 Antigravity-Manager 网页点击切换至 acc-2
    (agm_dir / "accounts.json").write_text(
        json.dumps({"current_account_id": "acc-2", "accounts": [{"id": "acc-1"}, {"id": "acc-2"}]}),
        encoding="utf-8",
    )
    assert backend._sync_from_agm_if_changed() is True
    synced = json.loads(oauth_file.read_text(encoding="utf-8"))
    assert synced["id_token_email"] == "new@example.com"
    assert synced["token"]["refresh_token"] == "new-refresh"
    assert synced["auth_method"] == "consumer"
    fp2 = backend._read_account_fingerprint()
    assert fp2 != fp1


def test_user_state_sync_batch_chapters_and_full_voice_scan(tmp_path: Path) -> None:
    """验证跨重装云端状态同步、长篇批量读章接口，以及沙盒全子目录音色扫描与定位。"""
    import wave
    from colab_controller import ColabController

    state_file = tmp_path / "user_state.json"
    cfg = ServerConfig(
        novels_root=tmp_path / "novels",
        pairing_token="tok-v133",
        user_state_file=state_file,
    )
    app = create_app(cfg, backend=_MockAgentBackend())
    client = TestClient(app)
    hdrs = {"Authorization": "Bearer tok-v133"}

    # 1. 云端用户状态增量合并与防旧时间戳覆盖
    r0 = client.get("/api/user_state", headers=hdrs)
    assert r0.status_code == 200
    assert r0.json()["state"]["reader_progress"] == {}

    p1 = client.put(
        "/api/user_state",
        headers=hdrs,
        json={
            "tts_config": {
                "config": {"mode": "fish_self_hosted", "selfHostedBaseURL": "https://tts.nailong.win"},
                "updated_at": 200.0,
            },
            "reader_progress": {
                "蛊真人": {"chapter_id": "正文/0010_第十章.txt", "page": 3, "char_offset": 420, "updated_at": 200.0}
            },
            "bookmarks": {
                "蛊真人": {
                    "items": [{"id": "bm1", "chapterId": "正文/0010_第十章.txt", "chapterTitle": "第十章", "charOffset": 420, "excerpt": "测试摘录", "createdAt": 200.0}],
                    "updated_at": 200.0,
                }
            },
        },
    )
    assert p1.status_code == 200
    assert state_file.is_file()

    # 尝试用更旧的时间戳覆盖，必须被忽略保留新进度
    p_old = client.put(
        "/api/user_state",
        headers=hdrs,
        json={
            "reader_progress": {
                "蛊真人": {"chapter_id": "正文/0001_第一章.txt", "page": 0, "char_offset": 0, "updated_at": 100.0}
            }
        },
    )
    assert p_old.status_code == 200
    st = client.get("/api/user_state", headers=hdrs).json()["state"]
    assert st["reader_progress"]["蛊真人"]["chapter_id"] == "正文/0010_第十章.txt"
    assert st["tts_config"]["config"]["selfHostedBaseURL"] == "https://tts.nailong.win"
    assert len(st["bookmarks"]["蛊真人"]["items"]) == 1

    # 2. 长篇批量章节正文接口 + 目录缓存生效与写后自动失效
    assert client.post("/api/projects", json={"name": "长篇测试"}, headers=hdrs).status_code == 200
    body_dir = tmp_path / "novels" / "长篇测试" / "正文"
    for i in range(1, 6):
        (body_dir / f"{i:04d}_第{i}章.txt").write_text(f"第{i}章\n\n这是第{i}章正文内容。", encoding="utf-8")
    chs = client.get("/api/projects/长篇测试/chapters", headers=hdrs).json()["chapters"]
    assert len(chs) == 5

    batch_resp = client.post(
        "/api/projects/长篇测试/chapters/batch",
        headers=hdrs,
        json={"chapter_ids": [chs[0]["id"], chs[2]["id"], chs[4]["id"], "不存在.txt"]},
    )
    assert batch_resp.status_code == 200
    batch_chs = batch_resp.json()["chapters"]
    assert [c["id"] for c in batch_chs] == [chs[0]["id"], chs[2]["id"], chs[4]["id"]]
    assert "第3章正文内容" in batch_chs[1]["content"]

    # 3. 沙盒全子目录音色扫描（根目录 + drama3_fast + public_hub + private_voices）
    ctrl = ColabController(tmp_path / ".colab_config.json")
    ad = ctrl._assets_dir()
    for sub in ("", "drama3_fast", "public_hub", "private_voices"):
        d = (ad / sub) if sub else ad
        d.mkdir(parents=True, exist_ok=True)

    def _write_wav(path: Path) -> None:
        with wave.open(str(path), "wb") as wf:
            wf.setnchannels(1)
            wf.setsampwidth(2)
            wf.setframerate(16000)
            wf.writeframes(b"\x00\x00" * 16000)

    _write_wav(ad / "root_voice.wav")
    _write_wav(ad / "drama3_fast" / "furina_cn.wav")
    _write_wav(ad / "public_hub" / "hub_hero.wav")
    _write_wav(ad / "private_voices" / "my_priv.wav")
    (ad / "voices_meta.json").write_text(json.dumps({"furina_cn": {"display_name": "芙宁娜"}}, ensure_ascii=False), encoding="utf-8")
    (ad / "private_voices" / "private_meta.json").write_text(
        json.dumps({"my_priv": {"display_name": "私人音色"}}, ensure_ascii=False), encoding="utf-8"
    )

    all_voices = ctrl.list_custom_voices()
    by_id = {v["voice_id"]: v for v in all_voices}
    assert set(by_id.keys()) == {"root_voice", "furina_cn", "hub_hero", "my_priv"}
    assert by_id["furina_cn"]["display_name"] == "芙宁娜"
    assert by_id["furina_cn"]["source"] == "builtin"
    assert by_id["my_priv"]["display_name"] == "私人音色"
    assert by_id["my_priv"]["source"] == "private"
    assert ctrl.get_custom_voice_audio_path("furina_cn") == ad / "drama3_fast" / "furina_cn.wav"
    assert ctrl.get_custom_voice_audio_path("my_priv") == ad / "private_voices" / "my_priv.wav"

    # 4. 纯标点/省略号段落过滤与静音生成（防止发给 TTS 瞎念）
    from audiobook_manager import has_speakable_content, write_silence_mp3

    for punct_only in ("……", "......", "“……”", "——", "？！", "  ***  ", "。。。"):
        assert has_speakable_content(punct_only) is False
    for speakable in ("你好", "……嗯。", "123", "A...", "「……」他说。"):
        assert has_speakable_content(speakable) is True
    silent_mp3 = tmp_path / "pause.mp3"
    write_silence_mp3(silent_mp3, 0.45)
    assert silent_mp3.is_file() and silent_mp3.stat().st_size > 256






