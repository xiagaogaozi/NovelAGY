"""IGS（Immersive Galgame System）上游产物稀疏同步器。

通过 `git clone --depth 1 --filter=blob:none --sparse` 仅同步作者仓库的 `app/dist/` 目录
到本地 `igs/_dist/`，避免下载整个 1GB 历史仓库；支持一键拉取作者最新更新。
"""
from __future__ import annotations

import asyncio
import json
import os
import shutil
import time
from pathlib import Path
from typing import Any


class IGSUpdater:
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
        manifest = self._read_manifest(self.dist_dir / "manifest.json")
        installed = bool(manifest and (self.dist_dir / "igs.bundle.js").is_file())
        return {
            "installed": installed,
            "version": str(manifest.get("version") or "") if manifest else "",
            "name": str(manifest.get("name") or "Immersive Galgame System") if manifest else "Immersive Galgame System",
            "entry": str(manifest.get("entry") or "igs.bundle.js") if manifest else "igs.bundle.js",
            "style": str(manifest.get("style") or "igs.bundle.css") if manifest else "igs.bundle.css",
            "upstream_repo": self.upstream_repo,
            "syncing": self._syncing,
            "last_synced_at": self._last_synced_at,
            "last_error": self._last_error,
        }

    @staticmethod
    def _read_manifest(path: Path) -> dict[str, Any] | None:
        if not path.is_file():
            return None
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
            return data if isinstance(data, dict) else None
        except Exception:
            return None

    async def _run_git(self, args: list[str], cwd: Path, timeout: float = 240.0) -> tuple[int, str]:
        env = os.environ.copy()
        env.setdefault("GODEBUG", "tlsmlkem=0")
        env.setdefault("GIT_TERMINAL_PROMPT", "0")
        proc = await asyncio.create_subprocess_exec(
            "git",
            *args,
            cwd=str(cwd),
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.STDOUT,
            env=env,
        )
        try:
            out_bytes, _ = await asyncio.wait_for(proc.communicate(), timeout=timeout)
        except asyncio.TimeoutError:
            proc.kill()
            raise RuntimeError(f"git {' '.join(args[:2])} 超时（>{int(timeout)}s）")
        out = (out_bytes or b"").decode("utf-8", "replace").strip()
        return int(proc.returncode or 0), out

    async def sync_from_upstream(self, ref: str = "main") -> dict[str, Any]:
        """仅稀疏拉取作者仓库 `app/dist/` 并原子更新到 `igs/_dist/`。"""
        async with self._lock:
            self._syncing = True
            self._last_error = ""
            try:
                self.igs_root.mkdir(parents=True, exist_ok=True)
                clean_ref = (ref or "main").strip()
                if not (self.repo_cache_dir / ".git").is_dir():
                    if self.repo_cache_dir.exists():
                        shutil.rmtree(self.repo_cache_dir, ignore_errors=True)
                    rc, out = await self._run_git(
                        [
                            "clone",
                            "--depth",
                            "1",
                            "--filter=blob:none",
                            "--sparse",
                            "--branch",
                            clean_ref,
                            self.upstream_repo,
                            str(self.repo_cache_dir),
                        ],
                        cwd=self.igs_root,
                        timeout=300.0,
                    )
                    if rc != 0:
                        raise RuntimeError(f"克隆作者 IGS 仓库失败：{out[-300:]}")
                    rc2, out2 = await self._run_git(
                        ["sparse-checkout", "set", "--no-cone", "/app/dist/", "!/app/dist/igs.bundle.debug.js"],
                        cwd=self.repo_cache_dir,
                        timeout=600.0,
                    )
                    if rc2 != 0:
                        raise RuntimeError(f"设置 sparse-checkout 失败：{out2[-300:]}")
                else:
                    # 清理上次异常中断可能残留的 git 锁文件
                    for lock_rel in (".git/index.lock", ".git/info/sparse-checkout.lock", ".git/shallow.lock"):
                        (self.repo_cache_dir / lock_rel).unlink(missing_ok=True)
                    rc_f, out_f = await self._run_git(
                        ["fetch", "--depth", "1", "origin", clean_ref],
                        cwd=self.repo_cache_dir,
                        timeout=300.0,
                    )
                    if rc_f != 0:
                        raise RuntimeError(f"拉取作者更新失败：{out_f[-300:]}")
                    rc_r, out_r = await self._run_git(
                        ["reset", "--hard", "FETCH_HEAD"],
                        cwd=self.repo_cache_dir,
                        timeout=120.0,
                    )
                    if rc_r != 0:
                        raise RuntimeError(f"切换作者最新版失败：{out_r[-300:]}")

                src_dist = self.repo_cache_dir / "app" / "dist"
                manifest = self._read_manifest(src_dist / "manifest.json")
                if not manifest or not (src_dist / "igs.bundle.js").is_file():
                    raise RuntimeError("作者仓库 app/dist 缺少 manifest.json 或 igs.bundle.js")

                # 原子更新 igs/_dist/（先拷贝到临时目录再切换，避免半残状态）
                stage = self.igs_root / f"_dist_stage_{int(time.time())}"
                if stage.exists():
                    shutil.rmtree(stage, ignore_errors=True)
                shutil.copytree(src_dist, stage)
                backup = self.igs_root / "_dist_old"
                if backup.exists():
                    shutil.rmtree(backup, ignore_errors=True)
                if self.dist_dir.exists():
                    self.dist_dir.rename(backup)
                stage.rename(self.dist_dir)
                if backup.exists():
                    shutil.rmtree(backup, ignore_errors=True)

                self._last_synced_at = time.time()
                status = self.get_status()
                return {"ok": True, "message": f"已同步作者最新 IGS v{status['version']}", **status}
            except Exception as exc:
                self._last_error = str(exc)
                raise
            finally:
                self._syncing = False
