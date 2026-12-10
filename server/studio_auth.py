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
from pathlib import Path
from typing import Any

_USERNAME_RE = re.compile(r"^[a-zA-Z0-9_.-]{2,32}$")
_PBKDF2_ROUNDS = 200_000
_SESSION_TTL_SEC = 7 * 24 * 3600


def _hash_password(password: str, salt_hex: str) -> str:
    dk = hashlib.pbkdf2_hmac(
        "sha256",
        password.encode("utf-8"),
        bytes.fromhex(salt_hex),
        _PBKDF2_ROUNDS,
    )
    return dk.hex()


class StudioUserStore:
    """线程安全的本地 JSON 用户库，负责管理员开号、密码校验、归属关系追踪与签名会话。"""

    def __init__(self, store_path: Path) -> None:
        self.store_path = store_path
        self._lock = threading.RLock()
        self._data: dict[str, Any] = self._load_or_init()

    def _load_or_init(self) -> dict[str, Any]:
        if self.store_path.is_file():
            try:
                raw = json.loads(self.store_path.read_text(encoding="utf-8"))
                if isinstance(raw, dict) and isinstance(raw.get("users"), dict):
                    if not raw.get("session_secret"):
                        raw["session_secret"] = secrets.token_hex(32)
                    return raw
            except Exception:
                pass
        return {
            "session_secret": secrets.token_hex(32),
            "users": {},
        }

    def _save_locked(self) -> None:
        self.store_path.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.store_path.with_suffix(".tmp")
        tmp.write_text(json.dumps(self._data, ensure_ascii=False, indent=2), encoding="utf-8")
        try:
            os.chmod(tmp, 0o600)
        except Exception:
            pass
        os.replace(tmp, self.store_path)

    def ensure_admin(self, username: str = "admin", password: str | None = None) -> tuple[str, str | None]:
        """确保至少存在一个管理员账号；若首次创建且未指定密码，自动生成高强度随机密码并返回明文一次。"""
        with self._lock:
            users: dict[str, Any] = self._data["users"]
            for uname, u in users.items():
                if u.get("role") == "admin":
                    if password is not None:
                        self.set_password(uname, password)
                        return uname, password
                    return uname, None
            gen_pw = password or secrets.token_urlsafe(14)
            self.create_user(
                username=username,
                password=gen_pw,
                display_name="管理员",
                role="admin",
                can_upload_voice=True,
                max_keys=50,
            )
            return username, gen_pw

    def create_user(
        self,
        *,
        username: str,
        password: str,
        display_name: str = "",
        role: str = "user",
        can_upload_voice: bool = True,
        max_keys: int = 5,
    ) -> dict[str, Any]:
        uname = (username or "").strip().lower()
        if not _USERNAME_RE.fullmatch(uname):
            raise ValueError("用户名需为 2~32 位字母、数字、点、短横线或下划线")
        pw = (password or "").strip()
        if len(pw) < 6:
            raise ValueError("密码长度不能少于 6 位")
        if role not in ("admin", "user"):
            raise ValueError("角色必须为 admin 或 user")

        with self._lock:
            users: dict[str, Any] = self._data["users"]
            if uname in users:
                raise ValueError(f"用户名「{uname}」已存在")
            salt = secrets.token_hex(16)
            now = time.time()
            rec: dict[str, Any] = {
                "username": uname,
                "display_name": (display_name or uname).strip()[:40],
                "role": role,
                "enabled": True,
                "can_upload_voice": bool(can_upload_voice),
                "max_keys": max(1, min(50, int(max_keys or 5))),
                "password_salt": salt,
                "password_hash": _hash_password(pw, salt),
                "pwd_ver": 1,
                "key_ids": [],
                "private_voice_ids": [],
                "created_at": now,
                "updated_at": now,
            }
            users[uname] = rec
            self._save_locked()
            return self._public_user(rec)

    def authenticate(self, username: str, password: str) -> dict[str, Any] | None:
        uname = (username or "").strip().lower()
        pw = (password or "").strip()
        if not uname or not pw:
            return None
        with self._lock:
            rec = self._data["users"].get(uname)
            if not rec or not rec.get("enabled", True):
                return None
            calc = _hash_password(pw, str(rec.get("password_salt") or ""))
            if not hmac.compare_digest(calc, str(rec.get("password_hash") or "")):
                return None
            return self._public_user(rec)

    def issue_session_token(self, username: str) -> str:
        with self._lock:
            rec = self._data["users"].get(username.lower())
            if not rec or not rec.get("enabled", True):
                raise ValueError("用户不存在或已禁用")
            payload = {
                "u": rec["username"],
                "r": rec["role"],
                "v": int(rec.get("pwd_ver", 1)),
                "exp": int(time.time()) + _SESSION_TTL_SEC,
            }
            raw = base64.urlsafe_b64encode(json.dumps(payload, separators=(",", ":")).encode("utf-8")).decode("ascii")
            sig = hmac.new(
                str(self._data["session_secret"]).encode("utf-8"),
                raw.encode("ascii"),
                hashlib.sha256,
            ).hexdigest()
            return f"{raw}.{sig}"

    def verify_session_token(self, token: str) -> dict[str, Any] | None:
        tok = (token or "").strip()
        if "." not in tok:
            return None
        raw, sig = tok.rsplit(".", 1)
        with self._lock:
            expected = hmac.new(
                str(self._data["session_secret"]).encode("utf-8"),
                raw.encode("ascii"),
                hashlib.sha256,
            ).hexdigest()
            if not hmac.compare_digest(sig, expected):
                return None
            try:
                payload = json.loads(base64.urlsafe_b64decode(raw.encode("ascii")).decode("utf-8"))
            except Exception:
                return None
            if int(payload.get("exp") or 0) < int(time.time()):
                return None
            rec = self._data["users"].get(str(payload.get("u") or "").lower())
            if not rec or not rec.get("enabled", True):
                return None
            if int(rec.get("pwd_ver", 1)) != int(payload.get("v") or 0):
                return None
            return self._public_user(rec)

    def get_user(self, username: str) -> dict[str, Any] | None:
        with self._lock:
            rec = self._data["users"].get((username or "").strip().lower())
            return self._public_user(rec) if rec else None

    def list_users(self) -> list[dict[str, Any]]:
        with self._lock:
            out = [self._public_user(u) for u in self._data["users"].values()]
            out.sort(key=lambda x: (0 if x["role"] == "admin" else 1, x["created_at"]))
            return out

    def update_user(
        self,
        username: str,
        *,
        display_name: str | None = None,
        enabled: bool | None = None,
        can_upload_voice: bool | None = None,
        max_keys: int | None = None,
        new_password: str | None = None,
    ) -> dict[str, Any]:
        uname = (username or "").strip().lower()
        with self._lock:
            rec = self._data["users"].get(uname)
            if not rec:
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
            if new_password is not None and new_password.strip():
                pw = new_password.strip()
                if len(pw) < 6:
                    raise ValueError("新密码长度不能少于 6 位")
                salt = secrets.token_hex(16)
                rec["password_salt"] = salt
                rec["password_hash"] = _hash_password(pw, salt)
                rec["pwd_ver"] = int(rec.get("pwd_ver", 1)) + 1
            rec["updated_at"] = time.time()
            self._save_locked()
            return self._public_user(rec)

    def set_password(self, username: str, new_password: str) -> dict[str, Any]:
        return self.update_user(username, new_password=new_password)

    def delete_user(self, username: str) -> dict[str, Any]:
        uname = (username or "").strip().lower()
        with self._lock:
            rec = self._data["users"].get(uname)
            if not rec:
                raise KeyError(f"用户「{uname}」不存在")
            if rec["role"] == "admin":
                raise ValueError("不能删除管理员账号")
            removed = self._public_user(rec)
            del self._data["users"][uname]
            self._save_locked()
            return removed

    def bind_key_id(self, username: str, key_id: str) -> None:
        uname = (username or "").strip().lower()
        with self._lock:
            rec = self._data["users"].get(uname)
            if not rec:
                return
            ids = list(rec.get("key_ids") or [])
            if key_id not in ids:
                ids.append(key_id)
                rec["key_ids"] = ids
                self._save_locked()

    def unbind_key_id(self, key_id: str) -> None:
        with self._lock:
            changed = False
            for rec in self._data["users"].values():
                ids = list(rec.get("key_ids") or [])
                if key_id in ids:
                    rec["key_ids"] = [x for x in ids if x != key_id]
                    changed = True
            if changed:
                self._save_locked()

    def find_key_owner(self, key_id: str) -> str | None:
        with self._lock:
            for uname, rec in self._data["users"].items():
                if key_id in (rec.get("key_ids") or []):
                    return uname
            return None

    def bind_private_voice(self, username: str, voice_id: str) -> None:
        uname = (username or "").strip().lower()
        with self._lock:
            rec = self._data["users"].get(uname)
            if not rec:
                return
            vids = list(rec.get("private_voice_ids") or [])
            if voice_id not in vids:
                vids.append(voice_id)
                rec["private_voice_ids"] = vids
                self._save_locked()

    def unbind_private_voice(self, voice_id: str) -> None:
        with self._lock:
            changed = False
            for rec in self._data["users"].values():
                vids = list(rec.get("private_voice_ids") or [])
                if voice_id in vids:
                    rec["private_voice_ids"] = [x for x in vids if x != voice_id]
                    changed = True
            if changed:
                self._save_locked()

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
