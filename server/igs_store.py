"""IGS（Immersive Galgame System）独立数据存储层：与 novels/ 物理隔离，支持 Markdown 双视图与角色卡导入。"""
from __future__ import annotations

import base64, json, re, shutil, struct, time, zlib
from contextlib import suppress
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

_RESERVED_NAMES = frozenset({"_dist", "_global", ".git", ".igs", "__pycache__"})
_INVALID_NAME_RE = re.compile(r'[\\/:*?"<>|\x00-\x1f]')
_STORY_FILE_RE = re.compile(r"^(\d{4})_(user|ai|sys)\.md$", re.IGNORECASE)


class IGSStoreError(ValueError):
    """IGS 存储业务错误。"""


@dataclass(slots=True)
class IGSSessionSummary:
    id: str; name: str; character_name: str; user_name: str
    message_count: int; world_count: int; updated_at: float; preview: str; avatar_url: str = ""
    def to_dict(self) -> dict[str, Any]: return asdict(self)


def _sanitize_name(raw: str, fallback: str = "未命名剧本") -> str:
    cleaned = _INVALID_NAME_RE.sub("_", (raw or "").strip()).strip(". ")
    return cleaned[:80] if cleaned and cleaned not in _RESERVED_NAMES and cleaned not in (".", "..") else fallback


def _extract_png_chara_json(raw_bytes: bytes) -> dict[str, Any] | None:
    """解析 SillyTavern 角色卡 PNG 的 tEXt/zTXt/iTXt chunk（优先 ccv3，次选 chara）。"""
    if len(raw_bytes) < 16 or raw_bytes[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    pos, found = 8, {}
    while pos + 12 <= len(raw_bytes):
        length = struct.unpack(">I", raw_bytes[pos : pos + 4])[0]
        ctype, dstart = raw_bytes[pos + 4 : pos + 8], pos + 8
        dend = dstart + length
        if dend + 4 > len(raw_bytes):
            break
        chunk, pos = raw_bytes[dstart:dend], dend + 4
        if ctype == b"IEND":
            break
        if ctype not in (b"tEXt", b"zTXt", b"iTXt") or (nul := chunk.find(b"\x00")) <= 0:
            continue
        if (key := chunk[:nul].decode("latin-1", "ignore").lower()) not in ("chara", "ccv3"):
            continue
        with suppress(Exception):
            if ctype == b"tEXt":
                found[key] = chunk[nul + 1 :].decode("latin-1", "ignore").strip()
            elif ctype == b"zTXt" and nul + 2 <= len(chunk):
                found[key] = zlib.decompress(chunk[nul + 2 :]).decode("utf-8", "ignore").strip()
            elif ctype == b"iTXt" and len(rest := chunk[nul + 1 :]) >= 2:
                comp, p = rest[0], 2
                for _ in range(2):
                    p = len(rest) if (nxt := rest.find(b"\x00", p)) == -1 else nxt + 1
                found[key] = (zlib.decompress(rest[p:]) if comp == 1 else rest[p:]).decode("utf-8", "ignore").strip()
    if not (val := found.get("ccv3") or found.get("chara")):
        return None
    with suppress(Exception):
        return json.loads(val) if val.startswith("{") else json.loads(base64.b64decode(val + "=" * (-len(val) % 4)).decode("utf-8", "replace"))
    return None


class IGSStore:
    """管理 igs/ 下的所有 IGS 剧本存档、Markdown 剧情、世界书与全局配置/媒体。"""

    def __init__(self, root: Path) -> None:
        self.root = root.resolve()
        self.root.mkdir(parents=True, exist_ok=True)
        self.global_images_dir.mkdir(parents=True, exist_ok=True)

    @property
    def dist_dir(self) -> Path: return self.root / "_dist"
    @property
    def global_dir(self) -> Path: return self.root / "_global"
    @property
    def global_images_dir(self) -> Path: return self.global_dir / "images"

    def _safe_session_dir(self, session_id: str, must_exist: bool = True) -> Path:
        sid = (session_id or "").strip()
        if not sid or sid[0] in "._" or sid in _RESERVED_NAMES or any(c in sid for c in ("/", "\\", "..")):
            raise IGSStoreError("非法的 IGS 存档名")
        target = (self.root / sid).resolve()
        if target.parent != self.root:
            raise IGSStoreError("非法路径访问")
        if must_exist and not target.is_dir():
            raise IGSStoreError(f"IGS 存档不存在：{sid}")
        return target

    def session_dir(self, session_id: str) -> Path: return self._safe_session_dir(session_id, must_exist=True)

    def _unique_session_id(self, desired: str) -> str:
        base = _sanitize_name(desired)
        return base if not (self.root / base).exists() else next((f"{base}_{i}" for i in range(2, 1000) if not (self.root / f"{base}_{i}").exists()), f"{base}_{int(time.time())}")

    def list_sessions(self) -> list[IGSSessionSummary]:
        out: list[IGSSessionSummary] = []
        if self.root.exists():
            for entry in self.root.iterdir():
                if entry.is_dir() and entry.name[0] not in "._" and entry.name not in _RESERVED_NAMES:
                    with suppress(Exception):
                        out.append(self._summarize_session(entry))
        return sorted(out, key=lambda x: x.updated_at, reverse=True)

    def _summarize_session(self, sdir: Path) -> IGSSessionSummary:
        card, chat, wdir = self._read_json(sdir / "card.json", {}), self._load_chat_raw(sdir), sdir / "world"
        wcnt = sum(1 for p in wdir.glob("*.md") if p.is_file()) if wdir.is_dir() else 0
        latest = max([sdir.stat().st_mtime] + [p.stat().st_mtime for p in (sdir / ".igs" / "chat.json", sdir / ".igs" / "metadata.json", sdir / "card.json") if p.is_file()])
        preview = next((re.sub(r"\s+", " ", str(m.get("mes") or "").strip())[:90] for m in reversed(chat) if str(m.get("mes") or "").strip()), "")
        avatar = f"/api/igs/sessions/{sdir.name}/media/avatar.png" if (sdir / "media" / "avatar.png").is_file() else ""
        return IGSSessionSummary(id=sdir.name, name=str(card.get("name") or sdir.name), character_name=str(card.get("character_name") or card.get("name") or sdir.name), user_name=str(card.get("user_name") or "User"), message_count=len(chat), world_count=wcnt, updated_at=latest, preview=preview, avatar_url=avatar)

    def create_session(self, name: str, *, character_name: str = "", user_name: str = "User", description: str = "", first_message: str = "", world_notes: str = "", extra_card: dict[str, Any] | None = None) -> dict[str, Any]:
        sid = self._unique_session_id(name)
        sdir = self.root / sid
        for sub in ("story", "world", "media", ".igs"):
            (sdir / sub).mkdir(parents=True, exist_ok=True)
        char_name, u_name = (character_name or "").strip() or sid, (user_name or "").strip() or "User"
        opening = (first_message or "").strip() or "[location: 初始场景]\n[time: 傍晚]\n\n夜色缓缓垂落，故事从这里拉开帷幕。"
        self._write_json(sdir / "card.json", {"id": sid, "name": (name or sid).strip(), "character_name": char_name, "user_name": u_name, "description": (description or "").strip(), "first_mes": opening, "created_at": time.time(), **(extra_card or {})})
        if description.strip():
            (sdir / "world" / "01_角色设定.md").write_text(f"# {char_name} 角色设定\n\n{description.strip()}\n", encoding="utf-8")
        if world_notes.strip():
            (sdir / "world" / "02_世界观与背景.md").write_text(f"# 世界观与背景设定\n\n{world_notes.strip()}\n", encoding="utf-8")
        self.save_chat(sid, [{"name": char_name, "is_user": False, "is_system": False, "send_date": int(time.time() * 1000), "mes": opening, "swipe_id": 0, "swipes": [opening], "swipe_info": [{}], "extra": {}}])
        self.save_metadata(sid, {})
        return self.get_session_detail(sid)

    def import_character_card(self, filename: str, raw_bytes: bytes) -> dict[str, Any]:
        if not raw_bytes:
            raise IGSStoreError("上传的角色卡文件为空")
        is_png = Path(filename or "card.json").suffix.lower() == ".png" or raw_bytes[:8] == b"\x89PNG\r\n\x1a\n"
        if is_png:
            if (card_obj := _extract_png_chara_json(raw_bytes)) is None:
                raise IGSStoreError("未能从 PNG 中解析到 SillyTavern 角色卡数据（chara/ccv3）")
        else:
            try:
                card_obj = json.loads(raw_bytes.decode("utf-8-sig"))
            except Exception as exc:
                raise IGSStoreError(f"解析角色卡 JSON 失败：{exc}") from exc
        if not isinstance(card_obj, dict):
            raise IGSStoreError("角色卡格式无效")

        inner = card_obj.get("data") if isinstance(card_obj.get("data"), dict) else card_obj
        char_name = str(inner.get("name") or Path(filename).stem or "导入剧本").strip()
        desc, pers, scen, sys_p = (str(inner.get(k) or "").strip() for k in ("description", "personality", "scenario", "system_prompt"))
        detail = self.create_session(
            name=char_name, character_name=char_name,
            description="\n\n".join(p for p in (desc, f"## 性格\n{pers}" if pers else "", f"## 场景\n{scen}" if scen else "") if p),
            first_message=str(inner.get("first_mes") or "").strip(), world_notes=sys_p,
            extra_card={"personality": pers, "scenario": scen, "system_prompt": sys_p, "alternate_greetings": inner.get("alternate_greetings") or [], "imported_from": filename},
        )
        sid, sdir = detail["session"]["id"], self._safe_session_dir(detail["session"]["id"])
        if is_png:
            (sdir / "media" / "avatar.png").write_bytes(raw_bytes)
        if isinstance(cbook := inner.get("character_book"), dict):
            entries = cbook.get("entries") or []
            for idx, entry in enumerate(entries.values() if isinstance(entries, dict) else entries, 1):
                if isinstance(entry, dict) and entry.get("enabled") is not False and (content := str(entry.get("content") or "").strip()):
                    title = _sanitize_name(str(entry.get("comment") or entry.get("name") or f"条目{idx}"), f"条目{idx}")
                    kline = f"关键词：{', '.join(str(k) for k in keys)}\n\n" if (keys := entry.get("keys") or []) else ""
                    (sdir / "world" / f"wb_{idx:03d}_{title}.md").write_text(f"# {title}\n\n{kline}{content}\n", encoding="utf-8")
        return self.get_session_detail(sid)

    def delete_session(self, session_id: str) -> None: shutil.rmtree(self._safe_session_dir(session_id, must_exist=True))

    def get_session_detail(self, session_id: str) -> dict[str, Any]:
        sdir = self._safe_session_dir(session_id, must_exist=True)
        return {"session": self._summarize_session(sdir).to_dict(), "card": self._read_json(sdir / "card.json", {}), "chat": self.load_chat(session_id), "metadata": self.load_metadata(session_id), "world_files": self.list_world_files(session_id)}

    def _load_chat_raw(self, sdir: Path) -> list[dict[str, Any]]:
        return raw if isinstance(raw := self._read_json(sdir / ".igs" / "chat.json", []), list) else []

    def load_chat(self, session_id: str) -> list[dict[str, Any]]:
        sdir = self._safe_session_dir(session_id, must_exist=True)
        chat_path, chat = sdir / ".igs" / "chat.json", self._load_chat_raw(sdir)
        chat_mtime, dirty = (chat_path.stat().st_mtime if chat_path.is_file() else 0.0), False
        if (story_dir := sdir / "story").is_dir():
            for fp in sorted(story_dir.glob("*.md")):
                if (m := _STORY_FILE_RE.match(fp.name)) and 0 <= (idx := int(m.group(1)) - 1) < len(chat) and fp.stat().st_mtime > chat_mtime + 0.5:
                    if (new_txt := fp.read_text(encoding="utf-8").strip()) != str(chat[idx].get("mes") or "").strip():
                        chat[idx]["mes"] = new_txt
                        swipes, sid_i = chat[idx].get("swipes"), int(chat[idx].get("swipe_id") or 0)
                        if isinstance(swipes, list) and 0 <= sid_i < len(swipes):
                            swipes[sid_i] = new_txt
                        dirty = True
        if dirty:
            self._write_json(chat_path, chat)
        return chat

    def save_chat(self, session_id: str, messages: list[dict[str, Any]]) -> list[dict[str, Any]]:
        sdir = self._safe_session_dir(session_id, must_exist=True)
        (sdir / ".igs").mkdir(parents=True, exist_ok=True)
        (story_dir := sdir / "story").mkdir(parents=True, exist_ok=True)
        norm, expected = [], set()
        for idx, raw in enumerate(messages):
            if not isinstance(raw, dict):
                continue
            item, mes = dict(raw), str(raw.get("mes") or "")
            if not isinstance(item.get("swipes"), list) or not item["swipes"]:
                item["swipes"], item["swipe_id"] = [mes], 0
            else:
                si = int(item.get("swipe_id") or 0)
                item["swipe_id"] = si if 0 <= si < len(item["swipes"]) else 0
            if not isinstance(item.get("extra"), dict):
                item["extra"] = {}
            norm.append(item)
            fname = f"{idx + 1:04d}_{'user' if item.get('is_user') else ('sys' if item.get('is_system') else 'ai')}.md"
            expected.add(fname)
            fp, target_txt = story_dir / fname, mes + ("\n" if mes and not mes.endswith("\n") else "")
            if not fp.is_file() or fp.read_text(encoding="utf-8") != target_txt:
                fp.write_text(target_txt, encoding="utf-8")
        for old_fp in story_dir.glob("*.md"):
            if _STORY_FILE_RE.match(old_fp.name) and old_fp.name not in expected:
                old_fp.unlink(missing_ok=True)
        self._write_json(sdir / ".igs" / "chat.json", norm)
        return norm

    def load_metadata(self, session_id: str) -> dict[str, Any]:
        return data if isinstance(data := self._read_json(self._safe_session_dir(session_id) / ".igs" / "metadata.json", {}), dict) else {}

    def save_metadata(self, session_id: str, metadata: dict[str, Any]) -> dict[str, Any]:
        sdir = self._safe_session_dir(session_id)
        (sdir / ".igs").mkdir(parents=True, exist_ok=True)
        clean = metadata if isinstance(metadata, dict) else {}
        self._write_json(sdir / ".igs" / "metadata.json", clean)
        return clean

    def list_world_files(self, session_id: str) -> list[dict[str, Any]]:
        wdir = self._safe_session_dir(session_id) / "world"
        return [{"name": fp.name, "title": fp.stem, "char_count": len(txt), "updated_at": fp.stat().st_mtime, "content": txt} for fp in (sorted(wdir.glob("*.md")) if wdir.is_dir() else ()) if fp.is_file() and (txt := fp.read_text(encoding="utf-8", errors="replace")) is not None]

    def save_world_file(self, session_id: str, filename: str, content: str) -> dict[str, Any]:
        (wdir := self._safe_session_dir(session_id) / "world").mkdir(parents=True, exist_ok=True)
        fp = (wdir / (_sanitize_name(Path(filename).stem, "设定") + ".md")).resolve()
        if fp.parent != wdir.resolve():
            raise IGSStoreError("非法的设定文件名")
        fp.write_text(content, encoding="utf-8")
        return {"name": fp.name, "title": fp.stem, "char_count": len(content), "updated_at": fp.stat().st_mtime}

    def save_global_file(self, filename: str, raw_bytes: bytes) -> Path:
        fp = (self.global_dir / _sanitize_name(Path(filename).name, "igs-settings.json")).resolve()
        if fp.parent != self.global_dir.resolve():
            raise IGSStoreError("非法的全局文件名")
        fp.write_bytes(raw_bytes)
        return fp

    def read_global_file(self, filename: str) -> Path | None:
        if not (clean := _sanitize_name(Path(filename).name, "")):
            return None
        fp = (self.global_dir / clean).resolve()
        return fp if fp.parent == self.global_dir.resolve() and fp.is_file() else None

    def save_uploaded_image(self, ch_name: str, filename: str, fmt: str, raw_bytes: bytes) -> str:
        safe_dir, safe_ext = _sanitize_name(ch_name or "igs-media", "igs-media"), re.sub(r"[^a-z0-9]", "", (fmt or "png").lower()) or "png"
        stem, tdir = _sanitize_name(Path(filename or f"img_{int(time.time() * 1000)}").stem, "image"), (self.global_images_dir / safe_dir).resolve()
        if not str(tdir).startswith(str(self.global_images_dir.resolve())):
            raise IGSStoreError("非法的图片目录")
        tdir.mkdir(parents=True, exist_ok=True)
        (fp := tdir / f"{stem}.{safe_ext}").write_bytes(raw_bytes)
        return f"/user/images/{safe_dir}/{fp.name}"

    def delete_global_file(self, filename: str) -> bool:
        fp = self.read_global_file(filename)
        return (fp.unlink(missing_ok=True) or True) if fp else False

    def list_user_images(self, folder: str = "", sort_field: str = "date", sort_order: str = "asc") -> list[str]:
        parts = [p for p in Path(folder or "").parts if p not in ("", ".", "..")]
        tdir = (self.global_images_dir.joinpath(*parts) if parts else self.global_images_dir).resolve()
        if not str(tdir).startswith(str(self.global_images_dir.resolve())) or not tdir.is_dir():
            return []
        files = sorted((fp for fp in tdir.iterdir() if fp.is_file()), key=(lambda p: p.stat().st_mtime) if sort_field == "date" else (lambda p: p.name.lower()), reverse=(sort_order == "desc"))
        return [fp.name for fp in files]

    def delete_user_image(self, rel_path: str) -> bool:
        fp = self.resolve_user_image(re.sub(r"^/?user/images/", "", (rel_path or "").strip()))
        return (fp.unlink(missing_ok=True) or True) if fp else False

    def resolve_user_image(self, rel_path: str) -> Path | None:
        parts = [p for p in Path(rel_path).parts if p not in ("", ".", "..")]
        fp = self.global_images_dir.joinpath(*parts).resolve() if parts else None
        return fp if fp and str(fp).startswith(str(self.global_images_dir.resolve())) and fp.is_file() else None

    def resolve_session_media(self, session_id: str, filename: str) -> Path | None:
        mdir = (self._safe_session_dir(session_id) / "media").resolve()
        fp = (mdir / Path(filename).name).resolve()
        return fp if fp.parent == mdir and fp.is_file() else None

    @staticmethod
    def _read_json(path: Path, default: Any) -> Any:
        with suppress(Exception):
            if path.is_file():
                return json.loads(path.read_text(encoding="utf-8"))
        return default

    @staticmethod
    def _write_json(path: Path, data: Any) -> None:
        tmp = path.with_suffix(path.suffix + ".tmp")
        tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
        tmp.replace(path)
