"""离线有声书工坊：批量调 Drama 3 合成章节 MP3 + 精确毫秒时间轴清单、断点续传与离线配音包导入。"""
from __future__ import annotations

import asyncio, hashlib, io, json, shutil, subprocess, time, unicodedata, zipfile
from contextlib import suppress
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any, Awaitable, Callable

import httpx

from colab_controller import ColabController
from novel_store import NovelStore, NovelStoreError

AUDIOBOOK_DIR_NAME = "audiobook"
_BREAKERS = frozenset("。！？；.!?")
_SILENT_MP3_FRAME = b"\xff\xfb\x90\x64" + (b"\x00" * 413)


def has_speakable_content(text: str) -> bool:
    """判断段落是否包含可发声文字（字母/汉字/数字）；纯省略号或标点返回 False。"""
    return any((cat := unicodedata.category(ch)) and cat[0] in ("L", "N") for ch in (text or ""))


def write_silence_mp3(output_path: Path, duration_sec: float = 0.5) -> None:
    """生成指定时长纯静音 MP3，用于跳过纯标点段落时保留自然停顿。"""
    dur = max(0.2, min(1.5, float(duration_sec)))
    output_path.parent.mkdir(parents=True, exist_ok=True)
    if ffmpeg := shutil.which("ffmpeg"):
        with suppress(Exception):
            subprocess.run([ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "anullsrc=r=24000:cl=mono", "-t", f"{dur:.2f}", "-c:a", "libmp3lame", "-b:a", "128k", str(output_path)], check=True, timeout=15)
            if output_path.is_file() and output_path.stat().st_size > 128:
                return
    output_path.write_bytes(_SILENT_MP3_FRAME * max(8, int(round(dur / 0.02612))))


def _utf16_len(s: str) -> int:
    return len(s.encode("utf-16-le")) // 2


def build_tts_segments(raw_content: str, max_chunk_length: int = 220) -> list[dict[str, Any]]:
    """与 iOS SpeechTTSManager.buildSegments 对齐的切段算法，输出精确 UTF-16 char_start/char_len。"""
    segments, seg_id, cursor = [], 0, 0
    for raw_line in raw_content.replace("\r\n", "\n").splitlines(keepends=True):
        line_u16 = _utf16_len(raw_line)
        if not (trimmed := raw_line.strip()):
            cursor += line_u16
            continue
        lead = raw_line.find(trimmed)
        base_loc = cursor + (_utf16_len(raw_line[:lead]) if lead > 0 else 0)
        pos, n = 0, len(trimmed)
        while pos < n:
            end = min(n, pos + max_chunk_length)
            if n - pos > max_chunk_length:
                for idx in range(end - 1, pos + max_chunk_length // 2, -1):
                    if trimmed[idx] in _BREAKERS:
                        end = idx + 1
                        break
            raw_sub = trimmed[pos:end]
            if sub := raw_sub.strip():
                segments.append({"id": seg_id, "text": sub, "char_start": base_loc + _utf16_len(trimmed[:pos]), "char_len": _utf16_len(raw_sub)})
                seg_id += 1
            pos = end
        cursor += line_u16
    return segments


def chapter_key_hash(chapter_id: str) -> str:
    return hashlib.sha1(chapter_id.encode("utf-8")).hexdigest()[:16]


def probe_audio_duration_ms(path: Path) -> int:
    if ffprobe := shutil.which("ffprobe"):
        with suppress(Exception):
            out = subprocess.check_output([ffprobe, "-v", "error", "-show_entries", "format=duration", "-of", "default=noprint_wrappers=1:nokey=1", str(path)], text=True, timeout=15).strip()
            if (sec := float(out)) > 0:
                return max(100, int(round(sec * 1000)))
    return max(300, int(((path.stat().st_size if path.is_file() else 0) / 16000.0) * 1000))


def concat_mp3_files(segment_paths: list[Path], output_path: Path) -> None:
    output_path.parent.mkdir(parents=True, exist_ok=True)
    if len(segment_paths) == 1:
        shutil.copy2(segment_paths[0], output_path)
        return
    if ffmpeg := shutil.which("ffmpeg"):
        list_file = output_path.parent / "_concat_list.txt"
        list_file.write_text("\n".join(f"file '{str(p.resolve()).replace(chr(39), chr(39) + chr(92) + chr(39) + chr(39))}'" for p in segment_paths) + "\n", encoding="utf-8")
        try:
            for args, tout in (
                ([ffmpeg, "-y", "-f", "concat", "-safe", "0", "-i", str(list_file), "-c", "copy", str(output_path)], 120),
                ([ffmpeg, "-y", "-f", "concat", "-safe", "0", "-i", str(list_file), "-c:a", "libmp3lame", "-b:a", "128k", str(output_path)], 240),
            ):
                with suppress(Exception):
                    subprocess.run(args, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=tout)
                    return
        finally:
            list_file.unlink(missing_ok=True)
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
    status: str = "queued"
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
        d = asdict(self)
        d["total_chapters"] = len(d.pop("chapter_ids"))
        return d


ProgressBroadcastFn = Callable[[dict[str, Any]], Awaitable[None]]


class AudiobookManager:
    """管理小说离线配音的存储、4 路并发批量 Colab 合成队列与配音包导入。"""

    def __init__(self, store: NovelStore, colab: ColabController, broadcast: ProgressBroadcastFn | None = None) -> None:
        self.store, self.colab, self.broadcast = store, colab, broadcast
        self._jobs: dict[str, AudiobookJobState] = {}
        self._tasks: dict[str, asyncio.Task[Any]] = {}

    def _audiobook_root(self, project_id: str) -> Path:
        root = self.store.ensure_meta_dir(project_id) / AUDIOBOOK_DIR_NAME
        root.mkdir(parents=True, exist_ok=True)
        return root

    def chapter_audio_dir(self, project_id: str, chapter_id: str) -> Path:
        return self._audiobook_root(project_id) / chapter_key_hash(chapter_id)

    def get_chapter_manifest(self, project_id: str, chapter_id: str) -> dict[str, Any] | None:
        d = self.chapter_audio_dir(project_id, chapter_id)
        if not (d / "manifest.json").is_file() or not (d / "audio.mp3").is_file():
            return None
        with suppress(Exception):
            if isinstance(data := json.loads((d / "manifest.json").read_text(encoding="utf-8")), dict):
                return data
        return None

    def get_chapter_audio_path(self, project_id: str, chapter_id: str) -> Path | None:
        ap = self.chapter_audio_dir(project_id, chapter_id) / "audio.mp3"
        return ap if ap.is_file() else None

    def list_ready_chapters(self, project_id: str) -> list[dict[str, Any]]:
        ready: list[dict[str, Any]] = []
        for entry in self._audiobook_root(project_id).iterdir():
            if not entry.is_dir() or not (entry / "manifest.json").is_file() or not (entry / "audio.mp3").is_file():
                continue
            with suppress(Exception):
                data = json.loads((entry / "manifest.json").read_text(encoding="utf-8"))
                ready.append({"chapter_id": data.get("chapter_id", ""), "chapter_title": data.get("chapter_title", ""), "voice": data.get("voice", ""), "duration_ms": int(data.get("duration_ms") or 0), "size_bytes": (entry / "audio.mp3").stat().st_size, "segment_count": len(data.get("segments") or []), "created_at": float(data.get("created_at") or 0.0)})
        return ready

    def delete_chapter_audio(self, project_id: str, chapter_id: str) -> bool:
        d = self.chapter_audio_dir(project_id, chapter_id)
        if d.is_dir():
            shutil.rmtree(d, ignore_errors=True)
            return True
        return False

    def get_project_status(self, project_id: str) -> dict[str, Any]:
        ready, job = self.list_ready_chapters(project_id), self._jobs.get(project_id)
        return {"project_id": project_id, "ready_chapters": ready, "ready_chapter_ids": [x["chapter_id"] for x in ready if x.get("chapter_id")], "job": job.to_dict() if job else None}

    async def start_batch_generation(
        self, project_id: str, chapter_ids: list[str] | None = None, voice: str | None = None,
        speed: float = 1.0, overwrite: bool = False, auto_start_colab: bool = True, auto_shutdown_colab: bool = True,
    ) -> dict[str, Any]:
        if (existing := self._tasks.get(project_id)) and not existing.done():
            raise NovelStoreError("当前书籍已有正在运行的离线配音任务，请先等待完成或取消")
        if not (all_ch := await asyncio.to_thread(self.store.list_chapters, project_id)):
            raise NovelStoreError("当前小说没有任何章节")
        valid = {c.id for c in all_ch}
        if not (targets := [cid for cid in chapter_ids if cid in valid] if chapter_ids else [c.id for c in all_ch]):
            raise NovelStoreError("未找到可配音的目标章节")

        use_voice = (voice or self.colab.default_voice or "mucheng").strip()
        job = AudiobookJobState(job_id=f"ab_{int(time.time())}", project_id=project_id, voice=use_voice, speed=max(0.5, min(2.0, float(speed))), chapter_ids=targets, auto_shutdown_colab=auto_shutdown_colab, message=f"已创建离线配音任务（共 {len(targets)} 章 · 音色 {use_voice}）")
        self._jobs[project_id] = job
        self._tasks[project_id] = asyncio.create_task(self._run_batch_job(job, overwrite, auto_start_colab))
        await self._emit_progress(job)
        return job.to_dict()

    async def cancel_job(self, project_id: str) -> dict[str, Any]:
        if (task := self._tasks.get(project_id)) and not task.done():
            task.cancel()
        if (job := self._jobs.get(project_id)) and job.status in ("queued", "starting_colab", "running"):
            job.status, job.message = "cancelled", "已取消离线配音任务（已完成章节已自动保留）"
            await self._emit_progress(job)
        return job.to_dict() if job else {"status": "idle"}

    async def _emit_progress(self, job: AudiobookJobState) -> None:
        job.updated_at = time.time()
        if self.broadcast:
            with suppress(Exception):
                await self.broadcast({"type": "audiobook.progress", **job.to_dict()})

    async def _synthesize_segment_mp3(self, client: httpx.AsyncClient, text: str, voice: str, speed: float) -> bytes:
        if not (base := self.colab.tts_base_url):
            raise RuntimeError("未配置 Drama 3 TTS 服务地址")
        hdrs = {"Content-Type": "application/json", "model": "drama-3", **({"Authorization": f"Bearer {self.colab.tts_api_key}"} if self.colab.tts_api_key else {})}
        payload = {"text": text, "format": "mp3", "prosody": {"speed": speed, "volume": 0.0, "normalize_loudness": True}, "streaming": False, **({"reference_id": voice} if voice else {})}
        last_err: Exception | None = None
        for att in range(3):
            try:
                resp = await client.post(f"{base}/v1/tts", json=payload, headers=hdrs, timeout=180.0)
                if resp.status_code == 200 and len(resp.content) > 128:
                    return resp.content
                raise RuntimeError(f"TTS HTTP {resp.status_code}: {resp.text[:160]}")
            except Exception as exc:
                last_err = exc
                if att < 2:
                    await asyncio.sleep(2.0 * (att + 1))
        raise RuntimeError(f"段落合成失败（{type(last_err).__name__}: {last_err}）")

    async def _run_batch_job(self, job: AudiobookJobState, overwrite: bool, auto_start_colab: bool) -> None:
        try:
            health = await self.colab.probe_tts_health(timeout=4.0)
            if health is None and auto_start_colab:
                job.status, job.message = "starting_colab", "Colab 离线，正在通过家宽沙盒自动开机..."
                await self._emit_progress(job)
                await self.colab.start_colab(wait_ready=True)
                health = await self.colab.probe_tts_health(timeout=4.0)
            if health is None:
                raise RuntimeError(self.colab.power.message or "Colab 未上线，请先开机后再执行批量配音")

            job.status, job.message = "running", "Colab 已就绪，开始批量合成离线配音..."
            await self._emit_progress(job)
            client = self.colab.get_http_client()

            for ch_idx, ch_id in enumerate(job.chapter_ids):
                info, content = await asyncio.to_thread(self.store.read_chapter, job.project_id, ch_id)
                job.current_chapter_id, job.current_chapter_title = ch_id, info.title
                csha = hashlib.sha256(content.encode("utf-8")).hexdigest()
                out_dir = self.chapter_audio_dir(job.project_id, ch_id)
                mpath, apath = out_dir / "manifest.json", out_dir / "audio.mp3"

                if not overwrite and mpath.is_file() and apath.is_file():
                    with suppress(Exception):
                        old = json.loads(mpath.read_text(encoding="utf-8"))
                        if old.get("content_sha256") == csha and old.get("voice") == job.voice:
                            job.completed_chapters = ch_idx + 1
                            job.message = f"跳过已有配音：{info.title} ({job.completed_chapters}/{len(job.chapter_ids)})"
                            await self._emit_progress(job)
                            continue

                if not (segments := build_tts_segments(content)):
                    job.completed_chapters = ch_idx + 1
                    continue

                (tmp_dir := out_dir / "segments_tmp").mkdir(parents=True, exist_ok=True)
                job.current_total_segments, job.current_segment = len(segments), 0
                job.message = f"正在配音 [{ch_idx + 1}/{len(job.chapter_ids)}] {info.title}"
                await self._emit_progress(job)

                sem, seg_files, seg_durs, done_segs = asyncio.Semaphore(4), [None] * len(segments), [0] * len(segments), 0

                async def _process(s_idx: int, seg: dict[str, Any]) -> None:
                    nonlocal done_segs
                    seg_text = seg["text"]
                    sfile = tmp_dir / f"{s_idx:04d}_{hashlib.sha1(f'{job.voice}|{job.speed}|{seg_text}'.encode()).hexdigest()[:12]}.mp3"
                    if not sfile.is_file() or sfile.stat().st_size < 128:
                        if not has_speakable_content(seg_text):
                            await asyncio.to_thread(write_silence_mp3, sfile, max(0.28, min(0.8, 0.5 / max(0.5, job.speed))))
                        else:
                            async with sem:
                                sfile.write_bytes(await self._synthesize_segment_mp3(client, seg_text, job.voice, job.speed))
                    seg_files[s_idx], seg_durs[s_idx] = sfile, await asyncio.to_thread(probe_audio_duration_ms, sfile)
                    done_segs += 1
                    job.current_segment = done_segs
                    if done_segs % 3 == 0 or done_segs == len(segments):
                        await self._emit_progress(job)

                await asyncio.gather(*[_process(i, s) for i, s in enumerate(segments)])
                timeline, cur_ms = [], 0
                for i, seg in enumerate(segments):
                    timeline.append({"id": seg["id"], "char_start": seg["char_start"], "char_len": seg["char_len"], "start_ms": cur_ms, "end_ms": cur_ms + seg_durs[i], "text": seg["text"][:40]})
                    cur_ms += seg_durs[i]

                await asyncio.to_thread(concat_mp3_files, [p for p in seg_files if p], apath)
                total_ms = await asyncio.to_thread(probe_audio_duration_ms, apath)
                mpath.write_text(json.dumps({"version": 1, "chapter_id": ch_id, "chapter_title": info.title, "content_sha256": csha, "voice": job.voice, "speed": job.speed, "duration_ms": max(cur_ms, total_ms), "created_at": time.time(), "segments": timeline}, ensure_ascii=False, indent=2), encoding="utf-8")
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
            job.status, job.message = "cancelled", "离线配音任务已取消（已完成章节已保留）"
            await self._emit_progress(job)
            raise
        except Exception as exc:
            job.status, job.error, job.message = "failed", str(exc), f"离线配音中止：{exc}"
            await self._emit_progress(job)

    # MARK: - 手动导入单章音频或整本配音 ZIP

    def _build_proportional_manifest(self, chapter_id: str, title: str, content: str, total_ms: int, voice: str) -> dict[str, Any]:
        segs = build_tts_segments(content)
        total_chars, cur, out = (sum(max(1, len(s["text"])) for s in segs) or 1), 0, []
        for idx, s in enumerate(segs):
            end_ms = total_ms if idx == len(segs) - 1 else min(total_ms, cur + max(100, int(round(total_ms * (max(1, len(s["text"])) / total_chars)))))
            out.append({"id": s["id"], "char_start": s["char_start"], "char_len": s["char_len"], "start_ms": cur, "end_ms": end_ms, "text": s["text"][:40]})
            cur = end_ms
        return {"version": 1, "chapter_id": chapter_id, "chapter_title": title, "content_sha256": hashlib.sha256(content.encode()).hexdigest(), "voice": voice or "imported", "speed": 1.0, "duration_ms": total_ms, "created_at": time.time(), "segments": out}

    def _match_chapter(self, chapters: list[Any], name_hint: str) -> Any | None:
        stem = Path(name_hint).stem.strip()
        return next((c for c in chapters if c.id == name_hint or c.title == stem or Path(c.id).stem == stem), None) or next((c for c in chapters if stem and (stem in c.title or c.title in stem)), None)

    def _save_raw_chapter_audio(self, project_id: str, chapter_id: str, raw: bytes, voice: str, manifest: dict[str, Any] | None = None) -> None:
        out_dir = self.chapter_audio_dir(project_id, chapter_id)
        out_dir.mkdir(parents=True, exist_ok=True)
        (ap := out_dir / "audio.mp3").write_bytes(raw)
        if manifest is None:
            info, content = self.store.read_chapter(project_id, chapter_id)
            manifest = self._build_proportional_manifest(chapter_id, info.title, content, probe_audio_duration_ms(ap), voice)
        (out_dir / "manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")

    def import_audiobook_upload(self, project_id: str, filename: str, data: bytes, chapter_id: str | None = None, voice: str = "imported") -> dict[str, Any]:
        if not data:
            raise NovelStoreError("上传的音频文件为空")
        if not (chapters := self.store.list_chapters(project_id)):
            raise NovelStoreError("目标小说没有章节，无法匹配离线配音")
        suffix = Path(filename or "").suffix.lower()

        if suffix in (".mp3", ".m4a", ".wav"):
            target = (next((c for c in chapters if c.id == chapter_id), None) if chapter_id else None) or self._match_chapter(chapters, filename)
            if not target:
                raise NovelStoreError("未能匹配对应章节，请在当前阅读章节内上传或用章节名命名音频文件")
            self._save_raw_chapter_audio(project_id, target.id, data, voice)
            return {"imported_count": 1, "chapter_ids": [target.id]}

        if suffix == ".zip":
            try:
                zf = zipfile.ZipFile(io.BytesIO(data), "r")
            except zipfile.BadZipFile as exc:
                raise NovelStoreError("配音包 ZIP 文件损坏") from exc
            imported, handled = [], set()
            with zf:
                entries: dict[str, bytes] = {}
                for zi in zf.infolist():
                    if zi.is_dir():
                        continue
                    rname = zi.filename
                    if not (zi.flag_bits & 0x800):
                        with suppress(UnicodeEncodeError, UnicodeDecodeError):
                            rname = rname.encode("cp437").decode("gbk")
                    entries[rname] = zf.read(zi)

                for name, raw in entries.items():
                    if Path(name).name.lower() != "manifest.json":
                        continue
                    with suppress(Exception):
                        m, pdir = json.loads(raw.decode("utf-8")), str(Path(name).parent)
                        akey = f"{pdir}/audio.mp3" if pdir not in ("", ".") else "audio.mp3"
                        if akey in entries and (matched := next((c for c in chapters if c.id == str(m.get("chapter_id") or "")), None) or self._match_chapter(chapters, str(m.get("chapter_title") or m.get("chapter_id") or ""))):
                            m["chapter_id"], m["chapter_title"] = matched.id, matched.title
                            self._save_raw_chapter_audio(project_id, matched.id, entries[akey], voice, manifest=m)
                            handled.add(akey)
                            imported.append(matched.id)

                for name, raw in entries.items():
                    if name not in handled and Path(name).suffix.lower() in (".mp3", ".m4a", ".wav") and (matched := self._match_chapter(chapters, Path(name).name)):
                        self._save_raw_chapter_audio(project_id, matched.id, raw, voice)
                        imported.append(matched.id)

            if not imported:
                raise NovelStoreError("ZIP 中未找到可匹配当前小说章节的离线配音文件")
            return {"imported_count": len(imported), "chapter_ids": imported}

        raise NovelStoreError("仅支持上传 .mp3 / .m4a / .wav 单章音频或 .zip 离线配音包")
