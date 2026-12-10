"""IGS（Immersive Galgame System）独立数据存储层。

设计原则：
1. 与小说正文目录 `novels/` 完全分离，独立存放在 `igs/` 根目录；
2. 每个 IGS 剧本/存档独立成子目录 `igs/<session_id>/`：
   - `story/0001_ai.md`, `story/0002_user.md` ...：人类与 Antigravity 可直接阅读编辑的 Markdown 剧情楼层；
   - `world/*.md`：世界观、人物设定与世界书条目（Markdown，供 AGY 与 IGS 共同读取）；
   - `media/`：本存档生成的立绘/CG/音频缓存；
   - `card.json`：角色卡元信息（支持空白新建或导入 SillyTavern PNG/JSON 角色卡）；
   - `.igs/chat.json`：完整 SillyTavern 兼容 chat[] 数组（含 swipes / swipe_id / extra），100% 无损保留 IGS 状态；
   - `.igs/metadata.json`：完整 IGS `chatMetadata`（好感度、随身系统、卡牌、角色 DNA、服装等）；
3. `igs/_global/` 存放全局 IGS 配置（`igs-settings.json`）与共享媒体图（`images/`）；
4. `igs/_dist/` 存放稀疏同步的作者官方 `app/dist/` 产物。
"""
from __future__ import annotations

import base64
import json
import re
import shutil
import struct
import time
import zlib
from dataclasses import dataclass
from pathlib import Path
from typing import Any


_RESERVED_NAMES = frozenset({"_dist", "_global", ".git", ".igs", "__pycache__"})
_INVALID_NAME_RE = re.compile(r'[\\/:*?"<>|\x00-\x1f]')
_STORY_FILE_RE = re.compile(r"^(\d{4})_(user|ai|sys)\.md$", re.IGNORECASE)


class IGSStoreError(ValueError):
    """IGS 存储业务错误。"""


@dataclass(slots=True)
class IGSSessionSummary:
    id: str
    name: str
    character_name: str
    user_name: str
    message_count: int
    world_count: int
    updated_at: float
    preview: str
    avatar_url: str = ""

    def to_dict(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "name": self.name,
            "character_name": self.character_name,
            "user_name": self.user_name,
            "message_count": self.message_count,
            "world_count": self.world_count,
            "updated_at": self.updated_at,
            "preview": self.preview,
            "avatar_url": self.avatar_url,
        }


def _sanitize_name(raw: str, fallback: str = "未命名剧本") -> str:
    cleaned = _INVALID_NAME_RE.sub("_", (raw or "").strip()).strip(". ")
    if not cleaned or cleaned in _RESERVED_NAMES or cleaned in (".", ".."):
        return fallback
    return cleaned[:80]


def _extract_png_chara_json(raw_bytes: bytes) -> dict[str, Any] | None:
    """解析 SillyTavern 角色卡 PNG 的 tEXt/iTXt/zTXt chunk（优先 ccv3，次选 chara）。"""
    if len(raw_bytes) < 16 or raw_bytes[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    pos = 8
    found: dict[str, str] = {}
    while pos + 12 <= len(raw_bytes):
        length = struct.unpack(">I", raw_bytes[pos : pos + 4])[0]
        ctype = raw_bytes[pos + 4 : pos + 8]
        data_start = pos + 8
        data_end = data_start + length
        if data_end + 4 > len(raw_bytes):
            break
        chunk = raw_bytes[data_start:data_end]
        pos = data_end + 4
        if ctype == b"tEXt":
            nul = chunk.find(b"\x00")
            if nul > 0:
                key = chunk[:nul].decode("latin-1", "ignore").lower()
                if key in ("chara", "ccv3"):
                    found[key] = chunk[nul + 1 :].decode("latin-1", "ignore").strip()
        elif ctype == b"zTXt":
            nul = chunk.find(b"\x00")
            if nul > 0 and nul + 2 <= len(chunk):
                key = chunk[:nul].decode("latin-1", "ignore").lower()
                if key in ("chara", "ccv3"):
                    try:
                        found[key] = zlib.decompress(chunk[nul + 2 :]).decode("utf-8", "ignore").strip()
                    except Exception:
                        pass
        elif ctype == b"iTXt":
            nul = chunk.find(b"\x00")
            if nul > 0:
                key = chunk[:nul].decode("latin-1", "ignore").lower()
                if key in ("chara", "ccv3"):
                    rest = chunk[nul + 1 :]
                    if len(rest) >= 2:
                        comp_flag = rest[0]
                        p = 2
                        # 跳过 language tag 与 translated keyword 两个以 \x00 结尾的字段
                        for _ in range(2):
                            nxt = rest.find(b"\x00", p)
                            if nxt == -1:
                                p = len(rest)
                                break
                            p = nxt + 1
                        payload = rest[p:]
                        try:
                            if comp_flag == 1:
                                payload = zlib.decompress(payload)
                            found[key] = payload.decode("utf-8", "ignore").strip()
                        except Exception:
                            pass
        elif ctype == b"IEND":
            break

    b64_val = found.get("ccv3") or found.get("chara")
    if not b64_val:
        return None
    # 兼容直接 JSON 或 Base64 编码 JSON
    try:
        if b64_val.startswith("{"):
            return json.loads(b64_val)
        padded = b64_val + "=" * (-len(b64_val) % 4)
        decoded = base64.b64decode(padded).decode("utf-8", "replace")
        return json.loads(decoded)
    except Exception:
        return None


class IGSStore:
    """管理 `igs/` 目录下的所有 IGS 剧本存档、Markdown 剧情、世界书与全局设置/媒体。"""

    def __init__(self, root: Path) -> None:
        self.root = root.resolve()
        self.root.mkdir(parents=True, exist_ok=True)
        self.global_dir.mkdir(parents=True, exist_ok=True)
        self.global_images_dir.mkdir(parents=True, exist_ok=True)

    @property
    def dist_dir(self) -> Path:
        return self.root / "_dist"

    @property
    def global_dir(self) -> Path:
        return self.root / "_global"

    @property
    def global_images_dir(self) -> Path:
        return self.global_dir / "images"

    def _safe_session_dir(self, session_id: str, must_exist: bool = True) -> Path:
        sid = (session_id or "").strip()
        if not sid or sid.startswith(".") or sid.startswith("_") or sid in _RESERVED_NAMES or "/" in sid or "\\" in sid or ".." in sid:
            raise IGSStoreError("非法的 IGS 存档名")
        target = (self.root / sid).resolve()
        if target.parent != self.root:
            raise IGSStoreError("非法路径访问")
        if must_exist and not target.is_dir():
            raise IGSStoreError(f"IGS 存档不存在：{sid}")
        return target

    def session_dir(self, session_id: str) -> Path:
        return self._safe_session_dir(session_id, must_exist=True)

    def _unique_session_id(self, desired: str) -> str:
        base = _sanitize_name(desired)
        if not (self.root / base).exists():
            return base
        for i in range(2, 1000):
            cand = f"{base}_{i}"
            if not (self.root / cand).exists():
                return cand
        return f"{base}_{int(time.time())}"

    # MARK: - 存档列表 / 创建 / 删除 / 角色卡导入

    def list_sessions(self) -> list[IGSSessionSummary]:
        results: list[IGSSessionSummary] = []
        if not self.root.exists():
            return results
        for entry in self.root.iterdir():
            if not entry.is_dir():
                continue
            if entry.name.startswith(".") or entry.name.startswith("_") or entry.name in _RESERVED_NAMES:
                continue
            try:
                results.append(self._summarize_session(entry))
            except Exception:
                continue
        results.sort(key=lambda item: item.updated_at, reverse=True)
        return results

    def _summarize_session(self, sdir: Path) -> IGSSessionSummary:
        card = self._read_json(sdir / "card.json", {})
        chat = self._load_chat_raw(sdir)
        world_dir = sdir / "world"
        world_count = len([p for p in world_dir.glob("*.md") if p.is_file()]) if world_dir.is_dir() else 0
        latest_mtime = sdir.stat().st_mtime
        for probe in (sdir / ".igs" / "chat.json", sdir / ".igs" / "metadata.json", sdir / "card.json"):
            if probe.is_file():
                latest_mtime = max(latest_mtime, probe.stat().st_mtime)
        preview = ""
        for msg in reversed(chat):
            txt = str(msg.get("mes") or "").strip()
            if txt:
                preview = re.sub(r"\s+", " ", txt)[:90]
                break
        avatar_url = ""
        if (sdir / "media" / "avatar.png").is_file():
            avatar_url = f"/api/igs/sessions/{sdir.name}/media/avatar.png"
        return IGSSessionSummary(
            id=sdir.name,
            name=str(card.get("name") or sdir.name),
            character_name=str(card.get("character_name") or card.get("name") or sdir.name),
            user_name=str(card.get("user_name") or "User"),
            message_count=len(chat),
            world_count=world_count,
            updated_at=latest_mtime,
            preview=preview,
            avatar_url=avatar_url,
        )

    def create_session(
        self,
        name: str,
        *,
        character_name: str = "",
        user_name: str = "User",
        description: str = "",
        first_message: str = "",
        world_notes: str = "",
        extra_card: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        sid = self._unique_session_id(name)
        sdir = self.root / sid
        (sdir / "story").mkdir(parents=True, exist_ok=True)
        (sdir / "world").mkdir(parents=True, exist_ok=True)
        (sdir / "media").mkdir(parents=True, exist_ok=True)
        (sdir / ".igs").mkdir(parents=True, exist_ok=True)

        char_name = (character_name or "").strip() or sid
        u_name = (user_name or "").strip() or "User"
        opening = (first_message or "").strip() or (
            f"[location: 初始场景]\n[time: 傍晚]\n\n夜色缓缓垂落，故事从这里拉开帷幕。"
        )
        card_data: dict[str, Any] = {
            "id": sid,
            "name": (name or sid).strip(),
            "character_name": char_name,
            "user_name": u_name,
            "description": (description or "").strip(),
            "first_mes": opening,
            "created_at": time.time(),
        }
        if extra_card:
            card_data.update(extra_card)
        self._write_json(sdir / "card.json", card_data)

        if description.strip():
            (sdir / "world" / "01_角色设定.md").write_text(
                f"# {char_name} 角色设定\n\n{description.strip()}\n",
                encoding="utf-8",
            )
        if world_notes.strip():
            (sdir / "world" / "02_世界观与背景.md").write_text(
                f"# 世界观与背景设定\n\n{world_notes.strip()}\n",
                encoding="utf-8",
            )

        initial_chat = [
            {
                "name": char_name,
                "is_user": False,
                "is_system": False,
                "send_date": int(time.time() * 1000),
                "mes": opening,
                "swipe_id": 0,
                "swipes": [opening],
                "swipe_info": [{}],
                "extra": {},
            }
        ]
        self.save_chat(sid, initial_chat)
        self.save_metadata(sid, {})
        return self.get_session_detail(sid)

    def import_character_card(self, filename: str, raw_bytes: bytes) -> dict[str, Any]:
        """导入 SillyTavern 角色卡（PNG 内嵌 chara/ccv3 或 JSON）并自动拆分为 igs/<剧本名>/ 目录。"""
        if not raw_bytes:
            raise IGSStoreError("上传的角色卡文件为空")
        ext = Path(filename or "card.json").suffix.lower()
        card_obj: dict[str, Any] | None = None
        is_png = ext == ".png" or raw_bytes[:8] == b"\x89PNG\r\n\x1a\n"
        if is_png:
            card_obj = _extract_png_chara_json(raw_bytes)
            if card_obj is None:
                raise IGSStoreError("未能从 PNG 中解析到 SillyTavern 角色卡数据（chara/ccv3）")
        else:
            try:
                card_obj = json.loads(raw_bytes.decode("utf-8-sig"))
            except Exception as exc:
                raise IGSStoreError(f"解析角色卡 JSON 失败：{exc}") from exc

        if not isinstance(card_obj, dict):
            raise IGSStoreError("角色卡格式无效")

        # 兼容 V1 与 V2/V3（data 子对象）
        inner = card_obj.get("data") if isinstance(card_obj.get("data"), dict) else card_obj
        char_name = str(inner.get("name") or Path(filename).stem or "导入剧本").strip()
        desc = str(inner.get("description") or "").strip()
        personality = str(inner.get("personality") or "").strip()
        scenario = str(inner.get("scenario") or "").strip()
        first_mes = str(inner.get("first_mes") or "").strip()
        system_prompt = str(inner.get("system_prompt") or "").strip()

        desc_parts = [p for p in (desc, f"## 性格\n{personality}" if personality else "", f"## 场景\n{scenario}" if scenario else "") if p]
        detail = self.create_session(
            name=char_name,
            character_name=char_name,
            description="\n\n".join(desc_parts),
            first_message=first_mes,
            world_notes=system_prompt,
            extra_card={
                "personality": personality,
                "scenario": scenario,
                "system_prompt": system_prompt,
                "alternate_greetings": inner.get("alternate_greetings") or [],
                "imported_from": filename,
            },
        )
        sid = detail["session"]["id"]
        sdir = self._safe_session_dir(sid)

        if is_png:
            (sdir / "media" / "avatar.png").write_bytes(raw_bytes)

        # 若角色卡内嵌 character_book（世界书），拆成 world/*.md
        cbook = inner.get("character_book")
        if isinstance(cbook, dict):
            entries = cbook.get("entries") or []
            if isinstance(entries, dict):
                entries = list(entries.values())
            for idx, entry in enumerate(entries, start=1):
                if not isinstance(entry, dict):
                    continue
                if entry.get("enabled") is False:
                    continue
                content = str(entry.get("content") or "").strip()
                if not content:
                    continue
                title = _sanitize_name(str(entry.get("comment") or entry.get("name") or f"条目{idx}"), f"条目{idx}")
                keys = entry.get("keys") or []
                key_line = f"关键词：{', '.join(str(k) for k in keys)}\n\n" if keys else ""
                (sdir / "world" / f"wb_{idx:03d}_{title}.md").write_text(
                    f"# {title}\n\n{key_line}{content}\n",
                    encoding="utf-8",
                )

        return self.get_session_detail(sid)

    def delete_session(self, session_id: str) -> None:
        sdir = self._safe_session_dir(session_id, must_exist=True)
        shutil.rmtree(sdir)

    def get_session_detail(self, session_id: str) -> dict[str, Any]:
        sdir = self._safe_session_dir(session_id, must_exist=True)
        summary = self._summarize_session(sdir)
        card = self._read_json(sdir / "card.json", {})
        chat = self.load_chat(session_id)
        meta = self.load_metadata(session_id)
        world_files = self.list_world_files(session_id)
        return {
            "session": summary.to_dict(),
            "card": card,
            "chat": chat,
            "metadata": meta,
            "world_files": world_files,
        }

    # MARK: - 双视图聊天持久化（.igs/chat.json <-> story/*.md）

    def _load_chat_raw(self, sdir: Path) -> list[dict[str, Any]]:
        raw = self._read_json(sdir / ".igs" / "chat.json", [])
        return raw if isinstance(raw, list) else []

    def load_chat(self, session_id: str) -> list[dict[str, Any]]:
        sdir = self._safe_session_dir(session_id, must_exist=True)
        chat_path = sdir / ".igs" / "chat.json"
        chat = self._load_chat_raw(sdir)
        chat_mtime = chat_path.stat().st_mtime if chat_path.is_file() else 0.0

        # 若用户在电脑端或 AGY 直接编辑了某个 story/XXXX_*.md，以较新 mtime 反向同步回 chat[i].mes
        story_dir = sdir / "story"
        dirty = False
        if story_dir.is_dir():
            for fp in sorted(story_dir.glob("*.md")):
                m = _STORY_FILE_RE.match(fp.name)
                if not m:
                    continue
                idx = int(m.group(1)) - 1
                if 0 <= idx < len(chat) and fp.stat().st_mtime > chat_mtime + 0.5:
                    new_text = fp.read_text(encoding="utf-8").strip()
                    cur_text = str(chat[idx].get("mes") or "").strip()
                    if new_text != cur_text:
                        chat[idx]["mes"] = new_text
                        swipes = chat[idx].get("swipes")
                        swipe_id = int(chat[idx].get("swipe_id") or 0)
                        if isinstance(swipes, list) and 0 <= swipe_id < len(swipes):
                            swipes[swipe_id] = new_text
                        dirty = True
        if dirty:
            self._write_json(chat_path, chat)
        return chat

    def save_chat(self, session_id: str, messages: list[dict[str, Any]]) -> list[dict[str, Any]]:
        sdir = self._safe_session_dir(session_id, must_exist=True)
        (sdir / ".igs").mkdir(parents=True, exist_ok=True)
        story_dir = sdir / "story"
        story_dir.mkdir(parents=True, exist_ok=True)

        normalized: list[dict[str, Any]] = []
        expected_files: set[str] = set()
        for idx, raw in enumerate(messages):
            if not isinstance(raw, dict):
                continue
            item = dict(raw)
            mes = str(item.get("mes") or "")
            if not isinstance(item.get("swipes"), list) or not item["swipes"]:
                item["swipes"] = [mes]
                item["swipe_id"] = 0
            else:
                sid_idx = int(item.get("swipe_id") or 0)
                if not (0 <= sid_idx < len(item["swipes"])):
                    sid_idx = 0
                item["swipe_id"] = sid_idx
            if not isinstance(item.get("extra"), dict):
                item["extra"] = {}
            normalized.append(item)

            role_tag = "user" if item.get("is_user") else ("sys" if item.get("is_system") else "ai")
            fname = f"{idx + 1:04d}_{role_tag}.md"
            expected_files.add(fname)
            fp = story_dir / fname
            target_content = mes + ("\n" if mes and not mes.endswith("\n") else "")
            if not fp.is_file() or fp.read_text(encoding="utf-8") != target_content:
                fp.write_text(target_content, encoding="utf-8")

        # 清理已被删除楼层遗留的旧序号 Markdown 文件
        for old_fp in story_dir.glob("*.md"):
            if _STORY_FILE_RE.match(old_fp.name) and old_fp.name not in expected_files:
                old_fp.unlink(missing_ok=True)

        self._write_json(sdir / ".igs" / "chat.json", normalized)
        return normalized

    def load_metadata(self, session_id: str) -> dict[str, Any]:
        sdir = self._safe_session_dir(session_id, must_exist=True)
        data = self._read_json(sdir / ".igs" / "metadata.json", {})
        return data if isinstance(data, dict) else {}

    def save_metadata(self, session_id: str, metadata: dict[str, Any]) -> dict[str, Any]:
        sdir = self._safe_session_dir(session_id, must_exist=True)
        (sdir / ".igs").mkdir(parents=True, exist_ok=True)
        clean = metadata if isinstance(metadata, dict) else {}
        self._write_json(sdir / ".igs" / "metadata.json", clean)
        return clean

    # MARK: - 世界书与设定读写（world/*.md）

    def list_world_files(self, session_id: str) -> list[dict[str, Any]]:
        sdir = self._safe_session_dir(session_id, must_exist=True)
        wdir = sdir / "world"
        if not wdir.is_dir():
            return []
        out: list[dict[str, Any]] = []
        for fp in sorted(wdir.glob("*.md")):
            if not fp.is_file():
                continue
            txt = fp.read_text(encoding="utf-8", errors="replace")
            out.append(
                {
                    "name": fp.name,
                    "title": fp.stem,
                    "char_count": len(txt),
                    "updated_at": fp.stat().st_mtime,
                    "content": txt,
                }
            )
        return out

    def save_world_file(self, session_id: str, filename: str, content: str) -> dict[str, Any]:
        sdir = self._safe_session_dir(session_id, must_exist=True)
        wdir = sdir / "world"
        wdir.mkdir(parents=True, exist_ok=True)
        clean = _sanitize_name(Path(filename).stem, "设定") + ".md"
        fp = (wdir / clean).resolve()
        if fp.parent != wdir.resolve():
            raise IGSStoreError("非法的设定文件名")
        fp.write_text(content, encoding="utf-8")
        return {"name": fp.name, "title": fp.stem, "char_count": len(content), "updated_at": fp.stat().st_mtime}

    # MARK: - SillyTavern 兼容全局配置与图片存储（/api/files/upload, /api/images/upload）

    def save_global_file(self, filename: str, raw_bytes: bytes) -> Path:
        clean = _sanitize_name(Path(filename).name, "igs-settings.json")
        fp = (self.global_dir / clean).resolve()
        if fp.parent != self.global_dir.resolve():
            raise IGSStoreError("非法的全局文件名")
        fp.write_bytes(raw_bytes)
        return fp

    def read_global_file(self, filename: str) -> Path | None:
        clean = _sanitize_name(Path(filename).name, "")
        if not clean:
            return None
        fp = (self.global_dir / clean).resolve()
        if fp.parent != self.global_dir.resolve() or not fp.is_file():
            return None
        return fp

    def save_uploaded_image(self, ch_name: str, filename: str, fmt: str, raw_bytes: bytes) -> str:
        safe_dir = _sanitize_name(ch_name or "igs-media", "igs-media")
        safe_ext = re.sub(r"[^a-z0-9]", "", (fmt or "png").lower()) or "png"
        stem = _sanitize_name(Path(filename or f"img_{int(time.time()*1000)}").stem, "image")
        target_dir = (self.global_images_dir / safe_dir).resolve()
        if not str(target_dir).startswith(str(self.global_images_dir.resolve())):
            raise IGSStoreError("非法的图片目录")
        target_dir.mkdir(parents=True, exist_ok=True)
        fp = target_dir / f"{stem}.{safe_ext}"
        fp.write_bytes(raw_bytes)
        return f"/user/images/{safe_dir}/{fp.name}"

    def resolve_user_image(self, rel_path: str) -> Path | None:
        parts = [p for p in Path(rel_path).parts if p not in ("", ".", "..")]
        if not parts:
            return None
        fp = (self.global_images_dir.joinpath(*parts)).resolve()
        if not str(fp).startswith(str(self.global_images_dir.resolve())) or not fp.is_file():
            return None
        return fp

    def resolve_session_media(self, session_id: str, filename: str) -> Path | None:
        sdir = self._safe_session_dir(session_id, must_exist=True)
        mdir = (sdir / "media").resolve()
        fp = (mdir / Path(filename).name).resolve()
        if fp.parent != mdir or not fp.is_file():
            return None
        return fp

    # MARK: - JSON 读写工具

    @staticmethod
    def _read_json(path: Path, default: Any) -> Any:
        if not path.is_file():
            return default
        try:
            return json.loads(path.read_text(encoding="utf-8"))
        except Exception:
            return default

    @staticmethod
    def _write_json(path: Path, data: Any) -> None:
        tmp = path.with_suffix(path.suffix + ".tmp")
        tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
        tmp.replace(path)
