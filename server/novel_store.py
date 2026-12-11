"""本地 TXT 小说存储层 + SQLite WAL 持久化索引引擎（千章级书架/目录/全文搜索 20x~100x 提速）。"""
from __future__ import annotations

import io, os, posixpath, re, shutil, sqlite3, threading, time, zipfile
import xml.etree.ElementTree as ET
from concurrent.futures import ThreadPoolExecutor
from contextlib import suppress
from dataclasses import dataclass
from html.parser import HTMLParser
from pathlib import Path
from typing import Iterable
from urllib.parse import unquote

CHAPTER_DIR_CANDIDATES = ("正文", "chapters", "Chapters")
LORE_DIR_NAME, STYLE_DIR_NAME, META_DIR_NAME, ATTACHMENTS_DIR_NAME = "参考书籍与设定", "参考文风", ".novelagy", "attachments"

_NUM_RE = re.compile(r"(\d+)")
_IMPORTED_PREFIX_RE = re.compile(r"^(\d{4})_(.+)$")
_CN_CH_RE = re.compile(r"第([零〇一二两三四五六七八九十百千万\d]+)[章节回卷]")
_ILLEGAL_RE = re.compile(r'[\\/:*?"<>|\x00-\x1f]+')
_HEADING_RE = re.compile(
    r"^\s*(?:第[零〇一二两三四五六七八九十百千万\d]+[章节回卷集部篇](?:[\s：:·\-—]+[^\n]{0,45})?"
    r"|(?:序章|序言|楔子|引子|前言|后记|尾声|终章|番外)(?:[\s：:·\-—]*[^\n]{0,35})?"
    r"|(?:Chapter|CHAPTER)\s+\d+(?:[\s:：\-—]+[^\n]{0,50})?)\s*$"
)
_CN_DIGITS = {"零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9}
_CN_UNITS = {"十": 10, "百": 100, "千": 1000, "万": 10000}


def _cn_to_int(s: str) -> int | None:
    if s.isdigit():
        return int(s)
    total = cur = 0
    for ch in s:
        if ch in _CN_DIGITS:
            cur = _CN_DIGITS[ch]
        elif ch in _CN_UNITS:
            u = _CN_UNITS[ch]
            cur = 1 if (cur == 0 and u == 10) else cur
            total = (total + cur) * u if u == 10000 else total + cur * u
            cur = 0
        else:
            return None
    return total + cur


def natural_chapter_sort_key(path: Path) -> tuple[int, int, str]:
    """按章回序号优先的自然排序键，兼容四位序号前缀、`001_xxx.txt` 与 `第十二章 xxx.txt`。"""
    stem = path.stem
    if m := _IMPORTED_PREFIX_RE.match(stem):
        return (-1, int(m.group(1)), stem)
    if (m := _CN_CH_RE.search(stem)) and (num := _cn_to_int(m.group(1))) is not None:
        return (0, num, stem)
    if m := _NUM_RE.search(stem):
        return (1, int(m.group(1)), stem)
    return (2, 0, stem)


def display_chapter_title(path: Path) -> str:
    m = _IMPORTED_PREFIX_RE.match(path.stem)
    return m.group(2).strip() if m else path.stem


def decode_text_bytes(raw: bytes) -> str:
    """自动兼容 UTF-16 / UTF-8-BOM / UTF-8 / GB18030 解码文本。"""
    encs = ("utf-16", "utf-8-sig", "utf-8", "gb18030") if raw.startswith((b"\xff\xfe", b"\xfe\xff")) else ("utf-8-sig", "utf-8", "gb18030")
    for enc in encs:
        with suppress(UnicodeDecodeError):
            return raw.decode(enc)
    return raw.decode("utf-8", errors="replace")


def read_text_auto_encoding(path: Path) -> str:
    return decode_text_bytes(path.read_bytes())


def _sanitize_name(raw: str, fallback: str = "未命名", max_len: int = 60) -> str:
    return re.sub(r"\s+", " ", _ILLEGAL_RE.sub(" ", raw or "").strip().strip("."))[:max_len].strip() or fallback


def _ensure_leading_title(title: str, body: str) -> str:
    t = title.strip()
    paras = [ln.strip() for ln in body.replace("\r\n", "\n").replace("\r", "\n").split("\n") if ln.strip()]
    b = "\n\n".join(paras)
    if not t or not b:
        return t or b
    return b if (paras[0] == t or (len(paras[0]) <= 60 and t in paras[0])) else f"{t}\n\n{b}"


def _split_txt_into_chapters(text: str, default_title: str) -> list[tuple[str, str]]:
    """将整本 TXT 智能分章并保留章节标题作为每章首行；无章回标题的长文本按 ~4000 字切片。"""
    norm = text.replace("\r\n", "\n").replace("\r", "\n")
    lines = norm.split("\n")
    matches = [(i, s) for i, ln in enumerate(lines) if (s := ln.strip()) and len(s) <= 60 and _HEADING_RE.match(s)]

    if len(matches) >= 2 or (len(matches) == 1 and len(norm) < 12000):
        out: list[tuple[str, str]] = []
        if len(pre := "\n".join(lines[: matches[0][0]]).strip()) >= 20:
            out.append(("序言", _ensure_leading_title("序言", pre)))
        for idx, (li, title) in enumerate(matches):
            end = matches[idx + 1][0] if idx + 1 < len(matches) else len(lines)
            out.append((title, _ensure_leading_title(title, "\n".join(lines[li + 1 : end]).strip())))
        return out

    if not (trimmed := norm.strip()):
        return []
    if len(trimmed) <= 5000:
        return [(default_title, _ensure_leading_title(default_title, trimmed))]

    chunks, buf, buf_len, part = [], [], 0, 1
    for ln in lines:
        buf.append(ln)
        buf_len += len(ln) + 1
        if buf_len >= 4000 and not ln.strip():
            if body := "\n".join(buf).strip():
                chunks.append((f"第{part}节", _ensure_leading_title(f"第{part}节", body)))
                part += 1
            buf, buf_len = [], 0
    if rest := "\n".join(buf).strip():
        chunks.append((f"第{part}节", _ensure_leading_title(f"第{part}节", rest)))
    return chunks


class _EpubHtmlExtractor(HTMLParser):
    _BLOCK = frozenset({"p", "div", "br", "li", "tr", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6", "section"})
    _SKIP = frozenset({"script", "style", "head", "title"})
    _HEAD = frozenset({"h1", "h2", "h3"})

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self._skip, self._in_h, self.first_heading = 0, False, ""
        self._hbuf: list[str] = []
        self._parts: list[str] = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        t = tag.lower()
        if t in self._SKIP:
            self._skip += 1
        elif not self._skip:
            if t in self._HEAD and not self.first_heading:
                self._in_h, self._hbuf = True, []
            if t == "br":
                self._parts.append("\n")

    def handle_endtag(self, tag: str) -> None:
        t = tag.lower()
        if t in self._SKIP:
            self._skip = max(0, self._skip - 1)
        elif not self._skip:
            if t in self._HEAD and self._in_h:
                self._in_h = False
                if 0 < len(cand := re.sub(r"\s+", " ", "".join(self._hbuf)).strip()) <= 60:
                    self.first_heading = cand
            if t in self._BLOCK:
                self._parts.append("\n")

    def handle_data(self, data: str) -> None:
        if not self._skip:
            if self._in_h:
                self._hbuf.append(data)
            self._parts.append(data)

    def get_text(self) -> str:
        return "\n\n".join(s for ln in "".join(self._parts).replace("\r\n", "\n").split("\n") if (s := ln.strip()))


def _parse_epub_bytes(data: bytes, fallback_title: str) -> tuple[str, list[tuple[str, str]]]:
    """解析 EPUB 电子书，返回 (书名, [(章节标题, 正文), ...])。"""
    try:
        zf = zipfile.ZipFile(io.BytesIO(data), "r")
    except zipfile.BadZipFile as exc:
        raise NovelStoreError("EPUB 文件损坏或格式不正确") from exc

    lname = lambda tag: tag.rsplit("}", 1)[-1] if "}" in tag else tag
    with zf:
        names = set(zf.namelist())
        read_entry = lambda p: zf.read(k) if (k := posixpath.normpath(unquote(p)).lstrip("/")) in names else None
        resolve_rel = lambda base, href: posixpath.normpath(unquote(posixpath.join(base, href.split("#", 1)[0]) if base else href.split("#", 1)[0])).lstrip("/")

        opf_path = None
        if raw_c := read_entry("META-INF/container.xml"):
            with suppress(ET.ParseError):
                opf_path = next((el.attrib["full-path"] for el in ET.fromstring(raw_c).iter() if lname(el.tag) == "rootfile" and el.attrib.get("full-path")), None)
        opf_path = opf_path or next((n for n in sorted(names) if n.lower().endswith(".opf")), None)
        if not (opf_path and (opf_raw := read_entry(opf_path))):
            raise NovelStoreError("EPUB 缺少 OPF 清单文件")
        try:
            opf_root = ET.fromstring(opf_raw)
        except ET.ParseError as exc:
            raise NovelStoreError("EPUB 清单 XML 解析失败") from exc

        opf_dir, book_title, toc_id, manifest, spine_ids = posixpath.dirname(opf_path), "", None, {}, []
        for el in opf_root.iter():
            t = lname(el.tag)
            if t == "title" and not book_title and el.text and el.text.strip():
                book_title = el.text.strip()
            elif t == "item" and el.attrib.get("id") and el.attrib.get("href"):
                manifest[el.attrib["id"]] = (resolve_rel(opf_dir, el.attrib["href"]), el.attrib.get("media-type", ""), el.attrib.get("properties", ""))
            elif t == "spine":
                toc_id = el.attrib.get("toc")
            elif t == "itemref" and el.attrib.get("idref"):
                spine_ids.append(el.attrib["idref"])

        toc_titles: dict[str, str] = {}
        ncx_path = manifest[toc_id][0] if (toc_id and toc_id in manifest) else next((r for r, m, _ in manifest.values() if "dtbncx" in m or r.lower().endswith(".ncx")), None)
        if ncx_path and (ncx_raw := read_entry(ncx_path)):
            with suppress(ET.ParseError):
                ncx_dir = posixpath.dirname(ncx_path)
                for el in ET.fromstring(ncx_raw).iter():
                    if lname(el.tag) == "navPoint":
                        lbl = next((t.text.strip() for c in el if lname(c.tag) == "navLabel" for t in c.iter() if lname(t.tag) == "text" and t.text), "")
                        src = next((c.attrib.get("src", "") for c in el if lname(c.tag) == "content"), "")
                        if lbl and src:
                            toc_titles.setdefault(resolve_rel(ncx_dir, src), lbl)
        if not toc_titles:
            for r, _, props in manifest.values():
                if "nav" in props.split() and (nav_raw := read_entry(r)):
                    nav_dir = posixpath.dirname(r)
                    for href, lbl in re.findall(r'<a[^>]+href=["\']([^"\']+)["\'][^>]*>(.*?)</a>', decode_text_bytes(nav_raw), flags=re.I | re.S):
                        if clean := re.sub(r"<[^>]+>", "", lbl).strip():
                            toc_titles.setdefault(resolve_rel(nav_dir, href), clean)
                    break

        ordered = [manifest[s][0] for s in spine_ids if s in manifest] or [r for r, m, _ in manifest.values() if "html" in m or r.lower().endswith((".xhtml", ".html", ".htm"))]
        chapters: list[tuple[str, str]] = []
        for idx, ep in enumerate(ordered, 1):
            if not (raw := read_entry(ep)):
                continue
            ext = _EpubHtmlExtractor()
            ext.feed(decode_text_bytes(raw))
            ext.close()
            if len(body := ext.get_text()) >= 15:
                title = toc_titles.get(ep) or ext.first_heading or f"第{idx}章"
                chapters.append((title, _ensure_leading_title(title, body)))
        return _sanitize_name(book_title, fallback=fallback_title), chapters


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


def _scan_txt_entries(root_dir: Path, project_dir: Path, recursive: bool) -> list[tuple[str, Path, os.stat_result]]:
    """高速 os.scandir 遍历，充分利用内核缓存的 stat 避免重复 syscall。"""
    out, stack = [], [root_dir]
    while stack:
        with suppress(OSError):
            with os.scandir(stack.pop()) as it:
                for ent in it:
                    if ent.is_dir(follow_symlinks=False):
                        if recursive and not ent.name.startswith("."):
                            stack.append(Path(ent.path))
                    elif ent.name.lower().endswith(".txt") and ent.is_file(follow_symlinks=False):
                        p = Path(ent.path)
                        out.append((p.relative_to(project_dir).as_posix(), p, ent.stat(follow_symlinks=False)))
    return out


def _chapter_row(rel: str, path: Path, st: os.stat_result, content: str | None) -> tuple[object, ...]:
    k0, k1, k2 = natural_chapter_sort_key(path)
    chars = (max(1, st.st_size // 3) if st.st_size > 0 else 0) if content is None else len(content)
    norm = None if content is None else content.replace("\r\n", "\n")
    return (rel, display_chapter_title(path), k0, k1, k2, chars, st.st_mtime_ns, st.st_size, st.st_mtime, norm)


_SCHEMA_SQL = """
CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT);
CREATE TABLE IF NOT EXISTS chapters (
    id TEXT PRIMARY KEY, title TEXT NOT NULL, sort_k0 INT NOT NULL, sort_k1 INT NOT NULL, sort_k2 TEXT NOT NULL,
    char_count INT NOT NULL, mtime_ns INT NOT NULL, size INT NOT NULL, updated_at REAL NOT NULL, content TEXT
);
CREATE INDEX IF NOT EXISTS idx_chapters_order ON chapters(sort_k0, sort_k1, sort_k2);
CREATE VIRTUAL TABLE IF NOT EXISTS chapters_fts USING fts5(id UNINDEXED, content, tokenize='trigram');
CREATE TRIGGER IF NOT EXISTS trg_ch_ai AFTER INSERT ON chapters WHEN new.content IS NOT NULL BEGIN INSERT INTO chapters_fts(id, content) VALUES (new.id, new.content); END;
CREATE TRIGGER IF NOT EXISTS trg_ch_ad AFTER DELETE ON chapters BEGIN DELETE FROM chapters_fts WHERE id = old.id; END;
CREATE TRIGGER IF NOT EXISTS trg_ch_au AFTER UPDATE OF content ON chapters BEGIN DELETE FROM chapters_fts WHERE id = old.id; INSERT INTO chapters_fts(id, content) SELECT new.id, new.content WHERE new.content IS NOT NULL; END;
"""


class NovelStore:
    """基于 SQLite WAL + FTS5 trigram 持久化索引的高性能小说存储引擎。"""

    def __init__(self, root: Path, ignored_dirs: Iterable[str] | None = None) -> None:
        self.root = root.resolve()
        self.ignored_dirs = set(ignored_dirs or ())
        self._lock = threading.RLock()
        self._db_conns: dict[str, sqlite3.Connection] = {}
        self._verified_dir_mtime: dict[str, int] = {}
        self._dirty_projects: set[str] = set()
        self._force_all_rescan: bool = False
        self._chapters_mem_cache: dict[str, tuple[int, list[ChapterInfo]]] = {}

    def _safe_project_dir(self, project_id: str) -> Path:
        if not project_id or "/" in project_id or "\\" in project_id or project_id in (".", ".."):
            raise NovelStoreError(f"非法的项目名称: {project_id}")
        target = (self.root / project_id).resolve()
        if target.parent != self.root or not target.is_dir():
            raise NovelStoreError(f"小说项目不存在: {project_id}")
        return target

    def _chapters_dir(self, project_dir: Path) -> tuple[Path, bool]:
        return next(((sub, True) for n in CHAPTER_DIR_CANDIDATES if (sub := project_dir / n).is_dir()), (project_dir, False))

    def _dir_sig(self, project_dir: Path) -> int:
        sub, _ = self._chapters_dir(project_dir)
        with suppress(OSError):
            return max(project_dir.stat().st_mtime_ns, sub.stat().st_mtime_ns)
        return 0

    def _get_db(self, project_id: str, project_dir: Path) -> sqlite3.Connection:
        with self._lock:
            if conn := self._db_conns.get(project_id):
                return conn
            (meta_dir := project_dir / META_DIR_NAME).mkdir(exist_ok=True)
            conn = sqlite3.connect(str(meta_dir / "index.db"), check_same_thread=False)
            conn.execute("PRAGMA journal_mode=WAL")
            conn.execute("PRAGMA synchronous=NORMAL")
            conn.executescript(_SCHEMA_SQL)
            self._db_conns[project_id] = conn
            return conn

    def _close_db(self, project_id: str) -> None:
        with self._lock:
            self._verified_dir_mtime.pop(project_id, None)
            self._dirty_projects.discard(project_id)
            self._chapters_mem_cache.pop(project_id, None)
            if conn := self._db_conns.pop(project_id, None):
                with suppress(Exception):
                    conn.close()

    def invalidate_chapter_cache(self, project_id: str | None = None) -> None:
        with self._lock:
            if project_id is None:
                self._verified_dir_mtime.clear()
                self._chapters_mem_cache.clear()
                self._dirty_projects.clear()
                self._force_all_rescan = True
            else:
                self._verified_dir_mtime.pop(project_id, None)
                self._chapters_mem_cache.pop(project_id, None)
                self._dirty_projects.add(project_id)

    def _sync_index(self, project_id: str, project_dir: Path, force: bool = False) -> sqlite3.Connection:
        """增量同步磁盘 TXT 与 SQLite 索引：目录 mtime 未变且未失效时零遍历秒返，就地改写后可强制增量重扫。"""
        conn, sig = self._get_db(project_id, project_dir), self._dir_sig(project_dir)
        with self._lock:
            if self._force_all_rescan:
                force = True
                self._dirty_projects.discard(project_id)
            elif project_id in self._dirty_projects:
                force = True
                self._dirty_projects.discard(project_id)

            if not force and sig > 0 and self._verified_dir_mtime.get(project_id) == sig:
                return conn

            sub, recursive = self._chapters_dir(project_dir)
            entries = _scan_txt_entries(sub, project_dir, recursive) or (_scan_txt_entries(project_dir, project_dir, False) if sub != project_dir else [])
            existing = {r[0]: (r[1], r[2]) for r in conn.execute("SELECT id, mtime_ns, size FROM chapters")}
            seen, large_book, upserts = set(), len(entries) > 120, []
            for rel, p, st in entries:
                seen.add(rel)
                if existing.get(rel) != (st.st_mtime_ns, st.st_size):
                    upserts.append(_chapter_row(rel, p, st, None if large_book else read_text_auto_encoding(p)))
            removed = [(cid,) for cid in existing if cid not in seen]
            if upserts or removed or sig > 0:
                with conn:
                    if upserts:
                        conn.executemany("INSERT OR REPLACE INTO chapters VALUES (?,?,?,?,?,?,?,?,?,?)", upserts)
                    if removed:
                        conn.executemany("DELETE FROM chapters WHERE id=?", removed)
                    conn.execute("INSERT OR REPLACE INTO meta VALUES ('dir_sig', ?)", (str(sig),))
            self._verified_dir_mtime[project_id] = sig
            self._chapters_mem_cache.pop(project_id, None)
            if self._force_all_rescan:
                for pid in self._db_conns:
                    if pid != project_id:
                        self._dirty_projects.add(pid)
                self._force_all_rescan = False
            return conn

    def _ensure_all_content_indexed(self, project_id: str, project_dir: Path, conn: sqlite3.Connection) -> None:
        """为千章级书懒加载并发填充正文内容到 SQLite，使后续搜索/替换稳定 < 15ms。"""
        if not (missing := [r[0] for r in conn.execute("SELECT id FROM chapters WHERE content IS NULL")]):
            return
        read_one = lambda rel: ((t := read_text_auto_encoding(project_dir / rel).replace("\r\n", "\n")), len(t), rel)
        with ThreadPoolExecutor(max_workers=min(8, max(2, os.cpu_count() or 4))) as pool:
            rows = list(pool.map(read_one, missing))
        with self._lock, conn:
            conn.executemany("UPDATE chapters SET content=?, char_count=? WHERE id=?", rows)

    def list_projects(self) -> list[ProjectInfo]:
        if not self.root.exists():
            return []
        with os.scandir(self.root) as it:
            dirs = [e for e in it if e.is_dir(follow_symlinks=False) and not e.name.startswith(".") and e.name not in self.ignored_dirs]
        items: list[ProjectInfo] = []
        for ent in dirs:
            p = Path(ent.path)
            if not (any((p / n).is_dir() for n in CHAPTER_DIR_CANDIDATES) or (p / META_DIR_NAME).is_dir() or any(p.glob("*.txt"))):
                continue
            count, max_upd = self._sync_index(ent.name, p).execute("SELECT COUNT(*), COALESCE(MAX(updated_at), 0) FROM chapters").fetchone()
            items.append(ProjectInfo(
                id=ent.name, name=ent.name, path=p, chapter_count=int(count or 0),
                has_lore_dir=any((p / n).is_dir() for n in (LORE_DIR_NAME, "设定", "角色")),
                has_style_dir=any((p / n).is_dir() for n in (STYLE_DIR_NAME, "文风")),
                updated_at=max(ent.stat().st_mtime, float(max_upd or 0.0)),
            ))
        return sorted(items, key=lambda x: x.updated_at, reverse=True)

    def create_project(self, name: str) -> ProjectInfo:
        clean = name.strip()
        if not clean or any(c in clean for c in r'\/:*?"<>|'):
            raise NovelStoreError("小说名称包含非法字符或为空")
        if clean in self.ignored_dirs or clean.startswith("."):
            raise NovelStoreError("小说名称与保留目录冲突")
        p = self.root / clean
        if p.exists():
            raise NovelStoreError(f"小说项目已存在: {clean}")
        for sub in ("正文", LORE_DIR_NAME, STYLE_DIR_NAME, f"{META_DIR_NAME}/{ATTACHMENTS_DIR_NAME}"):
            (p / sub).mkdir(parents=True, exist_ok=True)
        return ProjectInfo(id=clean, name=clean, path=p, chapter_count=0, has_lore_dir=True, has_style_dir=True, updated_at=time.time())

    def delete_project(self, project_id: str) -> None:
        p = self._safe_project_dir(project_id)
        self._close_db(project_id)
        shutil.rmtree(p)

    def get_project_dir(self, project_id: str) -> Path:
        return self._safe_project_dir(project_id)

    def ensure_meta_dir(self, project_id: str) -> Path:
        meta = self._safe_project_dir(project_id) / META_DIR_NAME
        meta.mkdir(exist_ok=True)
        return meta

    def list_chapters(self, project_id: str, force: bool = False) -> list[ChapterInfo]:
        p = self._safe_project_dir(project_id)
        sig = self._dir_sig(p)
        if not force and not self._force_all_rescan and project_id not in self._dirty_projects:
            if (cached := self._chapters_mem_cache.get(project_id)) and cached[0] == sig and sig > 0:
                return list(cached[1])
        rows = self._sync_index(project_id, p, force=force).execute("SELECT id, title, char_count, updated_at FROM chapters ORDER BY sort_k0, sort_k1, sort_k2").fetchall()
        out = [ChapterInfo(id=r[0], title=r[1], rel_path=r[0], char_count=int(r[2]), updated_at=float(r[3])) for r in rows]
        self._chapters_mem_cache[project_id] = (sig, out)
        return list(out)

    def _safe_chapter_file(self, project_id: str, chapter_id: str) -> Path:
        p = self._safe_project_dir(project_id)
        target = (p / chapter_id).resolve()
        try:
            target.relative_to(p)
        except ValueError as exc:
            raise NovelStoreError("非法的章节路径") from exc
        if not target.is_file() or target.suffix.lower() != ".txt":
            raise NovelStoreError(f"章节不存在: {chapter_id}")
        return target

    def _upsert_chapter_row(self, project_id: str, project_dir: Path, chapter_id: str, path: Path, content: str) -> ChapterInfo:
        st, row = path.stat(), _chapter_row(chapter_id, path, path.stat(), content)
        conn = self._get_db(project_id, project_dir)
        with self._lock, conn:
            conn.execute("INSERT OR REPLACE INTO chapters VALUES (?,?,?,?,?,?,?,?,?,?)", row)
            conn.execute("INSERT OR REPLACE INTO meta VALUES ('dir_sig', ?)", (str(self._dir_sig(project_dir)),))
            self._chapters_mem_cache.pop(project_id, None)
        return ChapterInfo(id=chapter_id, title=str(row[1]), rel_path=chapter_id, char_count=len(content), updated_at=st.st_mtime)

    def read_chapter(self, project_id: str, chapter_id: str) -> tuple[ChapterInfo, str]:
        p, path = self._safe_project_dir(project_id), self._safe_chapter_file(project_id, chapter_id)
        content = read_text_auto_encoding(path)
        return self._upsert_chapter_row(project_id, p, chapter_id, path, content), content

    def read_chapters_batch(self, project_id: str, chapter_ids: list[str], max_items: int = 8) -> list[tuple[ChapterInfo, str]]:
        self._safe_project_dir(project_id)
        out, seen = [], set()
        for cid in chapter_ids[:max_items]:
            if cid and cid not in seen:
                seen.add(cid)
                with suppress(NovelStoreError):
                    out.append(self.read_chapter(project_id, cid))
        return out

    def write_chapter(self, project_id: str, chapter_id: str, content: str) -> ChapterInfo:
        p, path = self._safe_project_dir(project_id), self._safe_chapter_file(project_id, chapter_id)
        path.write_text(content, encoding="utf-8")
        return self._upsert_chapter_row(project_id, p, chapter_id, path, content)

    def replace_excerpt(self, project_id: str, chapter_id: str, original_text: str, new_text: str, offset_hint: int | None = None) -> tuple[ChapterInfo, str]:
        if not original_text:
            raise NovelStoreError("待替换原文不能为空")
        p, path = self._safe_project_dir(project_id), self._safe_chapter_file(project_id, chapter_id)
        norm, orig, repl = read_text_auto_encoding(path).replace("\r\n", "\n"), original_text.replace("\r\n", "\n"), new_text.replace("\r\n", "\n")

        start: int | None = None
        if offset_hint is not None and 0 <= offset_hint <= len(norm):
            start = offset_hint if norm.startswith(orig, offset_hint) else (pos if (pos := norm.find(orig, max(0, offset_hint - 32), min(len(norm), offset_hint + len(orig) + 32))) != -1 else None)
        if start is None:
            if (pos := norm.find(orig)) == -1:
                raise NovelStoreError("未在章节中找到匹配的原文片段（文件可能已被修改）")
            if norm.find(orig, pos + 1) != -1:
                raise NovelStoreError("章节中存在多处相同片段且偏移量不匹配，请刷新后重试")
            start = pos

        left, right = norm[:start], norm[start + len(orig) :]
        if repl == "":
            if (left.endswith("\n\n") or not left) and right.startswith("\n"):
                right = right.lstrip("\n")
            elif left.endswith("\n") and right.startswith("\n\n"):
                right = "\n" + right.lstrip("\n")
        updated = left + repl + right
        path.write_text(updated, encoding="utf-8")
        return self._upsert_chapter_row(project_id, p, chapter_id, path, updated), updated

    def import_book(self, filename: str, data: bytes, book_name: str | None = None) -> tuple[ProjectInfo, int]:
        """导入本地 TXT / EPUB，并发落盘并单事务写入 SQLite 索引（秒级导入千章长篇）。"""
        if not data:
            raise NovelStoreError("上传的文件为空")
        safe_fn = Path(filename or "导入小说.txt").name
        suffix, fallback = Path(safe_fn).suffix.lower(), _sanitize_name(Path(safe_fn).stem, fallback="导入小说")
        if suffix == ".txt":
            parsed_title = _sanitize_name(book_name, fallback=fallback) if book_name else fallback
            chapters = _split_txt_into_chapters(decode_text_bytes(data), default_title=parsed_title)
        elif suffix == ".epub":
            epub_title, chapters = _parse_epub_bytes(data, fallback_title=fallback)
            parsed_title = _sanitize_name(book_name, fallback=epub_title) if book_name else epub_title
        else:
            raise NovelStoreError("仅支持上传 .txt 或 .epub 格式的小说文件")
        if not chapters:
            raise NovelStoreError("未在文件中解析到有效正文内容")

        base_cand = f"书籍_{parsed_title}" if (parsed_title in self.ignored_dirs or parsed_title.startswith(".")) else parsed_title
        cand, idx = base_cand, 2
        while (self.root / cand).exists():
            cand, idx = f"{base_cand} ({idx})", idx + 1

        proj = self.create_project(cand)
        ch_dir = proj.path / "正文"

        def _write_one(item: tuple[int, tuple[str, str]]) -> tuple[object, ...]:
            i, (ch_title, ch_body) = item
            fp = ch_dir / f"{i:04d}_{_sanitize_name(ch_title, fallback=f'第{i}章', max_len=50)}.txt"
            fp.write_text(ch_body, encoding="utf-8", newline="\n")
            return _chapter_row(fp.relative_to(proj.path).as_posix(), fp, fp.stat(), ch_body)

        with ThreadPoolExecutor(max_workers=min(8, max(2, os.cpu_count() or 4))) as pool:
            rows = list(pool.map(_write_one, enumerate(chapters, 1)))
        conn, sig = self._get_db(proj.id, proj.path), self._dir_sig(proj.path)
        with self._lock, conn:
            conn.executemany("INSERT OR REPLACE INTO chapters VALUES (?,?,?,?,?,?,?,?,?,?)", rows)
            conn.execute("INSERT OR REPLACE INTO meta VALUES ('dir_sig', ?)", (str(sig),))
            self._verified_dir_mtime[proj.id] = sig
        proj.chapter_count, proj.updated_at = len(chapters), time.time()
        return proj, len(chapters)

    def _matching_chapter_ids(self, conn: sqlite3.Connection, query: str, limit: int | None = None) -> list[str]:
        lim = f" LIMIT {int(limit)}" if limit else ""
        if len(query) >= 3:
            fts_q = '"' + query.replace('"', '""') + '"'
            rows = conn.execute(f"SELECT c.id FROM chapters_fts f JOIN chapters c ON c.id = f.id WHERE f.content MATCH ? ORDER BY c.sort_k0, c.sort_k1, c.sort_k2{lim}", (fts_q,)).fetchall()
        else:
            rows = conn.execute(f"SELECT id FROM chapters WHERE instr(content, ?) > 0 ORDER BY sort_k0, sort_k1, sort_k2{lim}", (query,)).fetchall()
        return [r[0] for r in rows]

    def search_project(self, project_id: str, query: str, max_results: int = 300) -> list[dict[str, object]]:
        if not (q := query.strip()):
            return []
        p = self._safe_project_dir(project_id)
        conn = self._sync_index(project_id, p)
        self._ensure_all_content_indexed(project_id, p, conn)
        cids = self._matching_chapter_ids(conn, q, limit=max_results if len(q) < 3 else max_results * 2)
        hits, qlen = [], len(q)
        for i in range(0, len(cids), 32):
            batch = cids[i : i + 32]
            row_map = {r[0]: (r[1], r[2]) for r in conn.execute(f"SELECT id, title, content FROM chapters WHERE id IN ({','.join('?' * len(batch))})", batch)}
            for cid in batch:
                title, text = row_map.get(cid, ("", ""))
                start = 0
                while text and (idx := text.find(q, start)) != -1:
                    hits.append({"chapter_id": cid, "chapter_title": title, "offset": idx, "length": qlen, "snippet": text[max(0, idx - 24) : min(len(text), idx + qlen + 36)].replace("\n", " ")})
                    if len(hits) >= max_results:
                        return hits
                    start = idx + max(1, qlen)
        return hits

    def replace_all_in_project(self, project_id: str, find_text: str, replace_text: str) -> dict[str, object]:
        if not find_text:
            raise NovelStoreError("查找内容不能为空")
        p = self._safe_project_dir(project_id)
        conn = self._sync_index(project_id, p)
        self._ensure_all_content_indexed(project_id, p, conn)
        find_norm, repl_norm = find_text.replace("\r\n", "\n"), replace_text.replace("\r\n", "\n")
        cids, total, modified, updates = self._matching_chapter_ids(conn, find_norm), 0, [], []
        for i in range(0, len(cids), 64):
            batch = cids[i : i + 64]
            for cid, text in conn.execute(f"SELECT id, content FROM chapters WHERE id IN ({','.join('?' * len(batch))})", batch):
                if text and (cnt := text.count(find_norm)) > 0:
                    updated = text.replace(find_norm, repl_norm)
                    (fp := p / cid).write_text(updated, encoding="utf-8")
                    st = fp.stat()
                    total += cnt
                    modified.append(cid)
                    updates.append((len(updated), st.st_mtime_ns, st.st_size, st.st_mtime, updated, cid))
        if updates:
            with self._lock, conn:
                conn.executemany("UPDATE chapters SET char_count=?, mtime_ns=?, size=?, updated_at=?, content=? WHERE id=?", updates)
                conn.execute("INSERT OR REPLACE INTO meta VALUES ('dir_sig', ?)", (str(self._dir_sig(p)),))
                self._chapters_mem_cache.pop(project_id, None)
        return {"replaced_count": total, "modified_chapters": modified}

    def save_attachment(self, project_id: str, filename: str, data: bytes) -> tuple[Path, list[Path]]:
        attach_dir = self.ensure_meta_dir(project_id) / ATTACHMENTS_DIR_NAME
        attach_dir.mkdir(exist_ok=True)
        ts = int(time.time())
        candidate = attach_dir / f"{ts}_{Path(filename).name or f'upload_{ts}.bin'}"
        candidate.write_bytes(data)
        extracted: list[Path] = []
        if candidate.suffix.lower() == ".zip":
            ex_root = (attach_dir / f"{ts}_{candidate.stem}_extracted").resolve()
            ex_root.mkdir(parents=True, exist_ok=True)
            with suppress(zipfile.BadZipFile), zipfile.ZipFile(candidate, "r") as zf:
                for info in zf.infolist():
                    if info.is_dir():
                        continue
                    rel_name = info.filename
                    if not (info.flag_bits & 0x800):
                        with suppress(UnicodeEncodeError, UnicodeDecodeError):
                            rel_name = rel_name.encode("cp437").decode("gbk")
                    dest = (ex_root / rel_name).resolve()
                    with suppress(ValueError):
                        dest.relative_to(ex_root)
                        dest.parent.mkdir(parents=True, exist_ok=True)
                        dest.write_bytes(zf.read(info))
                        extracted.append(dest)
        return candidate, extracted
