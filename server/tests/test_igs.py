"""IGS 模式后端单元测试：独立目录隔离、双视图 Markdown/JSON 同步、角色卡 PNG/JSON 导入、酒馆兼容接口与 SSRF 防护。"""
from __future__ import annotations

import base64
import json
import struct
import time
import zlib
from pathlib import Path
from typing import Any

from fastapi.testclient import TestClient

from agent_backend import AgentEvent
from config import ServerConfig
from igs_store import IGSStore
from main import create_app


class _FakeIGSAgent:
    async def list_models(self, force_refresh: bool = False) -> list[dict[str, str]]:
        del force_refresh
        return [{"id": "gemini-4-neon-high", "name": "Gemini 4 Neon (High)"}]

    async def cancel(self, local_conv_id: str) -> bool:
        del local_conv_id
        return True

    async def stream_chat(self, **kwargs: Any):
        del kwargs
        yield AgentEvent("text_delta", {"text": "[location: 樱花坡道]\n[speaker: 铃音]\n你好呀，终于等到你了！"})
        yield AgentEvent("done", {"agy_conversation_id": "fake-igs-acp-1", "response": "", "usage": {}})


def _make_chara_png(card_obj: dict[str, Any]) -> bytes:
    """构造带标准 SillyTavern tEXt/chara 元数据的最小合法 PNG。"""
    sig = b"\x89PNG\r\n\x1a\n"

    def chunk(ctype: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(ctype + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0)
    idat = zlib.compress(b"\x00\xff\xff\xff")
    b64 = base64.b64encode(json.dumps(card_obj, ensure_ascii=False).encode("utf-8"))
    text_chunk = b"chara\x00" + b64
    return sig + chunk(b"IHDR", ihdr) + chunk(b"tEXt", text_chunk) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")


def test_igs_store_isolation_dual_view_and_png_import(tmp_path: Path) -> None:
    novels_root = tmp_path / "novels"
    igs_root = tmp_path / "igs"
    novels_root.mkdir()

    cfg = ServerConfig(novels_root=novels_root, igs_root=igs_root, pairing_token="tok-igs-test")
    app = create_app(cfg, backend=_FakeIGSAgent())
    client = TestClient(app)
    hdrs = {"Authorization": "Bearer tok-igs-test"}

    # 1. 创建 IGS 剧本，确认与 novels/ 完全隔离
    created = client.post(
        "/api/igs/sessions",
        json={
            "name": "冬日车站",
            "character_name": "白川雪",
            "first_message": "[location: 车站月台]\n雪落了下来。",
            "description": "温柔而神秘的少女",
            "world_notes": "架空北国小镇",
        },
        headers=hdrs,
    )
    assert created.status_code == 200
    sid = created.json()["session"]["id"]
    assert (igs_root / sid / "story" / "0001_ai.md").is_file()
    assert (igs_root / sid / ".igs" / "chat.json").is_file()
    assert (igs_root / sid / "world" / "01_角色设定.md").is_file()
    # 小说项目列表绝不能混入 IGS 剧本
    assert client.get("/api/projects", headers=hdrs).json()["projects"] == []

    # 2. 双视图验证：手动编辑 story/0001_ai.md 后重新读取自动同步回 chat[0].mes
    md_path = igs_root / sid / "story" / "0001_ai.md"
    time.sleep(0.05)
    md_path.write_text("[location: 车站月台]\n暴雪落了下来。\n", encoding="utf-8")
    # 人为把 mtime 推后 2 秒模拟编辑
    future_t = time.time() + 2.0
    import os
    os.utime(md_path, (future_t, future_t))
    detail = client.get(f"/api/igs/sessions/{sid}", headers=hdrs).json()
    assert "暴雪落了下来" in detail["chat"][0]["mes"]

    # 3. 追加演出楼层（中右联动接口）
    appended = client.post(
        f"/api/igs/sessions/{sid}/append_turn",
        json={"user_text": "我递给她一杯热可可。", "assistant_text": "[speaker: 白川雪]\n谢谢你。"},
        headers=hdrs,
    )
    assert appended.status_code == 200
    assert appended.json()["message_count"] == 3
    assert (igs_root / sid / "story" / "0002_user.md").is_file()
    assert (igs_root / sid / "story" / "0003_ai.md").is_file()

    # 4. SillyTavern 兼容存储：metadata 回读、全局文件上传、图片落盘
    assert client.put(
        f"/api/igs/sessions/{sid}/metadata",
        json={"metadata": {"igs_affection": 88}},
        headers=hdrs,
    ).status_code == 200
    st_chat = client.post("/api/chats/get", json={"file_name": f"{sid}.jsonl"}, headers=hdrs)
    assert st_chat.status_code == 200
    assert st_chat.json()[0]["chat_metadata"]["igs_affection"] == 88

    f_up = client.post(
        "/api/files/upload",
        json={"name": "igs-settings.json", "data": base64.b64encode(b'{"theme":"dark"}').decode()},
        headers=hdrs,
    )
    assert f_up.status_code == 200
    assert client.get(f_up.json()["path"], headers=hdrs).json() == {"theme": "dark"}

    png_bytes = _make_chara_png({
        "spec": "chara_card_v2",
        "data": {
            "name": "星野梦美",
            "description": "天象馆解说员",
            "first_mes": "[location: 天象馆]\n欢迎光临！",
            "character_book": {
                "entries": [{"comment": "天象馆规则", "keys": ["星空"], "content": "禁止带饮料进入。", "enabled": True}]
            },
        },
    })
    img_up = client.post(
        "/api/images/upload",
        json={"image": base64.b64encode(png_bytes).decode(), "ch_name": "igs-media", "filename": "test_cg", "format": "png"},
        headers=hdrs,
    )
    assert img_up.status_code == 200
    assert client.get(img_up.json()["path"], headers=hdrs).status_code == 200
    assert "test_cg.png" in client.post("/api/images/list", json={"folder": "igs-media"}, headers=hdrs).json()
    assert client.post("/api/images/delete", json={"path": img_up.json()["path"]}, headers=hdrs).json()["ok"] is True
    assert client.get(img_up.json()["path"], headers=hdrs).status_code == 404
    assert client.post("/api/files/delete", json={"path": f_up.json()["path"]}, headers=hdrs).json()["ok"] is True

    # 5. 导入 SillyTavern PNG 角色卡（含内嵌世界书）
    imp = client.post(
        "/api/igs/sessions/import_card",
        files={"file": ("yumemi.png", png_bytes, "image/png")},
        headers=hdrs,
    )
    assert imp.status_code == 200
    imp_data = imp.json()
    assert imp_data["session"]["character_name"] == "星野梦美"
    assert imp_data["session"]["world_count"] >= 2
    assert (igs_root / imp_data["session"]["id"] / "media" / "avatar.png").is_file()

    # 6. 安全校验：CORS 代理拦截内网 SSRF，支持 probe 探测
    assert client.get("/proxy/http://127.0.0.1:18765/api/health", headers=hdrs).status_code == 403
    assert client.get("/proxy/https://example.com/igs-proxy-probe", headers=hdrs).status_code == 400

    # 7. 中间 AGY 对话页复用 igs:<session_id> 隔离存储对话历史
    conv_create = client.post(f"/api/projects/igs:{sid}/conversations", json={"title": "讨论大纲"}, headers=hdrs)
    assert conv_create.status_code == 200
    assert (igs_root / sid / ".novelagy" / "conversations.json").is_file()

    # 8. 副 LLM 桥接 novelagy://acp 与 SSE 主生成测试
    sec = client.post(
        "/api/backends/chat-completions/generate",
        json={"custom_url": "novelagy://acp", "messages": [{"role": "user", "content": "测试"}]},
        headers=hdrs,
    )
    assert sec.status_code == 200
    assert "铃音" in sec.json()["choices"][0]["message"]["content"]

    gen = client.post(
        f"/api/igs/sessions/{sid}/generate",
        json={"user_text": "继续", "mode": "normal"},
        headers=hdrs,
    )
    assert gen.status_code == 200
    assert "text_delta" in gen.text and "铃音" in gen.text

    # 9. 内部目录过滤（如 _repo_sparse）与角色头像路由兼容
    (igs_root / "_repo_sparse").mkdir(parents=True, exist_ok=True)
    listed_ids = [item["id"] for item in client.get("/api/igs/sessions", headers=hdrs).json()["sessions"]]
    assert "_repo_sparse" not in listed_ids
    av_resp = client.get(f"/characters/{imp_data['session']['id']}.png", headers=hdrs)
    assert av_resp.status_code == 200 and av_resp.headers["content-type"].startswith("image/png")
    fallback_av = client.get(f"/characters/{sid}.png", headers=hdrs)
    assert fallback_av.status_code == 200 and fallback_av.headers["content-type"].startswith("image/png")
