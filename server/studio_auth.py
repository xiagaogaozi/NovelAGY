"""TTS 网页门户多用户账号、PBKDF2 密码哈希与 HMAC 会话签名存储（仅管理员可开号，禁止自助注册）。"""
from __future__ import annotations

import base64
import hashlib
import hmac
import json
import os
import re
import secrets
import threading
import time
from contextlib import suppress
from pathlib import Path
from typing import Any

_USERNAME_RE = re.compile(r"^[a-zA-Z0-9_.-]{2,32}$")
_PBKDF2_ROUNDS = 200_000
_SESSION_TTL_SEC = 7 * 24 * 3600


def _hash_password(password: str, salt_hex: str) -> str:
    return hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), bytes.fromhex(salt_hex), _PBKDF2_ROUNDS).hex()


class StudioUserStore:
    """线程安全的本地 JSON 用户库，负责管理员开号、密码校验、归属关系追踪与签名会话。"""

    def __init__(self, store_path: Path) -> None:
        self.store_path = store_path
        self._lock = threading.RLock()
        self._data: dict[str, Any] = self._load_or_init()

    def _load_or_init(self) -> dict[str, Any]:
        with suppress(Exception):
            if self.store_path.is_file() and isinstance(raw := json.loads(self.store_path.read_text(encoding="utf-8")), dict) and isinstance(raw.get("users"), dict):
                raw.setdefault("session_secret", secrets.token_hex(32))
                return raw
        return {"session_secret": secrets.token_hex(32), "users": {}}

    def _save_locked(self) -> None:
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.store_path.with_suffix(".tmp")
        tmp.write_text(json.dumps(self._data, ensure_ascii=False, indent=2), encoding="utf-8")
        with suppress(Exception):
            os.chmod(tmp, 0o600)
        os.replace(tmp, self.store_path)

    def _sign(self, raw: str) -> str:
        return hmac.new(str(self._data["session_secret"]).encode("utf-8"), raw.encode("ascii"), hashlib.sha256).hexdigest()

    @staticmethod
    def _norm(username: str) -> str:
        return (username or "").strip().lower()

    @staticmethod
    def _public_user(rec: dict[str, Any]) -> dict[str, Any]:
        return {
            "username": rec["username"],
            "display_name": rec.get("display_name") or rec["username"],
            "role": rec.get("role", "user"),
            "enabled": bool(rec.get("enabled", True)),
            "can_upload_voice": bool(rec.get("can_upload_voice", True)),
            "max_keys": int(rec.get("max_keys", 5)),
            "key_ids": list(rec.get("key_ids") or []),
            "private_voice_ids": list(rec.get("private_voice_ids") or []),
            "created_at": rec.get("created_at", 0),
            "updated_at": rec.get("updated_at", 0),
        }

    def ensure_admin(self, username: str = "admin", password: str | None = None) -> tuple[str, str | None]:
        """确保至少存在一个管理员账号；首次创建且未指定密码时生成随机强密码并返回明文一次。"""
        with self._lock:
            for uname, u in self._data["users"].items():
                if u.get("role") == "admin":
                    if password is not None:
                        self.set_password(uname, password)
                        return uname, password
                    return uname, None
            gen_pw = password or secrets.token_urlsafe(14)
            self.create_user(username=username, password=gen_pw, display_name="管理员", role="admin", can_upload_voice=True, max_keys=50)
            return username, gen_pw

    def create_user(
        self, *, username: str, password: str, display_name: str = "",
        role: str = "user", can_upload_voice: bool = True, max_keys: int = 5,
    ) -> dict[str, Any]:
        uname, pw = self._norm(username), (password or "").strip()
        if not _USERNAME_RE.fullmatch(uname):
            raise ValueError("用户名需为 2~32 位字母、数字、点、短横线或下划线")
        if len(pw) < 6:
            raise ValueError("密码长度不能少于 6 位")
        if role not in ("admin", "user"):
            raise ValueError("角色必须为 admin 或 user")
        with self._lock:
            if uname in self._data["users"]:
                raise ValueError(f"用户名「{uname}」已存在")
            salt, now = secrets.token_hex(16), time.time()
            rec = {
                "username": uname, "display_name": (display_name or uname).strip()[:40], "role": role,
                "enabled": True, "can_upload_voice": bool(can_upload_voice), "max_keys": max(1, min(50, int(max_keys or 5))),
                "password_salt": salt, "password_hash": _hash_password(pw, salt), "pwd_ver": 1,
                "key_ids": [], "private_voice_ids": [], "created_at": now, "updated_at": now,
            }
            self._data["users"][uname] = rec
            self._save_locked()
            return self._public_user(rec)

    def authenticate(self, username: str, password: str) -> dict[str, Any] | None:
        uname, pw = self._norm(username), (password or "").strip()
        if not uname or not pw:
            return None
        with self._lock:
            rec = self._data["users"].get(uname)
            if not rec or not rec.get("enabled", True):
                return None
            if not hmac.compare_digest(_hash_password(pw, str(rec.get("password_salt") or "")), str(rec.get("password_hash") or "")):
                return None
            return self._public_user(rec)

    def issue_session_token(self, username: str) -> str:
        with self._lock:
            rec = self._data["users"].get(self._norm(username))
            if not rec or not rec.get("enabled", True):
                raise ValueError("用户不存在或已禁用")
            payload = {"u": rec["username"], "r": rec["role"], "v": int(rec.get("pwd_ver", 1)), "exp": int(time.time()) + _SESSION_TTL_SEC}
            raw = base64.urlsafe_b64encode(json.dumps(payload, separators=(",", ":")).encode("utf-8")).decode("ascii")
            return f"{raw}.{self._sign(raw)}"

    def verify_session_token(self, token: str) -> dict[str, Any] | None:
        tok = (token or "").strip()
        if "." not in tok:
            return None
        raw, sig = tok.rsplit(".", 1)
        with self._lock:
            if not hmac.compare_digest(sig, self._sign(raw)):
                return None
            try:
                payload = json.loads(base64.urlsafe_b64decode(raw.encode("ascii")).decode("utf-8"))
            except Exception:
                return None
            if int(payload.get("exp") or 0) < int(time.time()):
                return None
            rec = self._data["users"].get(self._norm(str(payload.get("u") or "")))
            if not rec or not rec.get("enabled", True) or int(rec.get("pwd_ver", 1)) != int(payload.get("v") or 0):
                return None
            return self._public_user(rec)

    def get_user(self, username: str) -> dict[str, Any] | None:
        with self._lock:
            rec = self._data["users"].get(self._norm(username))
            return self._public_user(rec) if rec else None

    def list_users(self) -> list[dict[str, Any]]:
        with self._lock:
            return sorted((self._public_user(u) for u in self._data["users"].values()), key=lambda x: (0 if x["role"] == "admin" else 1, x["created_at"]))

    def update_user(
        self, username: str, *, display_name: str | None = None, enabled: bool | None = None,
        can_upload_voice: bool | None = None, max_keys: int | None = None, new_password: str | None = None,
    ) -> dict[str, Any]:
        uname = self._norm(username)
        with self._lock:
            if not (rec := self._data["users"].get(uname)):
                raise KeyError(f"用户「{uname}」不存在")
            if display_name is not None:
                rec["display_name"] = display_name.strip()[:40] or uname
            if enabled is not None:
                if rec["role"] == "admin" and not enabled:
                    raise ValueError("不能禁用管理员账号")
                rec["enabled"] = bool(enabled)
                if not enabled:
                    rec["pwd_ver"] = int(rec.get("pwd_ver", 1)) + 1
            if can_upload_voice is not None:
                rec["can_upload_voice"] = bool(can_upload_voice)
            if max_keys is not None:
                rec["max_keys"] = max(1, min(50, int(max_keys)))
            if new_password is not None and (pw := new_password.strip()):
                if len(pw) < 6:
                    raise ValueError("新密码长度不能少于 6 位")
                salt = secrets.token_hex(16)
                rec.update(password_salt=salt, password_hash=_hash_password(pw, salt), pwd_ver=int(rec.get("pwd_ver", 1)) + 1)
            rec["updated_at"] = time.time()
            self._save_locked()
            return self._public_user(rec)

    def set_password(self, username: str, new_password: str) -> dict[str, Any]:
        return self.update_user(username, new_password=new_password)

    def delete_user(self, username: str) -> dict[str, Any]:
        uname = self._norm(username)
        with self._lock:
            if not (rec := self._data["users"].get(uname)):
                raise KeyError(f"用户「{uname}」不存在")
            if rec["role"] == "admin":
                raise ValueError("不能删除管理员账号")
            removed = self._public_user(rec)
            del self._data["users"][uname]
            self._save_locked()
            return removed

    def _bind_item(self, username: str, field: str, item_id: str) -> None:
        with self._lock:
            if (rec := self._data["users"].get(self._norm(username))) and item_id not in (items := list(rec.get(field) or [])):
                rec[field] = [*items, item_id]
                self._save_locked()

    def _unbind_item(self, field: str, item_id: str) -> None:
        with self._lock:
            changed = False
            for rec in self._data["users"].values():
                if item_id in (items := list(rec.get(field) or [])):
                    rec[field], changed = [x for x in items if x != item_id], True
            if changed:
                self._save_locked()

    def bind_key_id(self, username: str, key_id: str) -> None:
        self._bind_item(username, "key_ids", key_id)

    def unbind_key_id(self, key_id: str) -> None:
        self._unbind_item("key_ids", key_id)

    def find_key_owner(self, key_id: str) -> str | None:
        with self._lock:
            return next((u for u, rec in self._data["users"].items() if key_id in (rec.get("key_ids") or [])), None)

    def bind_private_voice(self, username: str, voice_id: str) -> None:
        self._bind_item(username, "private_voice_ids", voice_id)

    def unbind_private_voice(self, voice_id: str) -> None:
        self._unbind_item("private_voice_ids", voice_id)
