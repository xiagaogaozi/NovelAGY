"""本地 TXT 小说文件夹存储层：书架扫描、章节读写、局部安全替换与附件保存。"""

from __future__ import annotations

import re
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable


CHAPTER_DIR_CANDIDATES = ("正文", "chapters", "Chapters")
LORE_DIR_NAME = "参考书籍与设定"
STYLE_DIR_NAME = "参考文风"
META_DIR_NAME = ".novelagy"
ATTACHMENTS_DIR_NAME = "attachments"

_NUM_PREFIX_RE = re.compile(r"(\d+)")
_CN_DIGITS = {
    "零": 0,
    "〇": 0,
    "一": 1,
    "二": 2,
    "两": 2,
    "三": 3,
    "四": 4,
    "五": 5,
    "六": 6,
    "七": 7,
    "八": 8,
    "九": 9,
}
_CN_CHAPTER_RE = re.compile(r"第([零〇一二两三四五六七八九十百千万\d]+)[章节回卷]")


def _cn_to_int(s: str) -> int | None:
    if s.isdigit():
        return int(s)
    units = {"十": 10, "百": 100, "千": 1000, "万": 10000}
    total = 0
    current = 0
    for ch in s:
        if ch in _CN_DIGITS:
            current = _CN_DIGITS[ch]
        elif ch in units:
            unit = units[ch]
            if current == 0 and unit == 10:
                current = 1
            if unit == 10000:
                total = (total + current) * unit
                current = 0
            else:
                total += current * unit
                current = 0
        else:
            return None
    return total + current


def natural_chapter_sort_key(path: Path) -> tuple[int, int, str]:
    """按章回序号优先的自然排序键，兼容 `001_xxx.txt` 与 `第十二章 xxx.txt`。"""
    stem = path.stem
    cn_match = _CN_CHAPTER_RE.search(stem)
    if cn_match:
        num = _cn_to_int(cn_match.group(1))
        if num is not None:
            return (0, num, stem)
    num_match = _NUM_PREFIX_RE.search(stem)
    if num_match:
        return (1, int(num_match.group(1)), stem)
    return (2, 0, stem)


def read_text_auto_encoding(path: Path) -> str:
    """自动兼容 UTF-8 / UTF-8-BOM / GB18030 读取本地 TXT。"""
    raw = path.read_bytes()
    for encoding in ("utf-8-sig", "utf-8", "gb18030"):
        try:
            return raw.decode(encoding)
        except UnicodeDecodeError:
            continue
    return raw.decode("utf-8", errors="replace")


@dataclass
class ProjectInfo:
    id: str
    name: str
    path: Path
    chapter_count: int
    has_lore_dir: bool
    has_style_dir: bool
    updated_at: float


@dataclass
class ChapterInfo:
    id: str
    title: str
    rel_path: str
    char_count: int
    updated_at: float


class NovelStoreError(Exception):
    """小说存储业务异常。"""


class NovelStore:
    """管理本地小说根目录下的所有小说项目与 TXT 章节。"""

    def __init__(self, root: Path, ignored_dirs: Iterable[str] | None = None) -> None:
        self.root = root.resolve()
        self.ignored_dirs = set(ignored_dirs or ())

    def _safe_project_dir(self, project_id: str) -> Path:
        if not project_id or "/" in project_id or "\\" in project_id or project_id in (".", ".."):
            raise NovelStoreError(f"非法的项目名称: {project_id}")
        target = (self.root / project_id).resolve()
        if target.parent != self.root or not target.is_dir():
            raise NovelStoreError(f"小说项目不存在: {project_id}")
        return target

    def _find_chapter_files(self, project_dir: Path) -> list[Path]:
        for sub_name in CHAPTER_DIR_CANDIDATES:
            sub = project_dir / sub_name
            if sub.is_dir():
                files = [p for p in sub.rglob("*.txt") if p.is_file()]
                if files:
                    return sorted(files, key=natural_chapter_sort_key)
        # 兜底：扫描项目根目录下的 .txt
        root_files = [p for p in project_dir.glob("*.txt") if p.is_file()]
        return sorted(root_files, key=natural_chapter_sort_key)

    def _has_any_dir(self, project_dir: Path, names: tuple[str, ...]) -> bool:
        return any((project_dir / n).is_dir() for n in names)

    def list_projects(self) -> list[ProjectInfo]:
        """列出所有有效小说项目文件夹。"""
        if not self.root.exists():
            return []
        items: list[ProjectInfo] = []
        for entry in sorted(self.root.iterdir(), key=lambda p: p.name.lower()):
            if not entry.is_dir():
                continue
            if entry.name.startswith(".") or entry.name in self.ignored_dirs:
                continue
            chapters = self._find_chapter_files(entry)
            has_novel_markers = (
                len(chapters) > 0
                or self._has_any_dir(entry, CHAPTER_DIR_CANDIDATES)
                or (entry / META_DIR_NAME).is_dir()
            )
            if not has_novel_markers:
                continue
            latest_mtime = entry.stat().st_mtime
            for ch in chapters:
                latest_mtime = max(latest_mtime, ch.stat().st_mtime)
            items.append(
                ProjectInfo(
                    id=entry.name,
                    name=entry.name,
                    path=entry,
                    chapter_count=len(chapters),
                    has_lore_dir=self._has_any_dir(entry, (LORE_DIR_NAME, "设定", "角色")),
                    has_style_dir=self._has_any_dir(entry, (STYLE_DIR_NAME, "文风")),
                    updated_at=latest_mtime,
                )
            )
        items.sort(key=lambda x: x.updated_at, reverse=True)
        return items

    def create_project(self, name: str) -> ProjectInfo:
        """新建小说项目及标准三目录。"""
        clean = name.strip()
        if not clean or any(c in clean for c in r'\/:*?"<>|'):
            raise NovelStoreError("小说名称包含非法字符或为空")
        if clean in self.ignored_dirs or clean.startswith("."):
            raise NovelStoreError("小说名称与保留目录冲突")
        project_dir = self.root / clean
        if project_dir.exists():
            raise NovelStoreError(f"小说项目已存在: {clean}")
        (project_dir / "正文").mkdir(parents=True, exist_ok=True)
        (project_dir / LORE_DIR_NAME).mkdir(exist_ok=True)
        (project_dir / STYLE_DIR_NAME).mkdir(exist_ok=True)
        (project_dir / META_DIR_NAME / ATTACHMENTS_DIR_NAME).mkdir(parents=True, exist_ok=True)
        now = time.time()
        return ProjectInfo(
            id=clean,
            name=clean,
            path=project_dir,
            chapter_count=0,
            has_lore_dir=True,
            has_style_dir=True,
            updated_at=now,
        )

    def delete_project(self, project_id: str) -> None:
        """安全删除指定小说项目目录。"""
        import shutil

        project_dir = self._safe_project_dir(project_id)
        shutil.rmtree(project_dir)

    def get_project_dir(self, project_id: str) -> Path:
        return self._safe_project_dir(project_id)

    def ensure_meta_dir(self, project_id: str) -> Path:
        project_dir = self._safe_project_dir(project_id)
        meta = project_dir / META_DIR_NAME
        meta.mkdir(exist_ok=True)
        return meta

    def list_chapters(self, project_id: str) -> list[ChapterInfo]:
        project_dir = self._safe_project_dir(project_id)
        files = self._find_chapter_files(project_dir)
        result: list[ChapterInfo] = []
        for f in files:
            rel = f.relative_to(project_dir).as_posix()
            text = read_text_auto_encoding(f)
            result.append(
                ChapterInfo(
                    id=rel,
                    title=f.stem,
                    rel_path=rel,
                    char_count=len(text),
                    updated_at=f.stat().st_mtime,
                )
            )
        return result

    def _safe_chapter_file(self, project_id: str, chapter_id: str) -> Path:
        project_dir = self._safe_project_dir(project_id)
        target = (project_dir / chapter_id).resolve()
        try:
            target.relative_to(project_dir)
        except ValueError as exc:
            raise NovelStoreError("非法的章节路径") from exc
        if not target.is_file() or target.suffix.lower() != ".txt":
            raise NovelStoreError(f"章节不存在: {chapter_id}")
        return target

    def read_chapter(self, project_id: str, chapter_id: str) -> tuple[ChapterInfo, str]:
        path = self._safe_chapter_file(project_id, chapter_id)
        content = read_text_auto_encoding(path)
        info = ChapterInfo(
            id=chapter_id,
            title=path.stem,
            rel_path=chapter_id,
            char_count=len(content),
            updated_at=path.stat().st_mtime,
        )
        return info, content

    def write_chapter(self, project_id: str, chapter_id: str, content: str) -> ChapterInfo:
        path = self._safe_chapter_file(project_id, chapter_id)
        path.write_text(content, encoding="utf-8")
        return ChapterInfo(
            id=chapter_id,
            title=path.stem,
            rel_path=chapter_id,
            char_count=len(content),
            updated_at=path.stat().st_mtime,
        )

    def replace_excerpt(
        self,
        project_id: str,
        chapter_id: str,
        original_text: str,
        new_text: str,
        offset_hint: int | None = None,
    ) -> tuple[ChapterInfo, str]:
        """精确局部替换章节片段：优先使用 offset_hint 定位，否则要求唯一匹配。"""
        if not original_text:
            raise NovelStoreError("待替换原文不能为空")
        path = self._safe_chapter_file(project_id, chapter_id)
        content = read_text_auto_encoding(path)

        # 统一换行符以便精确匹配（iOS UITextView 使用 \n）
        normalized = content.replace("\r\n", "\n")
        orig_norm = original_text.replace("\r\n", "\n")
        new_norm = new_text.replace("\r\n", "\n")

        start_idx: int | None = None
        if offset_hint is not None and 0 <= offset_hint <= len(normalized):
            if normalized.startswith(orig_norm, offset_hint):
                start_idx = offset_hint
            else:
                # 容忍小范围偏移误差（如换行符差异）
                search_lo = max(0, offset_hint - 32)
                search_hi = min(len(normalized), offset_hint + len(orig_norm) + 32)
                local_pos = normalized.find(orig_norm, search_lo, search_hi)
                if local_pos != -1:
                    start_idx = local_pos

        if start_idx is None:
            first_pos = normalized.find(orig_norm)
            if first_pos == -1:
                raise NovelStoreError("未在章节中找到匹配的原文片段（文件可能已被修改）")
            second_pos = normalized.find(orig_norm, first_pos + 1)
            if second_pos != -1:
                raise NovelStoreError("章节中存在多处相同片段且偏移量不匹配，请刷新后重试")
            start_idx = first_pos

        updated = normalized[:start_idx] + new_norm + normalized[start_idx + len(orig_norm) :]
        path.write_text(updated, encoding="utf-8")
        info = ChapterInfo(
            id=chapter_id,
            title=path.stem,
            rel_path=chapter_id,
            char_count=len(updated),
            updated_at=path.stat().st_mtime,
        )
        return info, updated

    def search_project(self, project_id: str, query: str, max_results: int = 300) -> list[dict[str, object]]:
        """在整本小说所有章节中搜索关键词，返回命中章节、归一化字符偏移与上下文片段。"""
        q = query.strip()
        if not q:
            return []
        project_dir = self._safe_project_dir(project_id)
        files = self._find_chapter_files(project_dir)
        hits: list[dict[str, object]] = []
        for f in files:
            rel = f.relative_to(project_dir).as_posix()
            text = read_text_auto_encoding(f).replace("\r\n", "\n")
            start = 0
            while True:
                idx = text.find(q, start)
                if idx == -1:
                    break
                ctx_lo = max(0, idx - 24)
                ctx_hi = min(len(text), idx + len(q) + 36)
                snippet = text[ctx_lo:ctx_hi].replace("\n", " ")
                hits.append(
                    {
                        "chapter_id": rel,
                        "chapter_title": f.stem,
                        "offset": idx,
                        "length": len(q),
                        "snippet": snippet,
                    }
                )
                if len(hits) >= max_results:
                    return hits
                start = idx + max(1, len(q))
        return hits

    def replace_all_in_project(self, project_id: str, find_text: str, replace_text: str) -> dict[str, object]:
        """在整本小说所有章节中执行全局替换，返回替换次数与受影响章节列表。"""
        if not find_text:
            raise NovelStoreError("查找内容不能为空")
        project_dir = self._safe_project_dir(project_id)
        files = self._find_chapter_files(project_dir)
        total_replacements = 0
        modified_chapters: list[str] = []
        find_norm = find_text.replace("\r\n", "\n")
        repl_norm = replace_text.replace("\r\n", "\n")
        for f in files:
            content = read_text_auto_encoding(f).replace("\r\n", "\n")
            count = content.count(find_norm)
            if count > 0:
                updated = content.replace(find_norm, repl_norm)
                f.write_text(updated, encoding="utf-8")
                total_replacements += count
                modified_chapters.append(f.relative_to(project_dir).as_posix())
        return {
            "replaced_count": total_replacements,
            "modified_chapters": modified_chapters,
        }

    def save_attachment(self, project_id: str, filename: str, data: bytes) -> tuple[Path, list[Path]]:
        import zipfile

        meta_dir = self.ensure_meta_dir(project_id)
        attach_dir = meta_dir / ATTACHMENTS_DIR_NAME
        attach_dir.mkdir(exist_ok=True)
        safe_name = Path(filename).name
        if not safe_name:
            safe_name = f"upload_{int(time.time())}.bin"
        stem = Path(safe_name).stem
        suffix = Path(safe_name).suffix
        ts = int(time.time())
        candidate = attach_dir / f"{ts}_{stem}{suffix}"
        candidate.write_bytes(data)

        extracted_files: list[Path] = []
        if suffix.lower() == ".zip":
            extract_root = (attach_dir / f"{ts}_{stem}_extracted").resolve()
            extract_root.mkdir(parents=True, exist_ok=True)
            try:
                with zipfile.ZipFile(candidate, "r") as zf:
                    for info in zf.infolist():
                        if info.is_dir():
                            continue
                        # 防止 Zip Slip 路径穿越，并兼容中文文件名编码
                        raw_name = info.filename
                        if not (info.flag_bits & 0x800):
                            try:
                                raw_name = raw_name.encode("cp437").decode("gbk")
                            except (UnicodeEncodeError, UnicodeDecodeError):
                                pass
                        target = (extract_root / raw_name).resolve()
                        try:
                            target.relative_to(extract_root)
                        except ValueError:
                            continue
                        target.parent.mkdir(parents=True, exist_ok=True)
                        with zf.open(info) as src, open(target, "wb") as dst:
                            dst.write(src.read())
                        extracted_files.append(target)
            except zipfile.BadZipFile:
                pass
        return candidate, extracted_files
