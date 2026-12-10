"""小说正文文件变更监听（按项目防抖合并），用于实时通知 iOS 阅读器刷新。"""

from __future__ import annotations

import asyncio
import threading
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
        self._timers: dict[str, threading.Timer] = {}
        self._latest: dict[str, str] = {}
        self._lock = threading.Lock()

    def _schedule(self, path_str: str) -> None:
        p = Path(path_str).resolve()
        if p.suffix.lower() != ".txt":
            return
        try:
            parts = p.relative_to(self.novels_root).parts
        except ValueError:
            return
        if len(parts) < 2 or parts[0].startswith(".") or parts[0] in self.ignored_dirs:
            return
        if any(part.startswith(".") for part in parts[1:]):
            return
        project_id, chapter_id = parts[0], Path(*parts[1:]).as_posix()

        def fire() -> None:
            with self._lock:
                self._timers.pop(project_id, None)
                ch = self._latest.pop(project_id, chapter_id)
            asyncio.run_coroutine_threadsafe(self.callback(project_id, ch), self.loop)

        with self._lock:
            self._latest[project_id] = chapter_id
            if old := self._timers.pop(project_id, None):
                old.cancel()
            t = threading.Timer(self.debounce_sec, fire)
            t.daemon = True
            self._timers[project_id] = t
            t.start()

    def on_any_event(self, event: FileSystemEvent) -> None:
        if event.is_directory or event.event_type not in ("modified", "created", "moved"):
            return
        target = getattr(event, "dest_path", "") if event.event_type == "moved" else event.src_path
        if target:
            self._schedule(target)


class NovelFileWatcher:
    """封装 watchdog Observer 生命周期。"""

    def __init__(self, novels_root: Path, ignored_dirs: set[str], loop: asyncio.AbstractEventLoop, callback: ChapterChangeCallback) -> None:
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
