"""NovelAGY 电脑端 Bridge 服务配置管理。"""

from __future__ import annotations

import os
import secrets
from pathlib import Path
from pydantic import BaseModel


BASE_DIR = Path(__file__).resolve().parent
TOKEN_FILE = BASE_DIR / ".pairing_token"
DEFAULT_NOVELS_ROOT = BASE_DIR.parent / "novels"
DEFAULT_IGS_ROOT = BASE_DIR.parent / "igs"
DEFAULT_IGS_REPO = "https://github.com/Anyno001/Immersive-Galgame-System-AnyNo001.git"


def load_or_create_token(reset: bool = False) -> str:
    """读取或生成持久化局域网配对 Token。"""
    if not reset and TOKEN_FILE.exists():
        token = TOKEN_FILE.read_text(encoding="utf-8").strip()
        if token:
            return token
    token = secrets.token_urlsafe(24)
    TOKEN_FILE.write_text(token, encoding="utf-8")
    return token


class ServerConfig(BaseModel):
    """Bridge 服务运行时配置。"""

    novels_root: Path = Path(os.environ.get("NOVELAGY_ROOT", str(DEFAULT_NOVELS_ROOT)))
    igs_root: Path = Path(os.environ.get("NOVELAGY_IGS_ROOT", str(DEFAULT_IGS_ROOT)))
    igs_upstream_repo: str = os.environ.get("NOVELAGY_IGS_REPO", DEFAULT_IGS_REPO)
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
