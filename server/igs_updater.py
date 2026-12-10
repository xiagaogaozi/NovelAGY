"""IGS（Immersive Galgame System）上游产物稀疏同步器。"""
from __future__ import annotations

import asyncio
import json
import os
import shutil
import time
from pathlib import Path
from typing import Any


class IGSUpdater:
    """通过 git sparse-checkout 仅同步作者仓库 app/dist/ 到本地 igs/_dist/。"""

    def __init__(self, igs_root: Path, upstream_repo: str) -> None:
        self.igs_root = igs_root.resolve()
        self.upstream_repo = upstream_repo
        self.repo_cache_dir = self.igs_root / "_repo_sparse"
        self.dist_dir = self.igs_root / "_dist"
        self._lock = asyncio.Lock()
        self._syncing = False
        self._last_error = ""
        self._last_synced_at = 0.0

    def get_status(self) -> dict[str, Any]:
        m = self._read_manifest(self.dist_dir / "manifest.json") or {}
        return {
            "installed": bool(m and (self.dist_dir / "igs.bundle.js").is_file()),
            "version": str(m.get("version") or ""),
            "name": str(m.get("name") or "Immersive Galgame System"),
            "entry": str(m.get("entry") or "igs.bundle.js"),
            "style": str(m.get("style") or "igs.bundle.css"),
            "upstream_repo": self.upstream_repo,
            "syncing": self._syncing,
            "last_synced_at": self._last_synced_at,
            "last_error": self._last_error,
        }

    @staticmethod
    def _read_manifest(path: Path) -> dict[str, Any] | None:
        if path.is_file():
            try:
                data = json.loads(path.read_text(encoding="utf-8"))
                return data if isinstance(data, dict) else None
            except Exception:
                pass
        return None

    async def _run_git(self, args: list[str], cwd: Path, timeout: float = 240.0) -> str:
        env = {**os.environ, "GODEBUG": os.environ.get("GODEBUG", "tlsmlkem=0"), "GIT_TERMINAL_PROMPT": "0"}
        proc = await asyncio.create_subprocess_exec("git", *args, cwd=str(cwd), stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT, env=env)
        try:
            out_bytes, _ = await asyncio.wait_for(proc.communicate(), timeout=timeout)
        except asyncio.TimeoutError:
            proc.kill()
            raise RuntimeError(f"git {' '.join(args[:2])} 超时（>{int(timeout)}s）")
        out = (out_bytes or b"").decode("utf-8", "replace").strip()
        if int(proc.returncode or 0) != 0:
            raise RuntimeError(f"git {' '.join(args[:2])} 失败：{out[-300:]}")
        return out

    async def sync_from_upstream(self, ref: str = "main") -> dict[str, Any]:
        async with self._lock:
            self._syncing, self._last_error = True, ""
            try:
                self.igs_root.mkdir(parents=True, exist_ok=True)
                clean_ref = (ref or "main").strip()
                if not (self.repo_cache_dir / ".git").is_dir():
                    shutil.rmtree(self.repo_cache_dir, ignore_errors=True)
                    await self._run_git(["clone", "--depth", "1", "--filter=blob:none", "--sparse", "--branch", clean_ref, self.upstream_repo, str(self.repo_cache_dir)], self.igs_root, 300.0)
                    await self._run_git(["sparse-checkout", "set", "--no-cone", "/app/dist/", "!/app/dist/igs.bundle.debug.js"], self.repo_cache_dir, 600.0)
                else:
                    for lock_rel in (".git/index.lock", ".git/info/sparse-checkout.lock", ".git/shallow.lock"):
                        (self.repo_cache_dir / lock_rel).unlink(missing_ok=True)
                    await self._run_git(["fetch", "--depth", "1", "origin", clean_ref], self.repo_cache_dir, 300.0)
                    await self._run_git(["reset", "--hard", "FETCH_HEAD"], self.repo_cache_dir, 120.0)

                src_dist = self.repo_cache_dir / "app" / "dist"
                if not self._read_manifest(src_dist / "manifest.json") or not (src_dist / "igs.bundle.js").is_file():
                    raise RuntimeError("作者仓库 app/dist 缺少 manifest.json 或 igs.bundle.js")

                stage, backup = self.igs_root / f"_dist_stage_{int(time.time())}", self.igs_root / "_dist_old"
                shutil.rmtree(stage, ignore_errors=True)
                shutil.rmtree(backup, ignore_errors=True)
                shutil.copytree(src_dist, stage)
                if self.dist_dir.exists():
                    self.dist_dir.rename(backup)
                stage.rename(self.dist_dir)
                shutil.rmtree(backup, ignore_errors=True)

                self._last_synced_at = time.time()
                status = self.get_status()
                return {"ok": True, "message": f"已同步作者最新 IGS v{status['version']}", **status}
            except Exception as exc:
                self._last_error = str(exc)
                raise
            finally:
                self._syncing = False
