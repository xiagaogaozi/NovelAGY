"""小说正文文件变更监听（带防抖），用于实时通知 iOS 阅读器刷新。"""

from __future__ import annotations

import asyncio
import threading
import time
from pathlib import Path
from typing import Awaitable, Callable

from watchdog.events import FileSystemEvent, FileSystemEventHandler
from watchdog.observers import Observer


ChapterChangeCallback = Callable[[str, str], Awaitable[None]]


class _TxtDebounceHandler(FileSystemEventHandler):
    def __init__(
        self,
        novels_root: Path,
        ignored_dirs: set[str],
        loop: asyncio.AbstractEventLoop,
        callback: ChapterChangeCallback,
        debounce_sec: float = 0.6,
    ) -> None:
        self.novels_root = novels_root.resolve()
        self.ignored_dirs = ignored_dirs
        self.loop = loop
        self.callback = callback
        self.debounce_sec = debounce_sec
        # 按项目级合并防抖：批量导入数千章时仅合并触发一次刷新广播，杜绝广播风暴
        self._timers: dict[str, threading.Timer] = {}
        self._latest_chapter: dict[str, str] = {}
        self._lock = threading.Lock()

    def _extract_project_and_chapter(self, path_str: str) -> tuple[str, str] | None:
        p = Path(path_str).resolve()
        if p.suffix.lower() != ".txt":
            return None
        try:
            rel = p.relative_to(self.novels_root)
        except ValueError:
            return None
        parts = rel.parts
        if len(parts) < 2:
            return None
        project_id = parts[0]
        if project_id.startswith(".") or project_id in self.ignored_dirs:
            return None
        if any(part.startswith(".") for part in parts[1:]):
            return None
        chapter_id = Path(*parts[1:]).as_posix()
        return project_id, chapter_id

    def _schedule(self, path_str: str) -> None:
        extracted = self._extract_project_and_chapter(path_str)
        if not extracted:
            return
        project_id, chapter_id = extracted

        def fire() -> None:
            with self._lock:
                self._timers.pop(project_id, None)
                latest_ch = self._latest_chapter.pop(project_id, chapter_id)
            asyncio.run_coroutine_threadsafe(self.callback(project_id, latest_ch), self.loop)

        with self._lock:
            self._latest_chapter[project_id] = chapter_id
            old = self._timers.pop(project_id, None)
            if old:
                old.cancel()
            timer = threading.Timer(self.debounce_sec, fire)
            timer.daemon = True
            self._timers[project_id] = timer
            timer.start()

    def on_modified(self, event: FileSystemEvent) -> None:
        if not event.is_directory:
            self._schedule(event.src_path)

    def on_created(self, event: FileSystemEvent) -> None:
        if not event.is_directory:
            self._schedule(event.src_path)

    def on_moved(self, event: FileSystemEvent) -> None:
        if not event.is_directory:
            dest = getattr(event, "dest_path", "")
            if dest:
                self._schedule(dest)


class NovelFileWatcher:
    """封装 watchdog Observer 生命周期。"""

    def __init__(
        self,
        novels_root: Path,
        ignored_dirs: set[str],
        loop: asyncio.AbstractEventLoop,
        callback: ChapterChangeCallback,
    ) -> None:
        self.novels_root = novels_root
        self.handler = _TxtDebounceHandler(novels_root, ignored_dirs, loop, callback)
        self.observer = Observer()

    def start(self) -> None:
        if self.novels_root.exists():
            self.observer.schedule(self.handler, str(self.novels_root), recursive=True)
            self.observer.start()

    def stop(self) -> None:
        if self.observer.is_alive():
            self.observer.stop()
            self.observer.join(timeout=2.0)
