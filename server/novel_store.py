"""本地 TXT 小说文件夹存储层：书架扫描、章节读写、局部安全替换与附件保存。"""

from __future__ import annotations

import re
import time
from dataclasses import dataclass
from html.parser import HTMLParser
import io
import posixpath
from pathlib import Path
from typing import Iterable
from urllib.parse import unquote
import xml.etree.ElementTree as ET
import zipfile


CHAPTER_DIR_CANDIDATES = ("正文", "chapters", "Chapters")
LORE_DIR_NAME = "参考书籍与设定"
STYLE_DIR_NAME = "参考文风"
META_DIR_NAME = ".novelagy"
ATTACHMENTS_DIR_NAME = "attachments"

_NUM_PREFIX_RE = re.compile(r"(\d+)")
_IMPORTED_ORDER_PREFIX_RE = re.compile(r"^(\d{4})_(.+)$")
_TXT_CHAPTER_HEADING_RE = re.compile(
    r"^\s*(?:"
    r"第[零〇一二两三四五六七八九十百千万\d]+[章节回卷集部篇](?:[\s：:·\-—]+[^\n]{0,45})?"
    r"|(?:序章|序言|楔子|引子|前言|后记|尾声|终章|番外)(?:[\s：:·\-—]*[^\n]{0,35})?"
    r"|(?:Chapter|CHAPTER)\s+\d+(?:[\s:：\-—]+[^\n]{0,50})?"
    r")\s*$"
)
_ILLEGAL_FILENAME_RE = re.compile(r'[\\/:*?"<>|\x00-\x1f]+')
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
    """按章回序号优先的自然排序键，兼容导入的四位序号前缀、`001_xxx.txt` 与 `第十二章 xxx.txt`。"""
    stem = path.stem
    imp_match = _IMPORTED_ORDER_PREFIX_RE.match(stem)
    if imp_match:
        return (-1, int(imp_match.group(1)), stem)
    cn_match = _CN_CHAPTER_RE.search(stem)
    if cn_match:
        num = _cn_to_int(cn_match.group(1))
        if num is not None:
            return (0, num, stem)
    num_match = _NUM_PREFIX_RE.search(stem)
    if num_match:
        return (1, int(num_match.group(1)), stem)
    return (2, 0, stem)


def display_chapter_title(path: Path) -> str:
    """展示章节标题：若是导入生成的 `0001_章节名` 则隐藏前导序号。"""
    stem = path.stem
    m = _IMPORTED_ORDER_PREFIX_RE.match(stem)
    return m.group(2).strip() if m else stem


def decode_text_bytes(raw: bytes) -> str:
    """自动兼容 UTF-8-BOM / UTF-8 / GB18030 / UTF-16 解码文本字节。"""
    if raw.startswith((b"\xff\xfe", b"\xfe\xff")):
        try:
            return raw.decode("utf-16")
        except UnicodeDecodeError:
            pass
    for encoding in ("utf-8-sig", "utf-8", "gb18030"):
        try:
            return raw.decode(encoding)
        except UnicodeDecodeError:
            continue
    return raw.decode("utf-8", errors="replace")


def read_text_auto_encoding(path: Path) -> str:
    """自动兼容 UTF-8 / UTF-8-BOM / GB18030 读取本地 TXT。"""
    return decode_text_bytes(path.read_bytes())


def _sanitize_name(raw: str, fallback: str = "未命名", max_len: int = 60) -> str:
    cleaned = _ILLEGAL_FILENAME_RE.sub(" ", raw or "").strip().strip(".")
    cleaned = re.sub(r"\s+", " ", cleaned)
    if len(cleaned) > max_len:
        cleaned = cleaned[:max_len].strip()
    return cleaned or fallback


def _normalize_imported_body(body: str) -> str:
    """清理导入正文中每段段首与段尾多余空白（含全角空格），由阅读器排版开关统一控制首行缩进与段距。"""
    normalized = body.replace("\r\n", "\n").replace("\r", "\n")
    paragraphs = [line.strip() for line in normalized.split("\n") if line.strip()]
    return "\n\n".join(paragraphs)


def _ensure_leading_title(title: str, body: str) -> str:
    """确保落盘章节正文的第一行保留章节标题并清理每段段首多余空白，方便阅读器统一排版。"""
    t = title.strip()
    b = _normalize_imported_body(body)
    if not t:
        return b
    if not b:
        return t
    first_line = b.split("\n", 1)[0].strip()
    if first_line == t or (len(first_line) <= 60 and t in first_line):
        return b
    return f"{t}\n\n{b}"


def _split_txt_into_chapters(text: str, default_title: str) -> list[tuple[str, str]]:
    """将整本 TXT 智能分章并保留章节标题作为每章首行；无章回标题的长文本按自然段约 4000 字切片。"""
    normalized = text.replace("\r\n", "\n").replace("\r", "\n")
    lines = normalized.split("\n")

    matches: list[tuple[int, str]] = []
    for idx, line in enumerate(lines):
        stripped = line.strip()
        if not stripped or len(stripped) > 60:
            continue
        if _TXT_CHAPTER_HEADING_RE.match(stripped):
            matches.append((idx, stripped))

    chapters: list[tuple[str, str]] = []
    if len(matches) >= 2 or (len(matches) == 1 and len(normalized) < 12000):
        first_idx = matches[0][0]
        preface = "\n".join(lines[:first_idx]).strip()
        if len(preface) >= 20:
            chapters.append(("序言", _ensure_leading_title("序言", preface)))
        for i, (line_idx, title) in enumerate(matches):
            end_idx = matches[i + 1][0] if i + 1 < len(matches) else len(lines)
            body = "\n".join(lines[line_idx + 1 : end_idx]).strip()
            chapters.append((title, _ensure_leading_title(title, body)))
        if chapters:
            return chapters

    trimmed = normalized.strip()
    if not trimmed:
        return []
    if len(trimmed) <= 5000:
        return [(default_title, _ensure_leading_title(default_title, trimmed))]

    # 无明显章回标题的长文本：按自然段每 ~4000 字切分
    chunks: list[tuple[str, str]] = []
    buf: list[str] = []
    buf_len = 0
    part_no = 1
    for line in lines:
        buf.append(line)
        buf_len += len(line) + 1
        if buf_len >= 4000 and not line.strip():
            body = "\n".join(buf).strip()
            if body:
                part_title = f"第{part_no}节"
                chunks.append((part_title, _ensure_leading_title(part_title, body)))
                part_no += 1
            buf = []
            buf_len = 0
    rest = "\n".join(buf).strip()
    if rest:
        part_title = f"第{part_no}节"
        chunks.append((part_title, _ensure_leading_title(part_title, rest)))
    return chunks


class _EpubHtmlExtractor(HTMLParser):
    """从 EPUB XHTML 中提取保留段落结构的纯文本与首个标题。"""

    _BLOCK_TAGS = frozenset({"p", "div", "br", "li", "tr", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6", "section"})
    _SKIP_TAGS = frozenset({"script", "style", "head", "title"})
    _HEADING_TAGS = frozenset({"h1", "h2", "h3"})

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self._skip_depth = 0
        self._in_heading = False
        self._heading_buf: list[str] = []
        self.first_heading: str = ""
        self._parts: list[str] = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        t = tag.lower()
        if t in self._SKIP_TAGS:
            self._skip_depth += 1
            return
        if self._skip_depth > 0:
            return
        if t in self._HEADING_TAGS and not self.first_heading:
            self._in_heading = True
            self._heading_buf = []
        if t == "br":
            self._parts.append("\n")

    def handle_endtag(self, tag: str) -> None:
        t = tag.lower()
        if t in self._SKIP_TAGS:
            self._skip_depth = max(0, self._skip_depth - 1)
            return
        if self._skip_depth > 0:
            return
        if t in self._HEADING_TAGS and self._in_heading:
            self._in_heading = False
            candidate = re.sub(r"\s+", " ", "".join(self._heading_buf)).strip()
            if candidate and len(candidate) <= 60:
                self.first_heading = candidate
        if t in self._BLOCK_TAGS:
            self._parts.append("\n")

    def handle_data(self, data: str) -> None:
        if self._skip_depth > 0:
            return
        if self._in_heading:
            self._heading_buf.append(data)
        self._parts.append(data)

    def get_text(self) -> str:
        raw = "".join(self._parts)
        lines = [line.strip() for line in raw.replace("\r\n", "\n").split("\n")]
        cleaned: list[str] = []
        for line in lines:
            if line:
                cleaned.append(line)
        return "\n\n".join(cleaned)


def _xml_local_name(tag: str) -> str:
    return tag.rsplit("}", 1)[-1] if "}" in tag else tag


def _parse_epub_bytes(data: bytes, fallback_title: str) -> tuple[str, list[tuple[str, str]]]:
    """使用 Python 标准库解析 EPUB 电子书，返回 (书名, [(章节标题, 正文), ...])。"""
    try:
        zf = zipfile.ZipFile(io.BytesIO(data), "r")
    except zipfile.BadZipFile as exc:
        raise NovelStoreError("EPUB 文件损坏或格式不正确") from exc

    with zf:
        names = set(zf.namelist())

        def read_entry(path: str) -> bytes | None:
            norm = posixpath.normpath(unquote(path)).lstrip("/")
            if norm in names:
                return zf.read(norm)
            return None

        # 1. 定位 OPF 路径
        opf_path: str | None = None
        container_raw = read_entry("META-INF/container.xml")
        if container_raw:
            try:
                root = ET.fromstring(container_raw)
                for el in root.iter():
                    if _xml_local_name(el.tag) == "rootfile" and el.attrib.get("full-path"):
                        opf_path = el.attrib["full-path"]
                        break
            except ET.ParseError:
                pass
        if not opf_path:
            for name in sorted(names):
                if name.lower().endswith(".opf"):
                    opf_path = name
                    break
        if not opf_path:
            raise NovelStoreError("EPUB 缺少 OPF 清单文件")

        opf_raw = read_entry(opf_path)
        if not opf_raw:
            raise NovelStoreError("无法读取 EPUB 清单文件")
        try:
            opf_root = ET.fromstring(opf_raw)
        except ET.ParseError as exc:
            raise NovelStoreError("EPUB 清单 XML 解析失败") from exc

        opf_dir = posixpath.dirname(opf_path)

        def resolve_rel(base_dir: str, href: str) -> str:
            clean_href = href.split("#", 1)[0]
            joined = posixpath.join(base_dir, clean_href) if base_dir else clean_href
            return posixpath.normpath(unquote(joined)).lstrip("/")

        book_title = ""
        manifest: dict[str, tuple[str, str, str]] = {}  # id -> (resolved_path, media_type, properties)
        spine_ids: list[str] = []
        toc_id: str | None = None

        for el in opf_root.iter():
            lname = _xml_local_name(el.tag)
            if lname == "title" and not book_title and el.text and el.text.strip():
                book_title = el.text.strip()
            elif lname == "item":
                item_id = el.attrib.get("id", "")
                href = el.attrib.get("href", "")
                mtype = el.attrib.get("media-type", "")
                props = el.attrib.get("properties", "")
                if item_id and href:
                    manifest[item_id] = (resolve_rel(opf_dir, href), mtype, props)
            elif lname == "spine":
                toc_id = el.attrib.get("toc")
            elif lname == "itemref":
                idref = el.attrib.get("idref", "")
                if idref:
                    spine_ids.append(idref)

        # 2. 解析目录标题映射（优先 toc.ncx，其次 EPUB3 nav）
        toc_titles: dict[str, str] = {}
        ncx_path: str | None = None
        if toc_id and toc_id in manifest:
            ncx_path = manifest[toc_id][0]
        else:
            for resolved, mtype, _ in manifest.values():
                if "dtbncx" in mtype or resolved.lower().endswith(".ncx"):
                    ncx_path = resolved
                    break

        if ncx_path:
            ncx_raw = read_entry(ncx_path)
            if ncx_raw:
                try:
                    ncx_root = ET.fromstring(ncx_raw)
                    ncx_dir = posixpath.dirname(ncx_path)
                    for el in ncx_root.iter():
                        if _xml_local_name(el.tag) == "navPoint":
                            label_text = ""
                            src_href = ""
                            for child in el:
                                cn = _xml_local_name(child.tag)
                                if cn == "navLabel":
                                    for t in child.iter():
                                        if _xml_local_name(t.tag) == "text" and t.text:
                                            label_text = t.text.strip()
                                            break
                                elif cn == "content":
                                    src_href = child.attrib.get("src", "")
                            if label_text and src_href:
                                target = resolve_rel(ncx_dir, src_href)
                                toc_titles.setdefault(target, label_text)
                except ET.ParseError:
                    pass

        if not toc_titles:
            for resolved, _, props in manifest.values():
                if "nav" in props.split():
                    nav_raw = read_entry(resolved)
                    if nav_raw:
                        nav_dir = posixpath.dirname(resolved)
                        nav_text = decode_text_bytes(nav_raw)
                        for href_m, label_m in re.findall(r'<a[^>]+href=["\']([^"\']+)["\'][^>]*>(.*?)</a>', nav_text, flags=re.I | re.S):
                            clean_label = re.sub(r"<[^>]+>", "", label_m).strip()
                            if clean_label:
                                toc_titles.setdefault(resolve_rel(nav_dir, href_m), clean_label)
                    break

        # 3. 按 spine 顺序提取正文
        chapters: list[tuple[str, str]] = []
        ordered_paths: list[str] = []
        if spine_ids:
            for sid in spine_ids:
                item = manifest.get(sid)
                if item:
                    ordered_paths.append(item[0])
        else:
            for resolved, mtype, _ in manifest.values():
                if "html" in mtype or resolved.lower().endswith((".xhtml", ".html", ".htm")):
                    ordered_paths.append(resolved)

        for idx, entry_path in enumerate(ordered_paths, start=1):
            raw = read_entry(entry_path)
            if not raw:
                continue
            html_str = decode_text_bytes(raw)
            extractor = _EpubHtmlExtractor()
            extractor.feed(html_str)
            extractor.close()
            body = extractor.get_text()
            if len(body.strip()) < 15:
                continue
            title = toc_titles.get(entry_path) or extractor.first_heading or f"第{idx}章"
            # 保留/补全章节标题作为正文首行，让阅读器首行自动以大号加粗渲染
            body = _ensure_leading_title(title, body)
            chapters.append((title, body))

        final_title = _sanitize_name(book_title, fallback=fallback_title)
        return final_title, chapters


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
        self._char_count_cache: dict[str, tuple[int, int, int]] = {}
        # 千章级长篇目录缓存：project_id -> (dir_mtime_ns, cached_at, chapters)
        self._chapter_list_cache: dict[str, tuple[int, float, list[ChapterInfo]]] = {}

    def invalidate_chapter_cache(self, project_id: str | None = None) -> None:
        if project_id is None:
            self._chapter_list_cache.clear()
        else:
            self._chapter_list_cache.pop(project_id, None)

    def _chapters_root_mtime_ns(self, project_dir: Path) -> int:
        mtimes = [project_dir.stat().st_mtime_ns]
        for sub_name in CHAPTER_DIR_CANDIDATES:
            sub = project_dir / sub_name
            if sub.is_dir():
                try:
                    mtimes.append(sub.stat().st_mtime_ns)
                except OSError:
                    pass
        return max(mtimes)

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
        self.invalidate_chapter_cache(project_id)

    def get_project_dir(self, project_id: str) -> Path:
        return self._safe_project_dir(project_id)

    def ensure_meta_dir(self, project_id: str) -> Path:
        project_dir = self._safe_project_dir(project_id)
        meta = project_dir / META_DIR_NAME
        meta.mkdir(exist_ok=True)
        return meta

    def list_chapters(self, project_id: str) -> list[ChapterInfo]:
        project_dir = self._safe_project_dir(project_id)
        dir_mtime = self._chapters_root_mtime_ns(project_dir)
        cached_entry = self._chapter_list_cache.get(project_id)
        now = time.time()
        if cached_entry and cached_entry[0] == dir_mtime and (now - cached_entry[1]) < 30.0:
            return list(cached_entry[2])

        files = self._find_chapter_files(project_dir)
        large_book = len(files) > 120
        result: list[ChapterInfo] = []
        for f in files:
            rel = f.relative_to(project_dir).as_posix()
            st = f.stat()
            cache_key = str(f)
            cached = self._char_count_cache.get(cache_key)
            if cached and cached[0] == st.st_mtime_ns and cached[1] == st.st_size:
                char_count = cached[2]
            elif large_book:
                # 千章级长篇免全文磁盘解码，按 UTF-8 字节估算，毫秒级返回不阻塞
                char_count = max(1, st.st_size // 3) if st.st_size > 0 else 0
            else:
                char_count = len(read_text_auto_encoding(f))
                self._char_count_cache[cache_key] = (st.st_mtime_ns, st.st_size, char_count)
            result.append(
                ChapterInfo(
                    id=rel,
                    title=display_chapter_title(f),
                    rel_path=rel,
                    char_count=char_count,
                    updated_at=st.st_mtime,
                )
            )
        self._chapter_list_cache[project_id] = (dir_mtime, now, result)
        return list(result)

    def read_chapters_batch(self, project_id: str, chapter_ids: list[str], max_items: int = 8) -> list[tuple[ChapterInfo, str]]:
        """单次批量读取多章正文（用于长篇翻页前后多章预取，减少公网 RTT）。"""
        self._safe_project_dir(project_id)
        out: list[tuple[ChapterInfo, str]] = []
        seen: set[str] = set()
        for cid in chapter_ids[:max_items]:
            if not cid or cid in seen:
                continue
            seen.add(cid)
            try:
                out.append(self.read_chapter(project_id, cid))
            except NovelStoreError:
                continue
        return out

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
        st = path.stat()
        self._char_count_cache[str(path)] = (st.st_mtime_ns, st.st_size, len(content))
        info = ChapterInfo(
            id=chapter_id,
            title=display_chapter_title(path),
            rel_path=chapter_id,
            char_count=len(content),
            updated_at=st.st_mtime,
        )
        return info, content

    def write_chapter(self, project_id: str, chapter_id: str, content: str) -> ChapterInfo:
        path = self._safe_chapter_file(project_id, chapter_id)
        path.write_text(content, encoding="utf-8")
        self.invalidate_chapter_cache(project_id)
        return ChapterInfo(
            id=chapter_id,
            title=display_chapter_title(path),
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
        if new_norm == "":
            # 直接删除整段时，收敛衔接处多余的 3 个及以上连续空行
            left = normalized[:start_idx]
            right = normalized[start_idx + len(orig_norm) :]
            if left.endswith("\n\n") and right.startswith("\n"):
                right = right.lstrip("\n")
                updated = left + right
            elif left.endswith("\n") and right.startswith("\n\n"):
                right = "\n" + right.lstrip("\n")
                updated = left + right
            elif not left and right.startswith("\n"):
                updated = right.lstrip("\n")
        path.write_text(updated, encoding="utf-8")
        self.invalidate_chapter_cache(project_id)
        info = ChapterInfo(
            id=chapter_id,
            title=display_chapter_title(path),
            rel_path=chapter_id,
            char_count=len(updated),
            updated_at=path.stat().st_mtime,
        )
        return info, updated

    def import_book(self, filename: str, data: bytes, book_name: str | None = None) -> tuple[ProjectInfo, int]:
        """导入本地 TXT 或 EPUB 电子书，自动解析分章并创建标准小说项目目录。"""
        if not data:
            raise NovelStoreError("上传的文件为空")
        safe_filename = Path(filename or "导入小说.txt").name
        suffix = Path(safe_filename).suffix.lower()
        fallback_title = _sanitize_name(Path(safe_filename).stem, fallback="导入小说")

        if suffix == ".txt":
            text = decode_text_bytes(data)
            parsed_title = _sanitize_name(book_name, fallback=fallback_title) if book_name else fallback_title
            chapters = _split_txt_into_chapters(text, default_title=parsed_title)
        elif suffix == ".epub":
            epub_title, chapters = _parse_epub_bytes(data, fallback_title=fallback_title)
            parsed_title = _sanitize_name(book_name, fallback=epub_title) if book_name else epub_title
        else:
            raise NovelStoreError("仅支持上传 .txt 或 .epub 格式的小说文件")

        if not chapters:
            raise NovelStoreError("未在文件中解析到有效正文内容")

        # 避免覆盖已有同名书籍，自动追加序号
        candidate = parsed_title
        if candidate in self.ignored_dirs or candidate.startswith("."):
            candidate = f"书籍_{candidate}"
        suffix_idx = 2
        while (self.root / candidate).exists():
            candidate = f"{parsed_title} ({suffix_idx})"
            suffix_idx += 1

        proj = self.create_project(candidate)
        chapters_dir = proj.path / "正文"
        for idx, (ch_title, ch_body) in enumerate(chapters, start=1):
            safe_ch_title = _sanitize_name(ch_title, fallback=f"第{idx}章", max_len=50)
            file_path = chapters_dir / f"{idx:04d}_{safe_ch_title}.txt"
            file_path.write_text(ch_body, encoding="utf-8", newline="\n")

        proj.chapter_count = len(chapters)
        proj.updated_at = time.time()
        self.invalidate_chapter_cache(proj.id)
        return proj, len(chapters)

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
        if modified_chapters:
            self.invalidate_chapter_cache(project_id)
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
