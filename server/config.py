"""NovelAGY 电脑端 Bridge 服务配置管理。"""

from __future__ import annotations

import json
import os
import secrets
from pathlib import Path
from typing import Any
from pydantic import BaseModel


BASE_DIR = Path(__file__).resolve().parent
PLUGIN_ROOT = BASE_DIR.parent
TOKEN_FILE = BASE_DIR / ".pairing_token"
PERSISTENT_STATE_DIR = Path.home() / ".novelagy"
PERSISTENT_TOKEN_FILE = PERSISTENT_STATE_DIR / "pairing_token"
PERSISTENT_PAIRING_STATE_FILE = PERSISTENT_STATE_DIR / "pairing_state.json"
PERSISTENT_USER_STATE_FILE = PERSISTENT_STATE_DIR / "user_state.json"
DEFAULT_NOVELS_ROOT = PLUGIN_ROOT / "novels"
DEFAULT_IGS_ROOT = PLUGIN_ROOT / "igs"
DEFAULT_IGS_REPO = "https://github.com/Anyno001/Immersive-Galgame-System-AnyNo001.git"


def _write_token_safely(path: Path, token: str) -> None:
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(token, encoding="utf-8")
        if os.name != "nt":
            os.chmod(path, 0o600)
    except OSError:
        pass


def load_or_create_token(reset: bool = False) -> str:
    """读取或生成永久持久化配对 Token（双份固化在插件目录与 ~/.novelagy/，重启/更新/重装均不变化）。"""
    env_token = os.environ.get("NOVELAGY_TOKEN", "").strip()
    if not reset and env_token:
        _write_token_safely(TOKEN_FILE, env_token)
        _write_token_safely(PERSISTENT_TOKEN_FILE, env_token)
        return env_token

    if not reset:
        # 优先沿用现有插件目录 Token（保障已配对手机零断连），并同步备份到独立持久目录
        for primary, mirror in ((TOKEN_FILE, PERSISTENT_TOKEN_FILE), (PERSISTENT_TOKEN_FILE, TOKEN_FILE)):
            if primary.exists():
                try:
                    token = primary.read_text(encoding="utf-8").strip()
                except OSError:
                    token = ""
                if token:
                    if not mirror.exists() or mirror.read_text(encoding="utf-8").strip() != token:
                        _write_token_safely(mirror, token)
                    return token

    token = secrets.token_urlsafe(24)
    _write_token_safely(TOKEN_FILE, token)
    _write_token_safely(PERSISTENT_TOKEN_FILE, token)
    return token


def load_pairing_state() -> dict[str, Any]:
    """读取固化的配对地址元数据（记住上次稳定的局域网 IP、端口与公网地址，防止二维码漂移）。"""
    try:
        if PERSISTENT_PAIRING_STATE_FILE.is_file():
            data = json.loads(PERSISTENT_PAIRING_STATE_FILE.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                return data
    except Exception:
        pass
    return {}


def save_pairing_state(updates: dict[str, Any]) -> None:
    """持久化配对地址元数据到 ~/.novelagy/pairing_state.json。"""
    try:
        state = load_pairing_state()
        changed = False
        for k, v in updates.items():
            if v is not None and state.get(k) != v:
                state[k] = v
                changed = True
        if changed:
            PERSISTENT_STATE_DIR.mkdir(parents=True, exist_ok=True)
            PERSISTENT_PAIRING_STATE_FILE.write_text(
                json.dumps(state, ensure_ascii=False, indent=2),
                encoding="utf-8",
            )
    except OSError:
        pass


def load_user_state(path: Path | None = None) -> dict[str, Any]:
    """读取跨重装/跨设备持久化的客户端状态（朗读预设、自建端口地址、阅读位置、书签、排版偏好）。"""
    target = path or PERSISTENT_USER_STATE_FILE
    base: dict[str, Any] = {
        "tts_config": None,
        "reader_theme": None,
        "reader_progress": {},
        "bookmarks": {},
        "updated_at": 0.0,
    }
    try:
        if target.is_file():
            raw = json.loads(target.read_text(encoding="utf-8"))
            if isinstance(raw, dict):
                if isinstance(raw.get("tts_config"), dict):
                    base["tts_config"] = raw["tts_config"]
                if isinstance(raw.get("reader_theme"), dict):
                    base["reader_theme"] = raw["reader_theme"]
                if isinstance(raw.get("reader_progress"), dict):
                    base["reader_progress"] = raw["reader_progress"]
                if isinstance(raw.get("bookmarks"), dict):
                    base["bookmarks"] = raw["bookmarks"]
                if isinstance(raw.get("updated_at"), (int, float)):
                    base["updated_at"] = float(raw["updated_at"])
    except Exception:
        pass
    return base


def merge_save_user_state(patch: dict[str, Any], path: Path | None = None) -> dict[str, Any]:
    """按时间戳安全增量合并并原子持久化用户状态，避免旧设备/未同步状态覆盖新进度。"""
    import time as _time

    target = path or PERSISTENT_USER_STATE_FILE
    state = load_user_state(target)
    now = _time.time()

    def _ts(obj: Any) -> float:
        if isinstance(obj, dict):
            v = obj.get("updated_at")
            if isinstance(v, (int, float)):
                return float(v)
        return 0.0

    # 1. 顶层配置块（tts_config / reader_theme）
    for key in ("tts_config", "reader_theme"):
        incoming = patch.get(key)
        if isinstance(incoming, dict):
            inc_ts = _ts(incoming) or now
            cur_ts = _ts(state.get(key))
            if state.get(key) is None or inc_ts >= cur_ts:
                merged_block = dict(incoming)
                merged_block["updated_at"] = inc_ts
                state[key] = merged_block

    # 2. 按书籍 ID 合并阅读进度
    inc_progress = patch.get("reader_progress")
    if isinstance(inc_progress, dict):
        cur_map = dict(state.get("reader_progress") or {})
        for pid, entry in inc_progress.items():
            if not isinstance(pid, str) or not pid or not isinstance(entry, dict):
                continue
            inc_ts = _ts(entry) or now
            cur_ts = _ts(cur_map.get(pid))
            if pid not in cur_map or inc_ts >= cur_ts:
                cleaned = dict(entry)
                cleaned["updated_at"] = inc_ts
                cur_map[pid] = cleaned
        state["reader_progress"] = cur_map

    # 3. 按书籍 ID 合并书签列表
    inc_bookmarks = patch.get("bookmarks")
    if isinstance(inc_bookmarks, dict):
        cur_bm = dict(state.get("bookmarks") or {})
        for pid, entry in inc_bookmarks.items():
            if not isinstance(pid, str) or not pid:
                continue
            if isinstance(entry, list):
                cur_bm[pid] = {"items": entry, "updated_at": now}
            elif isinstance(entry, dict) and isinstance(entry.get("items"), list):
                inc_ts = _ts(entry) or now
                cur_ts = _ts(cur_bm.get(pid))
                if pid not in cur_bm or inc_ts >= cur_ts:
                    cur_bm[pid] = {"items": entry["items"], "updated_at": inc_ts}
        state["bookmarks"] = cur_bm

    state["updated_at"] = now
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp = target.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(state, ensure_ascii=False, indent=2), encoding="utf-8")
    os.replace(tmp, target)
    return state


class ServerConfig(BaseModel):
    """Bridge 服务运行时配置。"""

    novels_root: Path = Path(os.environ.get("NOVELAGY_ROOT", str(DEFAULT_NOVELS_ROOT)))
    igs_root: Path = Path(os.environ.get("NOVELAGY_IGS_ROOT", str(DEFAULT_IGS_ROOT)))
    igs_upstream_repo: str = os.environ.get("NOVELAGY_IGS_REPO", DEFAULT_IGS_REPO)
    user_state_file: Path = Path(os.environ.get("NOVELAGY_USER_STATE_FILE", str(PERSISTENT_USER_STATE_FILE)))
    ignored_dirs: set[str] = {
        "NovelAGY",
        ".agent-presets",
        ".git",
        "__pycache__",
        ".venv",
        "node_modules",
    }
    host: str = os.environ.get("NOVELAGY_HOST", "0.0.0.0")
    port: int = int(os.environ.get("NOVELAGY_PORT", "18765"))
    public_url: str = os.environ.get("NOVELAGY_PUBLIC_URL", "")
    pairing_token: str = os.environ.get("NOVELAGY_TOKEN", "")
    agy_bin: str = os.environ.get("NOVELAGY_AGY_BIN", "agy")
    default_model: str = os.environ.get("NOVELAGY_MODEL", "gemini-4-neon-high")
    default_effort: str = os.environ.get("NOVELAGY_EFFORT", "medium")
    allowed_upload_exts: set[str] = {
        ".txt",
        ".md",
        ".json",
        ".pdf",
        ".png",
        ".jpg",
        ".jpeg",
        ".webp",
        ".gif",
        ".zip",
        ".docx",
        ".epub",
        ".csv",
        ".yaml",
        ".yml",
    }

    def model_post_init(self, __context: object) -> None:
        if not self.pairing_token:
            self.pairing_token = load_or_create_token()
