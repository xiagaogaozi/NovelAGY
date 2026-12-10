"""离线有声书工坊：批量调 Drama 3 合成章节 MP3 + 精确毫秒时间轴清单、断点续传与离线配音包导入。"""

from __future__ import annotations

import asyncio
import hashlib
import io
import json
import shutil
import subprocess
import time
import unicodedata
import zipfile
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Awaitable, Callable

import httpx

from colab_controller import ColabController
from novel_store import NovelStore, NovelStoreError

AUDIOBOOK_DIR_NAME = "audiobook"
_BREAKERS = frozenset("。！？；.!?")
# 合法 MPEG1 Layer3 128kbps 44.1kHz 单帧静音（417 字节 ≈ 26.12ms），用于无 ffmpeg 环境兜底
_SILENT_MP3_FRAME = b"\xff\xfb\x90\x64" + (b"\x00" * 413)


def has_speakable_content(text: str) -> bool:
    """判断段落是否包含可发声文字（字母/汉字/数字）；纯省略号、标点或分割线返回 False。"""
    for ch in text or "":
        cat = unicodedata.category(ch)
        if cat and cat[0] in ("L", "N"):
            return True
    return False


def write_silence_mp3(output_path: Path, duration_sec: float = 0.5) -> None:
    """生成指定时长的纯静音 MP3，用于离线配音跳过纯标点段落时保留自然停顿。"""
    dur = max(0.2, min(1.5, float(duration_sec)))
    output_path.parent.mkdir(parents=True, exist_ok=True)
    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg:
        try:
            subprocess.run(
                [
                    ffmpeg,
                    "-nostdin",
                    "-hide_banner",
                    "-loglevel",
                    "error",
                    "-y",
                    "-f",
                    "lavfi",
                    "-i",
                    "anullsrc=r=24000:cl=mono",
                    "-t",
                    f"{dur:.2f}",
                    "-c:a",
                    "libmp3lame",
                    "-b:a",
                    "128k",
                    str(output_path),
                ],
                check=True,
                timeout=15,
            )
            if output_path.is_file() and output_path.stat().st_size > 128:
                return
        except Exception:
            pass
    frames = max(8, int(round(dur / 0.02612)))
    output_path.write_bytes(_SILENT_MP3_FRAME * frames)


def _utf16_len(s: str) -> int:
    """计算字符串在 iOS NSString / NSRange 下的 UTF-16 码元长度，确保与 iOS 偏移 100% 对齐。"""
    return len(s.encode("utf-16-le")) // 2


def build_tts_segments(raw_content: str, max_chunk_length: int = 220) -> list[dict[str, Any]]:
    """与 iOS SpeechTTSManager.buildSegments 完全一致的切段算法，输出精确 UTF-16 char_start/char_len。"""
    normalized = raw_content.replace("\r\n", "\n")
    segments: list[dict[str, Any]] = []
    seg_id = 0
    utf16_cursor = 0

    for raw_line in normalized.splitlines(keepends=True):
        line_utf16_len = _utf16_len(raw_line)
        trimmed = raw_line.strip()
        if not trimmed:
            utf16_cursor += line_utf16_len
            continue

        lead_idx = raw_line.find(trimmed)
        lead_utf16 = _utf16_len(raw_line[:lead_idx]) if lead_idx > 0 else 0
        base_loc = utf16_cursor + lead_utf16

        if len(trimmed) <= max_chunk_length:
            segments.append(
                {
                    "id": seg_id,
                    "text": trimmed,
                    "char_start": base_loc,
                    "char_len": _utf16_len(trimmed),
                }
            )
            seg_id += 1
        else:
            sub_start = 0
            n = len(trimmed)
            while sub_start < n:
                remain = n - sub_start
                if remain <= max_chunk_length:
                    raw_sub = trimmed[sub_start:]
                    sub = raw_sub.strip()
                    if sub:
                        sub_offset = _utf16_len(trimmed[:sub_start])
                        segments.append(
                            {
                                "id": seg_id,
                                "text": sub,
                                "char_start": base_loc + sub_offset,
                                "char_len": _utf16_len(raw_sub),
                            }
                        )
                        seg_id += 1
                    break
                split_end = sub_start + max_chunk_length
                idx = split_end - 1
                while idx > sub_start + max_chunk_length // 2:
                    if trimmed[idx] in _BREAKERS:
                        split_end = idx + 1
                        break
                    idx -= 1
                raw_sub = trimmed[sub_start:split_end]
                sub = raw_sub.strip()
                if sub:
                    sub_offset = _utf16_len(trimmed[:sub_start])
                    segments.append(
                        {
                            "id": seg_id,
                            "text": sub,
                            "char_start": base_loc + sub_offset,
                            "char_len": _utf16_len(raw_sub),
                        }
                    )
                    seg_id += 1
                sub_start = split_end

        utf16_cursor += line_utf16_len

    return segments


def chapter_key_hash(chapter_id: str) -> str:
    return hashlib.sha1(chapter_id.encode("utf-8")).hexdigest()[:16]


def probe_audio_duration_ms(path: Path) -> int:
    """使用 ffprobe 获取音频精确毫秒时长；若环境未装 ffprobe 则按 MP3 常见码率兜底估算。"""
    ffprobe = shutil.which("ffprobe")
    if ffprobe:
        try:
            out = subprocess.check_output(
                [
                    ffprobe,
                    "-v",
                    "error",
                    "-show_entries",
                    "format=duration",
                    "-of",
                    "default=noprint_wrappers=1:nokey=1",
                    str(path),
                ],
                text=True,
                timeout=15,
            ).strip()
            sec = float(out)
            if sec > 0:
                return max(100, int(round(sec * 1000)))
        except Exception:
            pass
    # 兜底：假设 128kbps ≈ 16000 B/s
    size = path.stat().st_size if path.is_file() else 0
    return max(300, int((size / 16000.0) * 1000))


def concat_mp3_files(segment_paths: list[Path], output_path: Path) -> None:
    """将多段 MP3 合并为单章完整 MP3（优先 ffmpeg 无损 concat，缺失时直接顺序拼接 MP3 帧）。"""
    output_path.parent.mkdir(parents=True, exist_ok=True)
    if len(segment_paths) == 1:
        shutil.copy2(segment_paths[0], output_path)
        return

    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg:
        list_file = output_path.parent / "_concat_list.txt"
        lines = []
        for p in segment_paths:
            escaped = str(p.resolve()).replace("'", "'\\''")
            lines.append(f"file '{escaped}'")
        list_file.write_text("\n".join(lines) + "\n", encoding="utf-8")
        try:
            subprocess.run(
                [ffmpeg, "-y", "-f", "concat", "-safe", "0", "-i", str(list_file), "-c", "copy", str(output_path)],
                check=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=120,
            )
            return
        except Exception:
            # 编码参数略有差异时回退重编码合并
            try:
                subprocess.run(
                    [
                        ffmpeg,
                        "-y",
                        "-f",
                        "concat",
                        "-safe",
                        "0",
                        "-i",
                        str(list_file),
                        "-c:a",
                        "libmp3lame",
                        "-b:a",
                        "128k",
                        str(output_path),
                    ],
                    check=True,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    timeout=240,
                )
                return
            except Exception:
                pass
        finally:
            try:
                list_file.unlink(missing_ok=True)
            except Exception:
                pass

    # 无 ffmpeg 环境的纯 Python MP3 拼接兜底
    with open(output_path, "wb") as out_f:
        for p in segment_paths:
            out_f.write(p.read_bytes())


@dataclass
class AudiobookJobState:
    job_id: str
    project_id: str
    voice: str
    speed: float
    chapter_ids: list[str]
    auto_shutdown_colab: bool = True
    status: str = "queued"  # queued | starting_colab | running | completed | cancelled | failed
    completed_chapters: int = 0
    current_chapter_id: str = ""
    current_chapter_title: str = ""
    current_segment: int = 0
    current_total_segments: int = 0
    message: str = ""
    error: str = ""
    started_at: float = field(default_factory=time.time)
    updated_at: float = field(default_factory=time.time)

    def to_dict(self) -> dict[str, Any]:
        return {
            "job_id": self.job_id,
            "project_id": self.project_id,
            "voice": self.voice,
            "speed": self.speed,
            "total_chapters": len(self.chapter_ids),
            "completed_chapters": self.completed_chapters,
            "current_chapter_id": self.current_chapter_id,
            "current_chapter_title": self.current_chapter_title,
            "current_segment": self.current_segment,
            "current_total_segments": self.current_total_segments,
            "auto_shutdown_colab": self.auto_shutdown_colab,
            "status": self.status,
            "message": self.message,
            "error": self.error,
            "started_at": self.started_at,
            "updated_at": self.updated_at,
        }


ProgressBroadcastFn = Callable[[dict[str, Any]], Awaitable[None]]


class AudiobookManager:
    """管理小说离线配音的存储、批量 Colab 合成队列与配音包导入。"""

    def __init__(
        self,
        store: NovelStore,
        colab: ColabController,
        broadcast: ProgressBroadcastFn | None = None,
    ) -> None:
        self.store = store
        self.colab = colab
        self.broadcast = broadcast
        self._jobs: dict[str, AudiobookJobState] = {}
        self._tasks: dict[str, asyncio.Task[Any]] = {}

    def _audiobook_root(self, project_id: str) -> Path:
        meta = self.store.ensure_meta_dir(project_id)
        root = meta / AUDIOBOOK_DIR_NAME
        root.mkdir(parents=True, exist_ok=True)
        return root

    def chapter_audio_dir(self, project_id: str, chapter_id: str) -> Path:
        return self._audiobook_root(project_id) / chapter_key_hash(chapter_id)

    def get_chapter_manifest(self, project_id: str, chapter_id: str) -> dict[str, Any] | None:
        d = self.chapter_audio_dir(project_id, chapter_id)
        mp = d / "manifest.json"
        ap = d / "audio.mp3"
        if not mp.is_file() or not ap.is_file():
            return None
        try:
            data = json.loads(mp.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                return data
        except Exception:
            return None
        return None

    def get_chapter_audio_path(self, project_id: str, chapter_id: str) -> Path | None:
        ap = self.chapter_audio_dir(project_id, chapter_id) / "audio.mp3"
        return ap if ap.is_file() else None

    def list_ready_chapters(self, project_id: str) -> list[dict[str, Any]]:
        """列出某本书所有已生成/导入的离线配音章节摘要。"""
        root = self._audiobook_root(project_id)
        ready: list[dict[str, Any]] = []
        for entry in root.iterdir():
            if not entry.is_dir():
                continue
            mp = entry / "manifest.json"
            ap = entry / "audio.mp3"
            if not mp.is_file() or not ap.is_file():
                continue
            try:
                data = json.loads(mp.read_text(encoding="utf-8"))
                ready.append(
                    {
                        "chapter_id": data.get("chapter_id", ""),
                        "chapter_title": data.get("chapter_title", ""),
                        "voice": data.get("voice", ""),
                        "duration_ms": int(data.get("duration_ms") or 0),
                        "size_bytes": ap.stat().st_size,
                        "segment_count": len(data.get("segments") or []),
                        "created_at": float(data.get("created_at") or 0.0),
                    }
                )
            except Exception:
                continue
        return ready

    def delete_chapter_audio(self, project_id: str, chapter_id: str) -> bool:
        d = self.chapter_audio_dir(project_id, chapter_id)
        if d.is_dir():
            shutil.rmtree(d, ignore_errors=True)
            return True
        return False

    def get_project_status(self, project_id: str) -> dict[str, Any]:
        ready = self.list_ready_chapters(project_id)
        active_job = self._jobs.get(project_id)
        return {
            "project_id": project_id,
            "ready_chapters": ready,
            "ready_chapter_ids": [x["chapter_id"] for x in ready if x.get("chapter_id")],
            "job": active_job.to_dict() if active_job else None,
        }

    # MARK: - 批量调用 Drama 3 合成离线配音（支持自动开机 + 断点续传 + 跑完自动关机）

    async def start_batch_generation(
        self,
        project_id: str,
        chapter_ids: list[str] | None = None,
        voice: str | None = None,
        speed: float = 1.0,
        overwrite: bool = False,
        auto_start_colab: bool = True,
        auto_shutdown_colab: bool = True,
    ) -> dict[str, Any]:
        existing = self._tasks.get(project_id)
        if existing and not existing.done():
            raise NovelStoreError("当前书籍已有正在运行的离线配音任务，请先等待完成或取消")

        all_chapters = await asyncio.to_thread(self.store.list_chapters, project_id)
        if not all_chapters:
            raise NovelStoreError("当前小说没有任何章节")

        if chapter_ids:
            valid_set = {c.id for c in all_chapters}
            targets = [cid for cid in chapter_ids if cid in valid_set]
        else:
            targets = [c.id for c in all_chapters]

        if not targets:
            raise NovelStoreError("未找到可配音的目标章节")

        use_voice = (voice or self.colab.default_voice or "mucheng").strip()
        job = AudiobookJobState(
            job_id=f"ab_{int(time.time())}",
            project_id=project_id,
            voice=use_voice,
            speed=max(0.5, min(2.0, float(speed))),
            chapter_ids=targets,
            auto_shutdown_colab=auto_shutdown_colab,
            status="queued",
            message=f"已创建离线配音任务（共 {len(targets)} 章 · 音色 {use_voice}）",
        )
        self._jobs[project_id] = job
        task = asyncio.create_task(
            self._run_batch_job(job, overwrite=overwrite, auto_start_colab=auto_start_colab)
        )
        self._tasks[project_id] = task
        await self._emit_progress(job)
        return job.to_dict()

    async def cancel_job(self, project_id: str) -> dict[str, Any]:
        task = self._tasks.get(project_id)
        job = self._jobs.get(project_id)
        if task and not task.done():
            task.cancel()
        if job and job.status in ("queued", "starting_colab", "running"):
            job.status = "cancelled"
            job.message = "已取消离线配音任务（已完成章节已自动保留）"
            job.updated_at = time.time()
            await self._emit_progress(job)
        return job.to_dict() if job else {"status": "idle"}

    async def _emit_progress(self, job: AudiobookJobState) -> None:
        job.updated_at = time.time()
        if self.broadcast:
            try:
                await self.broadcast({"type": "audiobook.progress", **job.to_dict()})
            except Exception:
                pass

    async def _synthesize_segment_mp3(
        self,
        client: httpx.AsyncClient,
        text: str,
        voice: str,
        speed: float,
    ) -> bytes:
        base = self.colab.tts_base_url
        if not base:
            raise RuntimeError("未配置 Drama 3 TTS 服务地址")
        headers = {"Content-Type": "application/json", "model": "drama-3"}
        if self.colab.tts_api_key:
            headers["Authorization"] = f"Bearer {self.colab.tts_api_key}"

        payload: dict[str, Any] = {
            "text": text,
            "format": "mp3",
            "prosody": {"speed": speed, "volume": 0.0, "normalize_loudness": True},
            "streaming": False,
        }
        if voice:
            payload["reference_id"] = voice

        last_err: Exception | None = None
        for attempt in range(3):
            try:
                resp = await client.post(f"{base}/v1/tts", json=payload, headers=headers)
                if resp.status_code == 200 and len(resp.content) > 128:
                    return resp.content
                raise RuntimeError(f"TTS HTTP {resp.status_code}: {resp.text[:160]}")
            except Exception as exc:
                last_err = exc
                if attempt < 2:
                    await asyncio.sleep(2.0 * (attempt + 1))
        err_desc = f"{type(last_err).__name__}: {last_err}" if last_err else "未知错误"
        raise RuntimeError(f"段落合成失败（{err_desc}）")

    async def _run_batch_job(self, job: AudiobookJobState, overwrite: bool, auto_start_colab: bool) -> None:
        try:
            # 1. 确保 Colab 在线
            health = await self.colab.probe_tts_health(timeout=4.0)
            if health is None:
                if auto_start_colab:
                    job.status = "starting_colab"
                    job.message = "Colab 离线，正在通过家宽沙盒自动开机..."
                    await self._emit_progress(job)
                    await self.colab.start_colab(wait_ready=True)
                    health = await self.colab.probe_tts_health(timeout=4.0)
                if health is None:
                    raise RuntimeError(self.colab.power.message or "Colab 未上线，请先开机后再执行批量配音")

            job.status = "running"
            job.message = "Colab 已就绪，开始批量合成离线配音..."
            await self._emit_progress(job)

            async with httpx.AsyncClient(timeout=180.0, follow_redirects=True) as client:
                for ch_idx, ch_id in enumerate(job.chapter_ids):
                    info, content = await asyncio.to_thread(self.store.read_chapter, job.project_id, ch_id)
                    job.current_chapter_id = ch_id
                    job.current_chapter_title = info.title

                    content_sha = hashlib.sha256(content.encode("utf-8")).hexdigest()
                    out_dir = self.chapter_audio_dir(job.project_id, ch_id)
                    manifest_path = out_dir / "manifest.json"
                    audio_path = out_dir / "audio.mp3"

                    # 断点续传：内容与音色未变则跳过
                    if not overwrite and manifest_path.is_file() and audio_path.is_file():
                        try:
                            old_m = json.loads(manifest_path.read_text(encoding="utf-8"))
                            if old_m.get("content_sha256") == content_sha and old_m.get("voice") == job.voice:
                                job.completed_chapters = ch_idx + 1
                                job.message = f"跳过已有配音：{info.title} ({job.completed_chapters}/{len(job.chapter_ids)})"
                                await self._emit_progress(job)
                                continue
                        except Exception:
                            pass

                    segments = build_tts_segments(content)
                    if not segments:
                        job.completed_chapters = ch_idx + 1
                        continue

                    tmp_dir = out_dir / "segments_tmp"
                    tmp_dir.mkdir(parents=True, exist_ok=True)
                    job.current_total_segments = len(segments)
                    job.current_segment = 0
                    job.message = f"正在配音 [{ch_idx + 1}/{len(job.chapter_ids)}] {info.title}"
                    await self._emit_progress(job)

                    # 4 路并发充分利用 Drama 3 L4 动态合批能力（速度提升约 3~4 倍），并保持严格段序与段级断点续传
                    sem = asyncio.Semaphore(4)
                    seg_files: list[Path | None] = [None] * len(segments)
                    seg_durs: list[int] = [0] * len(segments)
                    completed_segs = 0

                    async def _process_one(s_idx: int, seg: dict[str, Any]) -> None:
                        nonlocal completed_segs
                        seg_sha = hashlib.sha1(f"{job.voice}|{job.speed}|{seg['text']}".encode("utf-8")).hexdigest()[:12]
                        seg_file = tmp_dir / f"{s_idx:04d}_{seg_sha}.mp3"
                        if not seg_file.is_file() or seg_file.stat().st_size < 128:
                            if not has_speakable_content(seg["text"]):
                                pause_sec = max(0.28, min(0.8, 0.5 / max(0.5, job.speed)))
                                await asyncio.to_thread(write_silence_mp3, seg_file, pause_sec)
                            else:
                                async with sem:
                                    mp3_bytes = await self._synthesize_segment_mp3(client, seg["text"], job.voice, job.speed)
                                seg_file.write_bytes(mp3_bytes)
                        dur_ms = await asyncio.to_thread(probe_audio_duration_ms, seg_file)
                        seg_files[s_idx] = seg_file
                        seg_durs[s_idx] = dur_ms
                        completed_segs += 1
                        job.current_segment = completed_segs
                        if completed_segs % 3 == 0 or completed_segs == len(segments):
                            await self._emit_progress(job)

                    await asyncio.gather(*[_process_one(i, s) for i, s in enumerate(segments)])

                    ordered_files = [p for p in seg_files if p is not None]
                    timeline_segments: list[dict[str, Any]] = []
                    cursor_ms = 0
                    for s_idx, seg in enumerate(segments):
                        dur_ms = seg_durs[s_idx]
                        timeline_segments.append(
                            {
                                "id": seg["id"],
                                "char_start": seg["char_start"],
                                "char_len": seg["char_len"],
                                "start_ms": cursor_ms,
                                "end_ms": cursor_ms + dur_ms,
                                "text": seg["text"][:40],
                            }
                        )
                        cursor_ms += dur_ms

                    await asyncio.to_thread(concat_mp3_files, ordered_files, audio_path)
                    total_dur_ms = await asyncio.to_thread(probe_audio_duration_ms, audio_path)
                    manifest = {
                        "version": 1,
                        "chapter_id": ch_id,
                        "chapter_title": info.title,
                        "content_sha256": content_sha,
                        "voice": job.voice,
                        "speed": job.speed,
                        "duration_ms": max(cursor_ms, total_dur_ms),
                        "created_at": time.time(),
                        "segments": timeline_segments,
                    }
                    manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")
                    shutil.rmtree(tmp_dir, ignore_errors=True)

                    job.completed_chapters = ch_idx + 1
                    job.message = f"已完成 {job.completed_chapters}/{len(job.chapter_ids)} 章：{info.title}"
                    await self._emit_progress(job)

            job.status = "completed"
            if job.auto_shutdown_colab:
                job.message = f"全部 {job.completed_chapters} 章离线配音完成，正在自动关闭 Colab 释放 GPU..."
                await self._emit_progress(job)
                await self.colab.shutdown_colab()
                job.message = f"全部 {job.completed_chapters} 章离线配音完成，已自动关闭 Colab！"
            else:
                job.message = f"全部 {job.completed_chapters} 章离线配音完成！"
            await self._emit_progress(job)
        except asyncio.CancelledError:
            job.status = "cancelled"
            job.message = "离线配音任务已取消（已完成章节已保留）"
            await self._emit_progress(job)
            raise
        except Exception as exc:
            job.status = "failed"
            job.error = str(exc)
            job.message = f"离线配音中止：{exc}"
            await self._emit_progress(job)

    # MARK: - 手动上传单章音频或整本离线配音 ZIP 包

    def _build_proportional_manifest(self, chapter_id: str, title: str, content: str, total_ms: int, voice: str) -> dict[str, Any]:
        """对无 manifest 的外部裸音频，按各段字数比例生成时间轴，依然支持高亮跟随与点击跳播。"""
        segments = build_tts_segments(content)
        total_chars = sum(max(1, len(s["text"])) for s in segments) or 1
        cursor = 0
        out_segs: list[dict[str, Any]] = []
        for idx, s in enumerate(segments):
            if idx == len(segments) - 1:
                end_ms = total_ms
            else:
                dur = int(round(total_ms * (max(1, len(s["text"])) / total_chars)))
                end_ms = min(total_ms, cursor + max(100, dur))
            out_segs.append(
                {
                    "id": s["id"],
                    "char_start": s["char_start"],
                    "char_len": s["char_len"],
                    "start_ms": cursor,
                    "end_ms": end_ms,
                    "text": s["text"][:40],
                }
            )
            cursor = end_ms
        return {
            "version": 1,
            "chapter_id": chapter_id,
            "chapter_title": title,
            "content_sha256": hashlib.sha256(content.encode("utf-8")).hexdigest(),
            "voice": voice or "imported",
            "speed": 1.0,
            "duration_ms": total_ms,
            "created_at": time.time(),
            "segments": out_segs,
        }

    def _match_chapter_by_name(self, chapters: list[Any], name_hint: str) -> Any | None:
        stem = Path(name_hint).stem.strip()
        for ch in chapters:
            if ch.id == name_hint or ch.title == stem or Path(ch.id).stem == stem:
                return ch
        for ch in chapters:
            if stem and (stem in ch.title or ch.title in stem):
                return ch
        return None

    def import_audiobook_upload(
        self,
        project_id: str,
        filename: str,
        data: bytes,
        chapter_id: str | None = None,
        voice: str = "imported",
    ) -> dict[str, Any]:
        """支持一次性上传单章音频（.mp3/.m4a/.wav）或整本/单章离线配音包（.zip）。"""
        if not data:
            raise NovelStoreError("上传的音频文件为空")
        chapters = self.store.list_chapters(project_id)
        if not chapters:
            raise NovelStoreError("目标小说没有章节，无法匹配离线配音")

        suffix = Path(filename or "").suffix.lower()
        imported_ids: list[str] = []

        if suffix in (".mp3", ".m4a", ".wav"):
            target = None
            if chapter_id:
                target = next((c for c in chapters if c.id == chapter_id), None)
            if target is None:
                target = self._match_chapter_by_name(chapters, filename)
            if target is None:
                raise NovelStoreError("未能匹配对应章节，请在当前阅读章节内上传或用章节名命名音频文件")

            info, content = self.store.read_chapter(project_id, target.id)
            out_dir = self.chapter_audio_dir(project_id, target.id)
            out_dir.mkdir(parents=True, exist_ok=True)
            audio_path = out_dir / "audio.mp3"
            audio_path.write_bytes(data)
            dur_ms = probe_audio_duration_ms(audio_path)
            manifest = self._build_proportional_manifest(target.id, info.title, content, dur_ms, voice)
            (out_dir / "manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")
            imported_ids.append(target.id)
            return {"imported_count": len(imported_ids), "chapter_ids": imported_ids}

        if suffix == ".zip":
            try:
                zf = zipfile.ZipFile(io.BytesIO(data), "r")
            except zipfile.BadZipFile as exc:
                raise NovelStoreError("配音包 ZIP 文件损坏") from exc

            with zf:
                entries: dict[str, bytes] = {}
                for zi in zf.infolist():
                    if zi.is_dir():
                        continue
                    raw_name = zi.filename
                    if not (zi.flag_bits & 0x800):
                        try:
                            raw_name = raw_name.encode("cp437").decode("gbk")
                        except (UnicodeEncodeError, UnicodeDecodeError):
                            pass
                    entries[raw_name] = zf.read(zi)

                # 模式 A：标准包（每个章节目录含 manifest.json + audio.mp3）
                handled_audio_paths: set[str] = set()
                for name, raw in entries.items():
                    if Path(name).name.lower() == "manifest.json":
                        try:
                            m = json.loads(raw.decode("utf-8"))
                        except Exception:
                            continue
                        parent_dir = str(Path(name).parent)
                        audio_key = f"{parent_dir}/audio.mp3" if parent_dir not in ("", ".") else "audio.mp3"
                        if audio_key not in entries:
                            continue
                        cid = str(m.get("chapter_id") or "")
                        matched = next((c for c in chapters if c.id == cid), None) or self._match_chapter_by_name(
                            chapters, str(m.get("chapter_title") or cid)
                        )
                        if not matched:
                            continue
                        m["chapter_id"] = matched.id
                        m["chapter_title"] = matched.title
                        out_dir = self.chapter_audio_dir(project_id, matched.id)
                        out_dir.mkdir(parents=True, exist_ok=True)
                        (out_dir / "audio.mp3").write_bytes(entries[audio_key])
                        (out_dir / "manifest.json").write_text(json.dumps(m, ensure_ascii=False, indent=2), encoding="utf-8")
                        handled_audio_paths.add(audio_key)
                        imported_ids.append(matched.id)

                # 模式 B：裸音频批量打包 ZIP（按文件名自动匹配对应章节）
                for name, raw in entries.items():
                    if name in handled_audio_paths:
                        continue
                    if Path(name).suffix.lower() not in (".mp3", ".m4a", ".wav"):
                        continue
                    matched = self._match_chapter_by_name(chapters, Path(name).name)
                    if not matched:
                        continue
                    info, content = self.store.read_chapter(project_id, matched.id)
                    out_dir = self.chapter_audio_dir(project_id, matched.id)
                    out_dir.mkdir(parents=True, exist_ok=True)
                    ap = out_dir / "audio.mp3"
                    ap.write_bytes(raw)
                    dur_ms = probe_audio_duration_ms(ap)
                    manifest = self._build_proportional_manifest(matched.id, info.title, content, dur_ms, voice)
                    (out_dir / "manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")
                    imported_ids.append(matched.id)

            if not imported_ids:
                raise NovelStoreError("ZIP 中未找到可匹配当前小说章节的离线配音文件")
            return {"imported_count": len(imported_ids), "chapter_ids": imported_ids}

        raise NovelStoreError("仅支持上传 .mp3 / .m4a / .wav 单章音频或 .zip 离线配音包")
