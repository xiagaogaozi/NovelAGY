"""本地对话元数据与消息历史持久化（每本小说项目独立维护）。"""

from __future__ import annotations

import json
import os
import time
import uuid
from pathlib import Path
from typing import Any


class ConversationStore:
    """将每本小说的对话列表与历史消息保存在 `<项目>/.novelagy/conversations.json`。"""

    def __init__(self, meta_dir: Path) -> None:
        self.file = meta_dir / "conversations.json"

    def _load(self) -> list[dict[str, Any]]:
        try:
            data = json.loads(self.file.read_text(encoding="utf-8")) if self.file.exists() else []
            return data if isinstance(data, list) else []
        except (json.JSONDecodeError, OSError):
            return []

    def _save(self, items: list[dict[str, Any]]) -> None:
        self.file.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.file.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(items, ensure_ascii=False, indent=2), encoding="utf-8")
        os.replace(tmp, self.file)

    def list_conversations(self) -> list[dict[str, Any]]:
        items = sorted(self._load(), key=lambda x: x.get("updated_at", 0), reverse=True)
        return [
            {
                "id": it["id"],
                "title": it.get("title", "新对话"),
                "agy_conversation_id": it.get("agy_conversation_id"),
                "created_at": it.get("created_at", 0),
                "updated_at": it.get("updated_at", 0),
                "message_count": len(it.get("messages", [])),
            }
            for it in items
        ]

    def create_conversation(self, title: str = "新对话") -> dict[str, Any]:
        items, now = self._load(), time.time()
        raw = {
            "id": uuid.uuid4().hex[:12],
            "title": title.strip() or "新对话",
            "agy_conversation_id": None,
            "created_at": now,
            "updated_at": now,
            "messages": [],
        }
        items.insert(0, raw)
        self._save(items)
        return raw

    def get_conversation(self, conv_id: str) -> dict[str, Any] | None:
        return next((x for x in self._load() if x.get("id") == conv_id), None)

    def update_agy_id(self, conv_id: str, agy_conv_id: str) -> None:
        items = self._load()
        for item in items:
            if item.get("id") == conv_id:
                item["agy_conversation_id"] = agy_conv_id
                item["updated_at"] = time.time()
                self._save(items)
                return

    def append_message(self, conv_id: str, message: dict[str, Any]) -> None:
        items = self._load()
        for item in items:
            if item.get("id") == conv_id:
                item.setdefault("messages", []).append(message)
                if item.get("title") in ("", "新对话") and message.get("role") == "user":
                    text = str(message.get("text", "")).strip()
                    if text:
                        item["title"] = text[:20] + ("..." if len(text) > 20 else "")
                item["updated_at"] = time.time()
                self._save(items)
                return

    def delete_message(self, conv_id: str, msg_id: str) -> bool:
        items = self._load()
        for item in items:
            if item.get("id") == conv_id:
                msgs = item.get("messages", [])
                kept = [m for m in msgs if m.get("id") != msg_id]
                if len(kept) != len(msgs):
                    item["messages"] = kept
                    item["updated_at"] = time.time()
                    self._save(items)
                    return True
                return False
        return False

    def delete_conversation(self, conv_id: str) -> bool:
        items = self._load()
        kept = [x for x in items if x.get("id") != conv_id]
        if len(kept) == len(items):
            return False
        self._save(kept)
        return True
