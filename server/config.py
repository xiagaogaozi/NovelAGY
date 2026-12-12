"""NovelAGY 电脑端 Bridge 服务配置与持久化状态管理。"""

from __future__ import annotations

import json
import os
import secrets
import time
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


def _read_json_dict(path: Path) -> dict[str, Any]:
    try:
        if path.is_file():
            data = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                return data
    except Exception:
        pass
    return {}


def _write_json_atomic(path: Path, data: Any, mode: int | None = None) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.parent / f".{path.name}.{os.getpid()}.{secrets.token_hex(6)}.tmp"
    try:
        tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
        if mode is not None and os.name != "nt":
            os.chmod(tmp, mode)
        os.replace(tmp, path)
    except Exception:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass
        raise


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
        for p in (TOKEN_FILE, PERSISTENT_TOKEN_FILE):
            _write_token_safely(p, env_token)
        return env_token

    if not reset:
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
    for p in (TOKEN_FILE, PERSISTENT_TOKEN_FILE):
        _write_token_safely(p, token)
    return token


def load_pairing_state() -> dict[str, Any]:
    """读取固化的配对地址元数据（记住上次稳定的局域网 IP、端口与公网地址，防止二维码漂移）。"""
    return _read_json_dict(PERSISTENT_PAIRING_STATE_FILE)


def save_pairing_state(updates: dict[str, Any]) -> None:
    """持久化配对地址元数据到 ~/.novelagy/pairing_state.json。"""
    state = load_pairing_state()
    changed = False
    for k, v in updates.items():
        if v is not None and state.get(k) != v:
            state[k] = v
            changed = True
    if changed:
        try:
            _write_json_atomic(PERSISTENT_PAIRING_STATE_FILE, state)
        except OSError:
            pass


def load_user_state(path: Path | None = None) -> dict[str, Any]:
    """读取跨重装/跨设备持久化的客户端状态（朗读预设、自建端口地址、阅读位置、书签、排版偏好）。"""
    raw = _read_json_dict(path or PERSISTENT_USER_STATE_FILE)
    return {
        "tts_config": raw["tts_config"] if isinstance(raw.get("tts_config"), dict) else None,
        "reader_theme": raw["reader_theme"] if isinstance(raw.get("reader_theme"), dict) else None,
        "reader_progress": raw["reader_progress"] if isinstance(raw.get("reader_progress"), dict) else {},
        "bookmarks": raw["bookmarks"] if isinstance(raw.get("bookmarks"), dict) else {},
        "updated_at": float(raw["updated_at"]) if isinstance(raw.get("updated_at"), (int, float)) else 0.0,
    }


def merge_save_user_state(patch: dict[str, Any], path: Path | None = None) -> dict[str, Any]:
    """按时间戳安全增量合并并原子持久化用户状态，避免旧设备/未同步状态覆盖新进度。"""
    target = path or PERSISTENT_USER_STATE_FILE
    state = load_user_state(target)
    now = time.time()

    def _ts(obj: Any) -> float:
        return float(obj["updated_at"]) if isinstance(obj, dict) and isinstance(obj.get("updated_at"), (int, float)) else 0.0

    for key in ("tts_config", "reader_theme"):
        inc = patch.get(key)
        if isinstance(inc, dict):
            inc_ts = _ts(inc) or now
            if state.get(key) is None or inc_ts >= _ts(state.get(key)):
                state[key] = {**inc, "updated_at": inc_ts}

    if isinstance(patch.get("reader_progress"), dict):
        cur = dict(state["reader_progress"])
        for pid, entry in patch["reader_progress"].items():
            if isinstance(pid, str) and pid and isinstance(entry, dict):
                inc_ts = _ts(entry) or now
                if pid not in cur or inc_ts >= _ts(cur.get(pid)):
                    cur[pid] = {**entry, "updated_at": inc_ts}
        state["reader_progress"] = cur

    if isinstance(patch.get("bookmarks"), dict):
        cur_bm = dict(state["bookmarks"])
        for pid, entry in patch["bookmarks"].items():
            if not isinstance(pid, str) or not pid:
                continue
            if isinstance(entry, list):
                cur_bm[pid] = {"items": entry, "updated_at": now}
            elif isinstance(entry, dict) and isinstance(entry.get("items"), list):
                inc_ts = _ts(entry) or now
                if pid not in cur_bm or inc_ts >= _ts(cur_bm.get(pid)):
                    cur_bm[pid] = {"items": entry["items"], "updated_at": inc_ts}
        state["bookmarks"] = cur_bm

    state["updated_at"] = now
    _write_json_atomic(target, state)
    return state


class ServerConfig(BaseModel):
    """Bridge 服务运行时配置。"""

    novels_root: Path = Path(os.environ.get("NOVELAGY_ROOT", str(DEFAULT_NOVELS_ROOT)))
    igs_root: Path = Path(os.environ.get("NOVELAGY_IGS_ROOT", str(DEFAULT_IGS_ROOT)))
    igs_upstream_repo: str = os.environ.get("NOVELAGY_IGS_REPO", DEFAULT_IGS_REPO)
    user_state_file: Path = Path(os.environ.get("NOVELAGY_USER_STATE_FILE", str(PERSISTENT_USER_STATE_FILE)))
    ignored_dirs: set[str] = {"NovelAGY", ".agent-presets", ".git", "__pycache__", ".venv", "node_modules"}
    host: str = os.environ.get("NOVELAGY_HOST", "0.0.0.0")
    port: int = int(os.environ.get("NOVELAGY_PORT", "18765"))
    public_url: str = os.environ.get("NOVELAGY_PUBLIC_URL", "")
    pairing_token: str = os.environ.get("NOVELAGY_TOKEN", "")
    agy_bin: str = os.environ.get("NOVELAGY_AGY_BIN", "agy")
    default_model: str = os.environ.get("NOVELAGY_MODEL", "gemini-4-neon-high")
    default_effort: str = os.environ.get("NOVELAGY_EFFORT", "medium")
    allowed_upload_exts: set[str] = {
        ".txt", ".md", ".json", ".pdf", ".png", ".jpg", ".jpeg", ".webp",
        ".gif", ".zip", ".docx", ".epub", ".csv", ".yaml", ".yml",
    }

    def model_post_init(self, __context: object) -> None:
        if not self.pairing_token:
            self.pairing_token = load_or_create_token()
