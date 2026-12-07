"""本地对话元数据与消息历史持久化（每本小说项目独立维护）。"""

from __future__ import annotations

import json
import time
import uuid
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any


@dataclass
class ConversationMeta:
    id: str
    title: str
    agy_conversation_id: str | None = None
    created_at: float = field(default_factory=time.time)
    updated_at: float = field(default_factory=time.time)
    messages: list[dict[str, Any]] = field(default_factory=list)


class ConversationStore:
    """将每本小说的对话列表与历史消息保存在 `<项目>/.novelagy/conversations.json`。"""

    def __init__(self, meta_dir: Path) -> None:
        self.file = meta_dir / "conversations.json"

    def _load(self) -> list[dict[str, Any]]:
        if not self.file.exists():
            return []
        try:
            data = json.loads(self.file.read_text(encoding="utf-8"))
            return data if isinstance(data, list) else []
        except (json.JSONDecodeError, OSError):
            return []

    def _save(self, items: list[dict[str, Any]]) -> None:
        self.file.parent.mkdir(parents=True, exist_ok=True)
        self.file.write_text(json.dumps(items, ensure_ascii=False, indent=2), encoding="utf-8")

    def list_conversations(self) -> list[dict[str, Any]]:
        items = self._load()
        items.sort(key=lambda x: x.get("updated_at", 0), reverse=True)
        return [
            {
                "id": item["id"],
                "title": item.get("title", "新对话"),
                "agy_conversation_id": item.get("agy_conversation_id"),
                "created_at": item.get("created_at", 0),
                "updated_at": item.get("updated_at", 0),
                "message_count": len(item.get("messages", [])),
            }
            for item in items
        ]

    def create_conversation(self, title: str = "新对话") -> dict[str, Any]:
        items = self._load()
        now = time.time()
        meta = ConversationMeta(
            id=uuid.uuid4().hex[:12],
            title=title.strip() or "新对话",
            created_at=now,
            updated_at=now,
        )
        raw = asdict(meta)
        items.insert(0, raw)
        self._save(items)
        return raw

    def get_conversation(self, conv_id: str) -> dict[str, Any] | None:
        for item in self._load():
            if item.get("id") == conv_id:
                return item
        return None

    def update_agy_id(self, conv_id: str, agy_conv_id: str) -> None:
        items = self._load()
        for item in items:
            if item.get("id") == conv_id:
                item["agy_conversation_id"] = agy_conv_id
                item["updated_at"] = time.time()
                break
        self._save(items)

    def append_message(self, conv_id: str, message: dict[str, Any]) -> None:
        items = self._load()
        for item in items:
            if item.get("id") == conv_id:
                msgs = item.setdefault("messages", [])
                msgs.append(message)
                if item.get("title") in ("", "新对话") and message.get("role") == "user":
                    text = str(message.get("text", "")).strip()
                    if text:
                        item["title"] = text[:20] + ("..." if len(text) > 20 else "")
                item["updated_at"] = time.time()
                break
        self._save(items)

    def delete_message(self, conv_id: str, msg_id: str) -> bool:
        items = self._load()
        changed = False
        for item in items:
            if item.get("id") == conv_id:
                msgs = item.get("messages", [])
                new_msgs = [m for m in msgs if m.get("id") != msg_id]
                if len(new_msgs) != len(msgs):
                    item["messages"] = new_msgs
                    item["updated_at"] = time.time()
                    changed = True
                break
        if changed:
            self._save(items)
        return changed

    def delete_conversation(self, conv_id: str) -> bool:
        items = self._load()
        new_items = [x for x in items if x.get("id") != conv_id]
        if len(new_items) == len(items):
            return False
        self._save(new_items)
        return True
